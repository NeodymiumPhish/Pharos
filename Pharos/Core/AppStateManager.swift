import Foundation
import Combine
import AppKit
import LocalAuthentication
import os

/// The device-owner authentication gate: Touch ID, an unlocked Apple Watch, or
/// the login password, whichever the Mac offers.
///
/// It guards two ACTIONS — connecting with a record, and showing that record's
/// stored password — for connections whose `requiresAuthentication` is set. It
/// does not change where the password is stored: the Keychain item is written
/// and read exactly as before.
///
/// A cancel is reported apart from a failure, because the two mean different
/// things to the caller: nothing went wrong when the user changed their mind,
/// so the caller must not leave an error behind.
enum DeviceOwnerGate {

    enum Outcome {
        /// The device owner proved who they are.
        case authenticated
        /// The user dismissed the prompt, or the system withdrew it. Nothing failed.
        case cancelled
        /// No policy is available on this Mac, or the attempt was refused.
        case failed(reason: String)
    }

    /// Asks the device owner to authenticate. `reason` completes the system's
    /// own sentence, so it reads as a verb phrase ("connect to prod-db").
    ///
    /// `evaluatePolicy` is callback-based and answers on a private queue, so it
    /// is bridged with a continuation: the caller awaits, and the main actor
    /// keeps running while the prompt is up.
    static func authenticate(reason: String) async -> Outcome {
        let context = LAContext()

        // `.deviceOwnerAuthentication` already falls back to the login password,
        // so this only fails where NO policy is available at all — no biometry
        // enrolled and no password set. Asking first turns that into a sentence
        // the user can act on instead of a bare refusal.
        var policyError: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &policyError) else {
            return .failed(reason: policyError?.localizedDescription
                ?? String(localized: "This Mac cannot ask you to authenticate."))
        }

        return await withCheckedContinuation { continuation in
            context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) { success, error in
                if success {
                    continuation.resume(returning: .authenticated)
                    return
                }
                switch (error as? LAError)?.code {
                case .userCancel, .appCancel, .systemCancel:
                    continuation.resume(returning: .cancelled)
                default:
                    continuation.resume(returning: .failed(
                        reason: error?.localizedDescription
                            ?? String(localized: "Authentication did not succeed.")))
                }
            }
        }
    }
}

/// Central state manager for the Pharos app. Observable via Combine.
/// Manages connections, active connection, settings, and connection status.
@MainActor
final class AppStateManager: ObservableObject {

    static let shared = AppStateManager()

    // MARK: - Published State

    @Published private(set) var connections: [ConnectionConfig] = []
    @Published private(set) var connectionStatuses: [String: ConnectionStatus] = [:]
    @Published private(set) var settings: AppSettings = AppSettings()

    /// Last error from a state operation (save, delete, load). Observed by UI to show alerts.
    @Published var lastError: String?

    // MARK: - Window sessions

    /// One per open main window — and so one per query tab, since every tab is
    /// a native window tab — in the order the windows were made. The tab, the
    /// window's connection and its results live there (`WindowSession`); this
    /// class keeps only what is app-wide.
    private(set) var sessions: [WindowSession] = []

    /// Build a session and wire it to the app around it. The caller
    /// (`MainWindowController`) owns the window; this owns the registry.
    func makeSession(id: String = UUID().uuidString) -> WindowSession {
        let session = WindowSession(id: id)
        session.hooks.defaultSchema = { [weak self] connId in
            self?.connections.first { $0.id == connId }?.defaultSchema
        }
        session.hooks.cancelQueries = { [weak self] tabs in
            self?.cancelQueries(beforeClosing: tabs)
        }
        session.hooks.tabsDidClose = { [weak self] tabIds in
            // A DuckDB file no tab uses any more closes (DuckDBCloseRule).
            self?.scheduleDuckDBCloseCheck()
            // Each closed tab's own connection: an open transaction is rolled
            // back (never committed); the close paths asked the user first.
            Task { @MainActor in
                for tabId in tabIds where TabSessionMonitor.shared.report(for: tabId) != nil
                    || PharosCore.tabSessionState(tabId: tabId) != nil {
                    _ = await TabSessionMonitor.shared.close(tabId)
                }
            }
        }
        session.hooks.markDirty = { [weak self] in
            self?.sessionDirty = true
        }
        session.hooks.activeConnectionDidChange = {
            do {
                try TagStore.shared.loadTagsIfNeeded()
            } catch {
                // A failure must not block the connection. The user then has
                // a working database and no tags, which is a degraded view,
                // not a broken state.
                Log.state.warning("Failed to load tags: \(error.localizedDescription, privacy: .public)")
            }
        }
        session.hooks.isRestoringSession = { [weak self] in
            self?.isRestoringSession ?? false
        }
        session.hooks.nextTabName = { [weak self] in
            self?.nextTabName() ?? TabNaming.newTabName(1)
        }
        session.hooks.automaticTabName = { [weak self] connectionId, schema in
            self?.automaticTabName(connectionId: connectionId, schema: schema)
        }
        session.hooks.tabNamesInOtherWindows = { [weak self, weak session] in
            Set((self?.sessions ?? []).filter { $0 !== session }.flatMap(\.tabs).map(\.name))
        }
        sessions.append(session)
        return session
    }

    /// Drop a closed window's session. Its in-flight queries are cancelled
    /// first: a query belongs to the window that started it.
    /// Set by `applicationShouldTerminate` before its snapshot. AppKit closes
    /// every window on the way out, and each close reaches `retire`, which
    /// would rewrite the store with one window fewer each time until only the
    /// last-closed window survived (measured 2026-09-15: two windows open,
    /// quit, one stored). While terminating, the terminate snapshot is the
    /// truth and the closes must not touch the store.
    private(set) var isTerminating = false

    func beginTerminating() { isTerminating = true }

    func retire(_ session: WindowSession) {
        // A tab on a DuckDB file is worth reopening even with no cards: it is
        // how the file was opened (File ▸ Open, Finder).
        if !isTerminating, let tab = session.tab, !tab.isPristine || isOnDuckDBFile(tab) {
            closedTabs.append(tab)
            if closedTabs.count > Self.maxClosedTabs { closedTabs.removeFirst() }
        }
        session.cancelAllRunningQueries()
        if isTerminating {
            sessions.removeAll { $0 === session }
            return
        }
        // The LAST window closing is the one case where the store must keep
        // what is going away. The app outlives its windows, so someone who
        // closes the window and then quits would otherwise find their tabs
        // gone — and `snapshotSession()` refuses to write an empty window
        // list, so nothing after this point would put them back.
        if sessions.count == 1 { snapshotSession() }
        sessions.removeAll { $0 === session }
        // With windows left, the store now matches what is on screen: the
        // closed one does not come back. With none left, this is a no-op and
        // the snapshot above stands.
        snapshotSession()
    }

    // MARK: - Tab names and closed tabs (app-wide: every tab is a window)

    /// The records the open tabs use, in every window. The tab pop-up's Open
    /// Files lists the not-saved ones (`ConnectionVisibility.popUpSections`).
    var connectionIdsInUse: Set<String> {
        Set(sessions.flatMap(\.tabs).compactMap(\.connectionId))
    }

    /// "New Tab N", the lowest N no open tab uses (`TabNaming`).
    func nextTabName() -> String {
        TabNaming.nextNewTabName(used: sessions.flatMap(\.tabs).map(\.name))
    }

    /// A Session was renamed in the Sessions navigator: every open tab bound
    /// to it, in every window, takes the new name (`WindowSession
    /// .renameTabs(boundToSavedQuery:to:)`).
    func savedQueryWasRenamed(id: String, to name: String) {
        for session in sessions { session.renameTabs(boundToSavedQuery: id, to: name) }
    }

    /// "{connection} - {schema}" for a tab on `connectionId`, before any
    /// number, or nil when that record no longer exists.
    func automaticTabName(connectionId: String, schema: String?) -> String? {
        guard let config = connections.first(where: { $0.id == connectionId }) else { return nil }
        return TabNaming.automaticName(connection: config.name, database: config.database, schema: schema)
    }

    /// Tabs closed this run, newest last, for File ▸ Reopen Closed Tab.
    private var closedTabs: [QueryTab] = []
    private static let maxClosedTabs = 20

    var canReopenClosedTab: Bool { !closedTabs.isEmpty }

    /// Put the last closed tab back, beside the tab the user is in. A copy:
    /// fresh card ids, because its results went with it. A Session tab keeps
    /// its runs and gets back the results its Session stored for them, so a
    /// save from the reopened tab does not write the Session's results away.
    func reopenLastClosedTab() {
        guard let tab = closedTabs.popLast(), let delegate = NSApp.delegate as? AppDelegate else { return }
        let isSession = tab.savedQueryId != nil
        var reopened = QueryTab(name: tab.name, connectionId: tab.connectionId, schemaName: tab.schemaName,
                                document: isSession ? tab.document.forRestore() : tab.document.forReuse())
        reopened.nameIsCustom = tab.nameIsCustom
        reopened.sourceURL = tab.sourceURL
        reopened.savedQueryId = tab.savedQueryId
        let controller = delegate.openTab(reopened, beside: delegate.frontmostWindowController)
        if let savedId = tab.savedQueryId {
            delegate.contentController(for: controller.session)?
                .restoreSessionResults(tabId: reopened.id, savedQueryId: savedId)
        }
    }

    /// The session of the window the user is working in.
    ///
    /// A sheet or a panel is key while it is up, so the sheet's parent is
    /// tried next, then the frontmost main window, then the first session —
    /// the app never has an action with nowhere to put it.
    var keySession: WindowSession? {
        if let session = Self.session(of: NSApp.keyWindow) { return session }
        if let session = Self.session(of: NSApp.keyWindow?.sheetParent) { return session }
        if let session = Self.session(of: NSApp.mainWindow) { return session }
        for window in NSApp.orderedWindows {
            if let session = Self.session(of: window) { return session }
        }
        return sessions.first
    }

    private static func session(of window: NSWindow?) -> WindowSession? {
        (window?.windowController as? MainWindowController)?.session
    }

    /// The session holding tab `tabId` — the window that OWNS it, not the key
    /// one. A notification tap, an App Intent and the workspace activity all
    /// name a tab and must front the window it is in.
    func session(owningTabId tabId: String) -> WindowSession? {
        sessions.first { $0.tabs.contains { $0.id == tabId } }
    }

    /// The first tab anywhere that matches, with the window holding it. The
    /// key window is looked at first, so a tab the user just opened wins over
    /// an older copy in another window.
    func findTab(where predicate: (QueryTab) -> Bool) -> (session: WindowSession, tab: QueryTab)? {
        let ordered = [keySession].compactMap { $0 } + sessions.filter { $0 !== keySession }
        for session in ordered {
            if let tab = session.tabs.first(where: predicate) { return (session, tab) }
        }
        return nil
    }

    // MARK: - Notifications

    /// Posted when connections list changes. Object is the AppStateManager.
    static let connectionsDidChange = Notification.Name("PharosConnectionsDidChange")
    /// Posted when a connection's status changes. UserInfo has "connectionId" key.
    static let connectionStatusDidChange = Notification.Name("PharosConnectionStatusDidChange")
    /// Posted just before tabs are removed via close/closeOthers/closeToRight.
    /// userInfo carries `queryIds: [String]` — the queryIds whose completion
    /// notifications should be suppressed.
    static let queriesWillBeCancelled = Notification.Name("PharosQueriesWillBeCancelled")

    // MARK: - Init

    private init() {}

    // MARK: - Connection Management

    func loadConnections() {
        do {
            connections = try PharosCore.loadConnections()
            // A record may have been renamed: tabs named after it take the
            // new name.
            for session in sessions { session.refreshAutomaticNames() }
            // Initialize all as disconnected
            for config in connections {
                if connectionStatuses[config.id] == nil {
                    connectionStatuses[config.id] = .disconnected
                }
            }
            NotificationCenter.default.post(name: Self.connectionsDidChange, object: self)
        } catch {
            Log.state.error("Failed to load connections: \(error.localizedDescription, privacy: .public)")
        }
    }

    func saveConnection(_ config: ConnectionConfig) {
        do {
            try PharosCore.saveConnection(config)
            // The record the last attempt failed against no longer exists, so
            // the failure no longer describes anything: a port the user has
            // just corrected would otherwise keep showing "Connection refused"
            // beside the badge. A live pool is untouched — editing a connected
            // record does not close it.
            if connectionStatuses[config.id] == .error {
                connectionStatuses[config.id] = .disconnected
                connectionErrors.removeValue(forKey: config.id)
                postStatusChange(config.id)
            }
            loadConnections()
        } catch {
            Log.state.error("Failed to save connection: \(error.localizedDescription, privacy: .public)")
            lastError = "Failed to save connection: \(error.localizedDescription)"
        }
    }

    /// Save as Connection (`true`): an opened DuckDB file or in-memory
    /// database joins the Connections Manager. Remove from Connections
    /// (`false`): it leaves it, and the record stays, so its tabs, Sessions
    /// and history keep their link (`ConnectionVisibility`). The password is
    /// not sent, and an empty one leaves the Keychain alone.
    func setSaved(_ saved: Bool, id: String) {
        guard var record = connections.first(where: { $0.id == id }), record.saved != saved else { return }
        record.saved = saved
        saveConnection(record)
    }

    func deleteConnection(id: String) {
        connectionStatuses.removeValue(forKey: id)
        // Every window that was pointed at the deleted record, not just
        // the key one.
        for session in sessions where session.activeConnectionId == id {
            session.activeConnectionId = nil
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await PharosCore.deleteConnectionAsync(id: id)
                self.loadConnections()
            } catch {
                Log.state.error("Failed to delete connection: \(error.localizedDescription, privacy: .public)")
                self.lastError = "Failed to delete connection: \(error.localizedDescription)"
            }
        }
    }

    /// Persist a new ordering for all connections. Pass the full ordered ID list.
    func reorderConnections(ids: [String]) {
        do {
            try PharosCore.reorderConnections(ids: ids)
            loadConnections()
        } catch {
            Log.state.error("Failed to reorder connections: \(error.localizedDescription, privacy: .public)")
            lastError = "Failed to reorder connections: \(error.localizedDescription)"
        }
    }

    /// Binds tab `tabId` to `connectionId`: applies the connection's default
    /// schema when the connection changes, syncs the global active connection
    /// and schema when the tab is the active one, and connects when the
    /// connection is idle. The toolbar pull-down goes through here.
    ///
    /// "Idle" means `.disconnected` OR `.error`. A failed attempt leaves the
    /// record in `.error`, and nothing clears that by itself — so treating
    /// `.error` as busy made the error STICKY: picking the same connection
    /// again did nothing at all, and the only ways out were File ▸ Connect
    /// (whose own `canConnect` has always allowed `.error`) or a relaunch.
    /// Nothing is held on the failed attempt — the Rust side registers no pool
    /// unless the pool is created — so a repeat attempt is free to run the
    /// whole path again.
    func useConnection(_ connectionId: String, forTabId tabId: String, in session: WindowSession) {
        guard let tab = session.tabs.first(where: { $0.id == tabId }) else { return }
        let connectionChanged = tab.connectionId != connectionId
        let revokedMCP = connectionChanged && !tab.mcpAllowedAppIds.isEmpty
        let newSchema = connections.first(where: { $0.id == connectionId })?.effectiveDefaultSchema ?? "public"
        session.updateTab(id: tabId) {
            $0.connectionId = connectionId
            if connectionChanged {
                $0.schemaName = newSchema
                $0.mcpAllowedAppIds = []
            }
        }
        if tabId == session.activeTabId {
            session.activeConnectionId = connectionId
            if connectionChanged { session.activeSchema = newSchema }
        }
        if revokedMCP {
            (NSApp.delegate as? AppDelegate)?.contentController(for: session)?
                .showAgentNotice(String(localized: "AI app access was turned off for this tab because its connection changed."),
                                 duration: 4.0)
        }
        if connectionChanged {
            noteRecentDuckDBFile(connectionId)
            // The tab left its old DuckDB file: that file may now be unused.
            scheduleDuckDBCloseCheck()
        }
        switch status(for: connectionId) {
        case .disconnected, .error:
            connect(id: connectionId, in: session)
        case .connecting, .connected:
            break
        }
    }

    private var duckDBCloseCheck: DispatchWorkItem?

    /// Close each DuckDB file no tab uses, a few seconds from now. The delay
    /// lets a tab that is replaced at once (openItem, a quick connection
    /// switch back) claim the file again, and the count is taken THEN, when
    /// the closed window's session is gone.
    func scheduleDuckDBCloseCheck() {
        guard !isTerminating else { return }
        duckDBCloseCheck?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.closeUnusedDuckDBFiles() }
        duckDBCloseCheck = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: work)
    }

    private func closeUnusedDuckDBFiles() {
        let ids = DuckDBCloseRule.recordsToClose(
            connections: connections, tabConnectionIds: sessions.flatMap(\.tabs).map(\.connectionId),
            status: { [unowned self] in self.status(for: $0) }, isTerminating: isTerminating)
        for id in ids {
            Log.state.info("Closing DuckDB file no tab uses: \(id, privacy: .public)")
            disconnect(id: id)
        }
    }

    /// Read a connection's catalog again: the metadata cache (completion,
    /// the schema pop-up, the Inspector) and the Database Navigator of every
    /// window on that connection. The one refresh path (N1): File ▸ Refresh
    /// Metadata, Attach / Detach, Clone and Drop, and a DuckDB card that
    /// changed the catalog.
    func refreshMetadata(connectionId: String) {
        MetadataCache.shared.load(connectionId: connectionId, force: true)
        NotificationCenter.default.post(name: .connectionMetadataRefreshRequested, object: connectionId)
    }

    /// Is this tab bound to a DuckDB database file (not in-memory)?
    func isOnDuckDBFile(_ tab: QueryTab) -> Bool {
        guard let id = tab.connectionId, let config = connections.first(where: { $0.id == id }) else { return false }
        return config.isDuckDB && !config.isInMemoryDuckDB
    }

    /// A DuckDB file used from anywhere (the pop-up, the Dock, a connect)
    /// moves to the top of File ▸ Open Recent and of the Files navigator, as
    /// a document does.
    func noteRecentDuckDBFile(_ id: String) {
        guard let config = connections.first(where: { $0.id == id }), config.isDuckDB,
              !config.isInMemoryDuckDB, !config.database.isEmpty else { return }
        RecentFileStore.shared.note([URL(fileURLWithPath: config.database)])
    }

    /// Why the last connect attempt for a connection did not succeed, keyed by
    /// connection id. A `.error` status says THAT it failed; this says why, so
    /// the connections form can show the reason beside the badge.
    @Published private(set) var connectionErrors: [String: String] = [:]

    /// The SQL dialect a connection speaks, for the model's instructions.
    func dialectName(for connectionId: String?) -> String {
        guard let connectionId else { return DatabaseEngine.postgres.dialectName }
        return (connections.first { $0.id == connectionId }?.engine ?? .postgres).dialectName
    }

    func connectionError(for connectionId: String) -> String? {
        connectionErrors[connectionId]
    }

    /// Connects, asking the device owner to authenticate first when the record
    /// requires it.
    ///
    /// The status goes to `.connecting` before the prompt, so the toolbar is not
    /// silent while the sheet is up. A CANCEL returns it to `.disconnected`, not
    /// `.error`: nothing failed, and an error state here would be sticky.
    ///
    /// `session` is the window the attempt belongs to — the one whose active
    /// connection and active tab follow a success. It defaults to the key
    /// window's, which is what a menu command or a Shortcut means.
    func connect(id: String, in session: WindowSession? = nil) {
        let target = session ?? keySession
        guard let config = connections.first(where: { $0.id == id }),
              config.requiresAuthentication,
              // A DuckDB record has no password to guard; the form hides the switch.
              !config.isDuckDB,
              // A gate this connection passed moments ago still counts. One
              // connect can reach here three times in a few seconds — the
              // first attempt, the password prompt behind it, and the status
              // refresh after the password is typed — and gating each would
              // show three system prompts for one action while proving
              // nothing the first did not. See `DeviceOwnerGateRecency`.
              !gateIsFresh(for: id) else {
            performConnect(id: id, in: target)
            return
        }

        connectionStatuses[id] = .connecting
        connectionErrors.removeValue(forKey: id)
        postStatusChange(id)

        let name = DisplayEscape.escapedTrimmed(config.name)
        Task { @MainActor in
            switch await DeviceOwnerGate.authenticate(
                reason: String(localized: "connect to \(name)")
            ) {
            case .authenticated:
                self.noteGatePassed(for: id)
                self.performConnect(id: id, in: target)
            case .cancelled:
                self.connectionStatuses[id] = .disconnected
                self.postStatusChange(id)
            case .failed(let reason):
                self.connectionErrors[id] = reason
                self.connectionStatuses[id] = .error
                self.postStatusChange(id)
                Log.state.error("Connection gate refused: \(reason, privacy: .public)")
            }
        }
    }

    /// Relaunch restore opens the DuckDB files the restored tabs use again
    /// (Q4, decision 3; `RestoreConnectPolicy`), each once, in the window of
    /// the first tab that names it. Quietly: a file that is gone or locked
    /// says so in its tab's context row, not in an alert at launch.
    private func reopenRestoredDuckDBFiles() {
        let tabs = sessions.flatMap { session in session.tabs.map { (session, $0.connectionId) } }
        let ids = RestoreConnectPolicy.recordsToOpen(
            tabConnectionIds: tabs.map(\.1), connections: connections, status: { [unowned self] in self.status(for: $0) })
        for id in ids {
            markQuietConnect(id)
            connect(id: id, in: tabs.first { $0.1 == id }?.0)
        }
    }

    /// Open the connections whose "Connect when Pharos starts" is set.
    ///
    /// Call AFTER the restore has FINISHED (`restoreSession`'s completion):
    /// it may have opened DuckDB files again, and `LaunchConnectPolicy` skips
    /// a connection that is open or opening rather than asking twice.
    ///
    /// Connections that will put a Touch ID prompt on screen are opened ONE
    /// AT A TIME, and last. Several `DeviceOwnerGate` prompts raised together
    /// stack on one another, and the user cannot tell which connection each
    /// belongs to. With no gated connection in the list, they all go at once,
    /// because there is nothing to queue behind.
    ///
    /// Nothing here blocks the launch: every connect is already a `Task`, and
    /// a connection that never answers leaves its own row spinning rather
    /// than holding up the window.
    func connectFlaggedConnectionsAtLaunch() {
        // Saved records only. A not-saved file cannot carry the flag (only the
        // Connections Manager sets it), so this is belt and braces.
        let candidates = ConnectionVisibility.listed(connections).map { config in
            LaunchConnectPolicy.Candidate(
                id: config.id,
                name: config.name,
                connectOnLaunch: config.connectOnLaunch,
                isAlreadyConnected: connectionStatuses[config.id] == .connected
                    || connectionStatuses[config.id] == .connecting,
                requiresAuthentication: config.requiresAuthentication)
        }
        let toOpen = LaunchConnectPolicy.connectionsToOpen(candidates)
        guard !toOpen.isEmpty else { return }

        Log.state.info("Opening \(toOpen.count, privacy: .public) connection(s) marked connect-on-launch")

        // A DuckDB file that went missing since the last run shows in its tab,
        // not as an alert at launch (HIG Alerts).
        for candidate in toOpen { markQuietConnect(candidate.id) }
        guard LaunchConnectPolicy.needsSerialPrompts(toOpen) else {
            for candidate in toOpen { connect(id: candidate.id, in: keySession) }
            return
        }

        // One at a time, each waiting for the one before to leave `.connecting`
        // — which is what keeps two Touch ID prompts off the screen together.
        Task { @MainActor in
            for candidate in toOpen {
                connect(id: candidate.id, in: keySession)
                await waitWhileConnecting(id: candidate.id)
            }
        }
    }

    /// Wait until `id` is no longer `.connecting`, or until the budget runs
    /// out. The budget matters: a connection that never answers must not
    /// strand the connections queued behind it for the life of the session.
    private func waitWhileConnecting(id: String, budget: TimeInterval = 60) async {
        let deadline = Date().addingTimeInterval(budget)
        while connectionStatuses[id] == .connecting, Date() < deadline {
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
    }

    /// When the device-owner gate last passed, per connection. Not persisted
    /// and never written down: it dies with the process, which is the point.
    private var gatePassedAt: [String: Date] = [:]

    /// Record that the gate passed for this connection. Called by the connect
    /// path and by the password prompt, so one proof covers the whole piece
    /// of work rather than each step of it.
    func noteGatePassed(for id: String) {
        gatePassedAt[id] = Date()
    }

    /// Whether this connection's gate passed recently enough to stand in for
    /// another. A later, separate attempt is gated again.
    func gateIsFresh(for id: String) -> Bool {
        guard let passedAt = gatePassedAt[id] else { return false }
        return DeviceOwnerGateRecency.isFresh(passedAt: passedAt)
    }

    /// Forget every remembered gate pass. Called beside the session-password
    /// clearing on sleep: if the typed passwords go, the proof that the owner
    /// was present must go with them.
    func forgetGatePasses() {
        gatePassedAt.removeAll()
    }

    /// Open a DuckDB record read-only for this connect only: the answer to a
    /// file another process holds for writing (`PasswordPromptCoordinator`).
    func connect(id: String, readOnly: Bool) {
        guard readOnly else { connect(id: id); return }
        performConnect(id: id, in: keySession, readOnly: true)
    }

    /// DuckDB records whose next connect may create a missing file.
    private var pendingCreate: Set<String> = []
    /// Connects Pharos started on its own (connect on launch, App Intents): a
    /// missing file then shows in the tab's context row, not as an alert.
    private var quietConnects: Set<String> = []

    /// Let `id`'s next connect create its DuckDB file if it is missing: the
    /// user asked for a new database (File ▸ New DuckDB Database…, Create
    /// Empty Database). Every other connect refuses a missing file.
    func allowCreateOnNextConnect(_ id: String) {
        pendingCreate.insert(id)
    }

    /// Connect, creating a missing DuckDB file.
    func connect(id: String, create: Bool) {
        if create { allowCreateOnNextConnect(id) }
        connect(id: id)
    }

    /// Connections that a helper connects for its own use (the Attach
    /// PostgreSQL Connection sheet): no window follows them, so the DuckDB
    /// window that attaches one keeps its own connection and navigator. Held
    /// until `endConnectWithoutWindow`, so a retry after a password prompt
    /// leaves the windows alone too.
    private var windowlessConnects: Set<String> = []

    /// Connect `id` without moving any window to it.
    func connectWithoutWindow(id: String) {
        windowlessConnects.insert(id)
        connect(id: id)
    }

    /// The helper that called `connectWithoutWindow` is done with the connect.
    func endConnectWithoutWindow(id: String) {
        windowlessConnects.remove(id)
    }

    /// Mark the next connect of `id` as one Pharos started on its own.
    func markQuietConnect(_ id: String) {
        quietConnects.insert(id)
    }

    /// Whether the connect that just ended was one Pharos started on its own
    /// (and forget it).
    func takeQuietConnect(_ id: String) -> Bool {
        quietConnects.remove(id) != nil
    }

    private func performConnect(id: String, in session: WindowSession?, readOnly: Bool = false) {
        // Read now: the helper may end its windowless connect (Cancel) while
        // this attempt is still in the core.
        let session = windowlessConnects.contains(id) ? nil : session
        connectionStatuses[id] = .connecting
        connectionErrors.removeValue(forKey: id)
        postStatusChange(id)

        Task {
            // A disconnect of this record still in the core finishes first.
            if let pending = self.disconnecting[id] { await pending.value }
            do {
                let create = self.pendingCreate.remove(id) != nil
                let info = readOnly
                    ? try await PharosCore.connectReadOnly(connectionId: id)
                    : create
                        ? try await PharosCore.connectCreate(connectionId: id)
                        : try await PharosCore.connect(connectionId: id)
                if info.status == .connected {
                    self.quietConnects.remove(id)
                    self.noteRecentDuckDBFile(id)
                    let recordReadOnly = self.connections.first { $0.id == id }?.readOnly ?? false
                    self.readOnlyReasons[id] = readOnly ? .otherAppHoldsFile : recordReadOnly ? .recordSetting : nil
                } else {
                    self.readOnlyReasons[id] = nil
                }
                self.connectionStatuses[id] = info.status
                // A refused connection comes back as a value, not a throw, so
                // without this the reason was lost and the toolbar only turned
                // red.
                if info.status == .error {
                    let reason = info.error ?? String(localized: "No reason given.")
                    // The RAW reason is kept, marker and all: `SshSecretPrompt`
                    // reads it to tell a bastion that refused our identity from
                    // every other failure. Display sites humanise it.
                    self.connectionErrors[id] = reason
                    Log.state.error("Connection failed: \(SshTunnelAuthError.humanised(reason), privacy: .public)")
                }
                // Only the window that asked follows the new connection. A
                // second window stays on whatever it was showing.
                if let session {
                    session.activeConnectionId = id

                    // ONE schema, applied to the window AND to the active tab,
                    // so the toolbar's selector and the navigator never name
                    // different schemas. The tab's own schema wins: a tab
                    // restored at launch is linked to the schema it had last
                    // run, and "connect" keeps that link (the user asked for
                    // exactly this after a restored tab came back on the
                    // default instead). The connection's configured default
                    // is for a tab that has not chosen. See `ConnectSchema`.
                    let tabSchema = session.activeTab.flatMap {
                        $0.connectionId == id ? $0.schemaName : nil
                    }
                    let schema = ConnectSchema.resolve(
                        tabSchema: tabSchema,
                        configured: self.connections.first(where: { $0.id == id })?.defaultSchema,
                        windowRemembered: session.activeSchema,
                        engineDefault: self.connections.first(where: { $0.id == id })?.engine.defaultSchema ?? "public")
                    session.activeSchema = schema

                    if let tabId = session.activeTabId {
                        session.updateTab(id: tabId) { tab in
                            if tab.connectionId == id { tab.schemaName = schema }
                        }
                    }
                }
                self.postStatusChange(id)
            } catch {
                self.connectionStatuses[id] = .error
                self.connectionErrors[id] = error.localizedDescription
                self.postStatusChange(id)
                Log.state.error("Connection failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    func disconnect(id: String) {
        readOnlyReasons[id] = nil
        // Disconnected at once, before the core is done: a connect started
        // meanwhile (a tab reopening the file) waits for this one to finish
        // (`performConnect`), so it never meets a half-closed record.
        connectionStatuses[id] = .disconnected
        for session in sessions where session.activeConnectionId == id {
            session.activeConnectionId = nil
        }
        postStatusChange(id)
        let task = Task {
            do {
                try await PharosCore.disconnect(connectionId: id)
                // The core closed every tab connection on this server first.
                TabSessionMonitor.shared.forgetConnection(id)
            } catch {
                Log.state.error("Disconnect failed: \(error.localizedDescription, privacy: .public)")
            }
        }
        disconnecting[id] = task
        Task {
            await task.value
            if self.disconnecting[id] == task { self.disconnecting[id] = nil }
        }
    }

    /// Connections open read-only now, and why: the record's setting, or the
    /// lock alert's one-time read-only open. Drives the context row's badge.
    @Published private(set) var readOnlyReasons: [String: ReadOnlyReason] = [:]

    /// Disconnects the core has not finished, by connection id.
    private var disconnecting: [String: Task<Void, Never>] = [:]

    // MARK: - Settings

    /// Set when the settings the core sent could not be decoded at launch.
    /// While it is set `saveSettings` refuses to write: `settings` holds the
    /// Swift default, not the user's values, and saving it would overwrite the
    /// stored blob with defaults. The core keeps its own copy of an unreadable
    /// blob (`app_settings_backup`); this guards the OTHER failure, a Swift
    /// field with no Rust mirror, which the core cannot see.
    private(set) var settingsLoadFailed = false

    /// The message shown when a save is refused. One string so the pane and
    /// the log say the same thing.
    static let settingsNotSavedMessage = String(
        localized: "Settings could not be read at launch; changes are not saved so the stored settings are kept.")

    func loadSettings() {
        do {
            settings = try PharosCore.loadSettings()
            settingsLoadFailed = false
        } catch {
            settingsLoadFailed = true
            Log.state.error("Failed to load settings: \(error.localizedDescription, privacy: .public)")
            // No migration on this path: `settings` holds the Swift defaults,
            // not the user's values, so folding the legacy keys in and saving
            // would write those defaults over the stored blob — the very thing
            // `settingsLoadFailed` exists to prevent.
            return
        }

        // Only after a successful load. The legacy keys are removed as they
        // are read, so this does nothing on every launch after the first.
        var migrated = settings
        if SettingsMigration.migrate(from: .standard, into: &migrated) {
            Log.state.info("Migrated legacy UserDefaults preferences into AppSettings")
            saveSettings(migrated)
        }
    }

    func saveSettings(_ newSettings: AppSettings) {
        guard !settingsLoadFailed else {
            Log.state.error("Refusing to save settings: \(Self.settingsNotSavedMessage, privacy: .public)")
            lastError = Self.settingsNotSavedMessage
            return
        }
        do {
            try PharosCore.saveSettings(newSettings)
            settings = newSettings
        } catch {
            Log.state.error("Failed to save settings: \(error.localizedDescription, privacy: .public)")
            lastError = "Failed to save settings: \(error.localizedDescription)"
        }
    }

    // MARK: - Workspace History Snapshots

    /// Build the upsert payload capturing a tab's current editor snapshot for the
    /// given workspace id. Returns nil if the tab has no connection.
    func workspaceUpsertPayload(for tab: QueryTab, workspaceId: String) -> WorkspaceUpsert? {
        guard let connId = tab.connectionId else { return nil }
        let connName = connections.first { $0.id == connId }?.name ?? connId
        let stored = CardPersistence.encode(tab.document)
        return WorkspaceUpsert(
            id: workspaceId,
            name: nil,
            nameIsCustom: false,
            connectionId: connId,
            connectionName: connName,
            editorText: stored.text,
            // Legacy column: variables are app-wide now (`QueryVariableStore`),
            // so every snapshot writes an empty list and nothing reads it back.
            variablesJson: "[]",
            cursorPosition: nil,
            cardsJson: stored.json
        )
    }

    /// Flush a final editor snapshot for every tab already bound to a workspace.
    /// Called on tab close and app termination so the last edits are persisted.
    func snapshotWorkspaces() {
        for session in sessions {
            for tab in session.tabs where tab.workspaceId != nil {
                guard let payload = workspaceUpsertPayload(for: tab, workspaceId: tab.workspaceId!) else { continue }
                try? PharosCore.upsertWorkspace(payload)
            }
        }
    }

    // MARK: - Session (open tabs across launches)

    /// Set by the `tabs` / `activeTabId` hooks. The autosave timer writes only
    /// when it is set, so an idle app never touches the database.
    private var sessionDirty = false
    private var sessionAutosaveTimer: Timer?
    /// True from `prepareSessionRestore()` until the restore finishes. It gates
    /// `ensureTab()` (no stray "New Tab 1") and `snapshotSession()` (a half-built
    /// tab set must never overwrite the stored one).
    private(set) var isRestoringSession = false
    private var pendingSession: Session?

    /// Write every open tab group — its frame, its tabs in tab-bar order and
    /// its selected tab — to the store. Called from the autosave timer and from
    /// `applicationShouldTerminate`.
    ///
    /// Every query tab is a window, and the store's "window" row is a native
    /// TAB GROUP: its tabs are the group's windows, in the order the user left
    /// them (dragged tabs included), and `isActive` marks the selected one.
    ///
    /// With NO window open this writes nothing at all. The app outlives its
    /// last window (`applicationShouldTerminateAfterLastWindowClosed` is
    /// false), and rewriting the table empty there would throw away the tab
    /// set the user left behind — the damage the Phase 6 disclosure names.
    func snapshotSession() {
        guard !isRestoringSession else { return }
        let groups = tabGroups()
        guard !groups.isEmpty else { return }
        let windows = groups.enumerated().map { groupIndex, group -> SessionWindow in
            let saved = group.sessions.enumerated().compactMap { idx, session -> SessionTab? in
                guard let tab = session.tab else { return nil }
                let stored = CardPersistence.encode(tab.document)
                return SessionTab(
                    tabIndex: idx,
                    workspaceId: tab.workspaceId,
                    name: tab.name,
                    nameIsCustom: tab.nameIsCustom,
                    connectionId: tab.connectionId,
                    schemaName: tab.schemaName,
                    sql: stored.text,
                    cursorPosition: 0,
                    // Legacy field, kept for the wire shape; never read back.
                    variablesJson: nil,
                    isActive: session === group.selected,
                    cardsJson: stored.json,
                    sourcePath: tab.sourceURL?.path,
                    savedQueryId: tab.savedQueryId,
                    mcpAllowedAppsJson: Self.encodeMCPAllowedApps(tab.mcpAllowedAppIds),
                    mcpRestrictToSchema: tab.mcpRestrictToSchema
                )
            }
            return SessionWindow(
                windowId: group.sessions[0].id,
                windowIndex: groupIndex,
                frame: (group.selected ?? group.sessions[0]).frameDescription,
                tabs: saved
            )
        }
        do {
            try PharosCore.saveSession(Session(windows: windows))
            sessionDirty = false
        } catch {
            Log.state.error("Failed to save session: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// The open tab groups, each in tab-bar order, the groups in the order
    /// their first window was made. A window not in a group is a group of one.
    private func tabGroups() -> [(sessions: [WindowSession], selected: WindowSession?)] {
        let controllers = (NSApp.delegate as? AppDelegate)?.windowControllers ?? []
        func session(of window: NSWindow) -> WindowSession? {
            (window.windowController as? MainWindowController)?.session
        }
        var seen = Set<ObjectIdentifier>()
        var groups: [(sessions: [WindowSession], selected: WindowSession?)] = []
        for session in sessions {
            guard !seen.contains(ObjectIdentifier(session)),
                  let window = controllers.first(where: { $0.session === session })?.window else { continue }
            let members = (window.tabGroup?.windows ?? [window]).compactMap(session(of:))
                .filter { member in sessions.contains { $0 === member } }
            guard !members.isEmpty else { continue }
            members.forEach { seen.insert(ObjectIdentifier($0)) }
            let selected = window.tabGroup?.selectedWindow.flatMap(session(of:)) ?? members.first
            groups.append((members, selected))
        }
        return groups
    }

    /// Start the session autosave at the interval the user chose
    /// (Settings ▸ General ▸ Session). Idempotent.
    ///
    /// An interval of 0 is "off": no timer runs, and the session is written
    /// only at quit and on the other explicit snapshots. Turning it off does
    /// NOT mean losing the session.
    func startSessionAutosave() {
        guard sessionAutosaveTimer == nil else { return }
        restartSessionAutosave()
    }

    /// Put the timer on the current interval. Called when the interval
    /// changes, so a new value takes effect without a relaunch.
    func restartSessionAutosave() {
        sessionAutosaveTimer?.invalidate()
        sessionAutosaveTimer = nil
        let interval = TimeInterval(settings.session.autosaveIntervalSeconds)
        guard interval > 0 else { return }
        let timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.sessionDirty else { return }
                self.snapshotSession()
            }
        }
        // A sixth of the period, so a short interval keeps its shape and a
        // long one still lets the system coalesce wake-ups.
        timer.tolerance = interval / 6
        sessionAutosaveTimer = timer
    }

    /// Read the stored session and, if it has any tab, hold back `ensureTab()`.
    /// Call BEFORE the first main window is built: its content controller asks
    /// for a tab as soon as its view loads.
    func prepareSessionRestore() {
        guard settings.query.restoreOpenTabs else { return }
        guard let stored = try? PharosCore.loadSession(),
              stored.windows.contains(where: { !$0.tabs.isEmpty }) else { return }
        pendingSession = stored
        isRestoringSession = true
    }

    /// The stored window the first main window should adopt — its frame, before
    /// that window is shown. Nil when nothing is being restored.
    var pendingFirstWindowFrame: NSRect? {
        // Settings ▸ General ▸ Session. Off restores the TABS but lets the
        // window manager place the window, which is what a user with a
        // changed display arrangement wants.
        guard settings.session.restoreWindowFrames else { return nil }
        return pendingSession?.windows.min { $0.windowIndex < $1.windowIndex }?
            .frame.flatMap(SessionWindow.rect(from:))
    }

    /// Put the stored tab groups back: each stored "window" is one native tab
    /// group, its tabs in order, its selected tab in front. Call AFTER the
    /// first main window is on screen: it takes the first stored tab, and a
    /// tab bound to a workspace is rebuilt by its window's
    /// `ContentViewController`, which must be alive and observing.
    func restoreSession(then finished: @escaping @MainActor () -> Void = {}) {
        guard let stored = pendingSession, let delegate = NSApp.delegate as? AppDelegate else {
            startSessionAutosave()
            finished()
            return
        }
        pendingSession = nil

        Task { @MainActor in
            let groups = stored.windows.sorted { $0.windowIndex < $1.windowIndex }
            // One tab at a time: the workspace handler rebuilds off the main
            // thread, so two at once would land in completion order rather
            // than the order they were saved.
            var first = delegate.windowControllers.first
            for group in groups {
                let tabs = group.tabs.sorted { $0.tabIndex < $1.tabIndex }
                var members: [MainWindowController] = []
                for saved in tabs {
                    let draft = self.draftTab(saved)
                    let controller: MainWindowController
                    if let launch = first {
                        // The window the delegate already built and showed.
                        launch.session.install(draft)
                        controller = launch
                        first = nil
                    } else if let head = members.first {
                        controller = delegate.openTab(draft, beside: head, select: false)
                    } else {
                        let frame = self.settings.session.restoreWindowFrames
                            ? group.frame.flatMap(SessionWindow.rect(from:)) : nil
                        controller = delegate.openMainWindow(frame: frame, tab: draft)
                    }
                    members.append(controller)
                    var tabId = draft.id
                    if let wsId = saved.workspaceId,
                       let restored = await self.restoreWorkspaceTab(saved, workspaceId: wsId, in: controller.session) {
                        tabId = restored
                    }
                    // A Session's saved results go back on the cards that
                    // still show the saved runs; cards run since then have
                    // their results from the workspace.
                    if let savedId = saved.savedQueryId {
                        delegate.contentController(for: controller.session)?
                            .restoreSessionResults(tabId: tabId, savedQueryId: savedId)
                    }
                }
                let active = tabs.firstIndex(where: \.isActive).flatMap { $0 < members.count ? members[$0] : nil }
                (active ?? members.first)?.window?.makeKeyAndOrderFront(nil)
            }

            self.isRestoringSession = false
            for session in self.sessions { session.ensureTab() }
            self.sessionDirty = false
            self.startSessionAutosave()
            self.reopenRestoredDuckDBFiles()
            finished()
        }
    }

    /// Ask the window's `ContentViewController` to rebuild a workspace tab, then
    /// wait for it to appear. Returns nil when the workspace no longer exists
    /// (the handler stays silent in that case, so the wait is what detects it).
    @discardableResult
    private func restoreWorkspaceTab(_ saved: SessionTab,
                                     workspaceId: String,
                                     in session: WindowSession) async -> String? {
        if let existing = session.tabs.first(where: { $0.workspaceId == workspaceId }) { return existing.id }
        // Named, not broadcast: every open window observes `.openWorkspace`,
        // and without the session id each of them would rebuild the tab.
        // The session row's cards are the newer copy (the workspace row is
        // written on runs and closes): the reopen prefers them.
        var info: [String: Any] = ["workspaceId": workspaceId, "sessionId": session.id, "sessionText": saved.sql]
        if let json = saved.cardsJson { info["sessionCardsJson"] = json }
        NotificationCenter.default.post(name: .openWorkspace, object: nil, userInfo: info)
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            try? await Task.sleep(nanoseconds: 40_000_000)
            guard let tab = session.tabs.first(where: { $0.workspaceId == workspaceId }) else { continue }
            // The workspace row does not store the schema, the file or the
            // saved query, so those come from the session.
            session.updateTab(id: tab.id) {
                // A custom name is the session row's, not the workspace's: it
                // is the one the tab had when the app quit. An automatic name
                // stays as the restore numbered it.
                if saved.nameIsCustom { $0.name = saved.name }
                $0.nameIsCustom = saved.nameIsCustom
                $0.schemaName = saved.schemaName
                $0.sourceURL = saved.sourcePath.map { URL(fileURLWithPath: $0) }
                $0.savedQueryId = saved.savedQueryId
                $0.mcpAllowedAppIds = Self.decodeMCPAllowedApps(saved.mcpAllowedAppsJson)
                $0.mcpRestrictToSchema = saved.mcpRestrictToSchema
            }
            return tab.id
        }
        return nil
    }

    /// A tab rebuilt straight from its session row. A workspace tab opens as
    /// this draft first, and its window then swaps the workspace in; when the
    /// workspace row is gone, the draft is what the user gets back.
    private func draftTab(_ saved: SessionTab) -> QueryTab {
        // The connection is recorded, not dialled here. When the restore ends,
        // `reopenRestoredDuckDBFiles` opens the DuckDB files the tabs use; a
        // server connection is never opened by a restore.
        var tab = QueryTab(name: saved.name, connectionId: saved.connectionId, schemaName: saved.schemaName,
                           document: CardPersistence.decode(json: saved.cardsJson, text: saved.sql),
                           mcpAllowedAppIds: Self.decodeMCPAllowedApps(saved.mcpAllowedAppsJson),
                           mcpRestrictToSchema: saved.mcpRestrictToSchema)
        // A row written before automatic names recorded "Query N" and the
        // model's suggestions as not custom, so those tabs take an automatic
        // name now and a name the user typed stays.
        tab.nameIsCustom = saved.nameIsCustom
        tab.sourceURL = saved.sourcePath.map { URL(fileURLWithPath: $0) }
        tab.savedQueryId = saved.savedQueryId
        return tab
    }

    private static func encodeMCPAllowedApps(_ appIds: [String]) -> String? {
        guard !appIds.isEmpty, let data = try? JSONEncoder().encode(appIds) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func decodeMCPAllowedApps(_ json: String?) -> [String] {
        guard let json, let data = json.data(using: .utf8),
              let decoded = try? JSONDecoder().decode([String].self, from: data) else { return [] }
        return Array(Set(decoded)).sorted()
    }

    // MARK: - Helpers

    var activeConnection: ConnectionConfig? {
        guard let id = keySession?.activeConnectionId else { return nil }
        return connections.first { $0.id == id }
    }

    func status(for connectionId: String) -> ConnectionStatus {
        connectionStatuses[connectionId] ?? .disconnected
    }

    /// A query failed in a way that means the CONNECTION is gone, not that
    /// the SQL was wrong. Move it to Error so the toolbar glyph tells the
    /// truth and Connect becomes available again.
    ///
    /// This closes a gap recorded during the SSH tunnel work: nothing in the
    /// app ever moved a connection to Error because of a failed QUERY — only
    /// the connect path did — so a dead tunnel showed a green glyph, and
    /// Connect then did nothing because `canConnect` treats `.connected` as
    /// busy and the user had to press Disconnect first.
    ///
    /// Deliberately narrow: `ConnectionLossClassifier` refuses to call a
    /// statement timeout or a cancellation a loss, because dropping the pool
    /// on the single most common failure in this app would disconnect the
    /// user every time a query ran long.
    func markConnectionLost(id: String, reason: String) {
        let engine = connections.first(where: { $0.id == id })?.engine ?? .postgres
        guard ConnectionLossClassifier.isConnectionLoss(reason, engine: engine) else { return }
        guard connectionStatuses[id] != .error else { return }
        connectionStatuses[id] = .error
        connectionErrors[id] = reason
        // The pool on the Rust side is already unusable; drop ours so a
        // reconnect builds a new one rather than handing back the dead pool.
        for session in sessions where session.activeConnectionId == id {
            session.activeConnectionId = nil
        }
        postStatusChange(id)
        Log.state.error("Connection \(id, privacy: .public) marked lost: \(reason, privacy: .public)")
    }

    private func postStatusChange(_ connectionId: String) {
        NotificationCenter.default.post(
            name: Self.connectionStatusDidChange,
            object: self,
            userInfo: ["connectionId": connectionId]
        )
    }

    /// Cancel in-flight queries for the given tabs (FFI cancel) and post a
    /// notification so observers (e.g. ContentViewController) can suppress
    /// completion notifications for these queryIds.
    func cancelQueries(beforeClosing closingTabs: [QueryTab]) {
        var queryIds: [String] = []
        for tab in closingTabs {
            guard let connectionId = tab.connectionId else { continue }
            for q in tab.runningQueries {
                queryIds.append(q.id)
                Task {
                    _ = try? await PharosCore.cancelQuery(connectionId: connectionId, queryId: q.id)
                }
            }
        }
        if !queryIds.isEmpty {
            NotificationCenter.default.post(
                name: Self.queriesWillBeCancelled,
                object: nil,
                userInfo: ["queryIds": queryIds]
            )
        }
    }

    /// Open a file as a new editor tab. Ensures the main window exists
    /// and is frontmost, then routes to its `ContentViewController`.
    ///
    /// This is the single entry point used by `File > Open…`,
    /// `application(_:open:)`, and any future drag-to-dock handlers.
    @MainActor
    func openTextFile(at url: URL) {
        guard let app = NSApp.delegate as? AppDelegate else { return }
        // The file opens in the window the user is in, or in a new one when
        // the app has none.
        let controller = app.showMainWindow()
        controller.splitViewController.contentVC.openTextFile(at: url)
    }
}
