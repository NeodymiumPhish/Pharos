import AppKit
import Combine

/// Delegate for EditorPaneVC events that need to be handled by the parent.
protocol EditorPaneDelegate: AnyObject {
    func editorPane(_ pane: EditorPaneVC, didChangeActiveTab tabId: String?)
    /// The context row's connection pop-up: move the tab to this connection
    /// (asking first when that would roll back an open transaction).
    func editorPane(_ pane: EditorPaneVC, didChooseConnection connectionId: String)
    /// The context row's Connect / Try Again.
    func editorPaneDidRequestConnect(_ pane: EditorPaneVC)
    func editorPaneDidRequestSave(_ pane: EditorPaneVC)
    func editorPaneDidRequestSaveAs(_ pane: EditorPaneVC)
    func editorPaneDidRequestExportAsSQL(_ pane: EditorPaneVC)
    func editorPaneDidRequestShowErrors(_ pane: EditorPaneVC)
    /// A `{{` completion row was accepted, or a `{{name}}` token was clicked:
    /// show that variable (creating it when no variable has the name).
    func editorPane(_ pane: EditorPaneVC, didChooseVariable name: String)

    // Query cards
    func editorPane(_ pane: EditorPaneVC, didRequestRunCard cardId: String, mode: CardRunMode)
    func editorPane(_ pane: EditorPaneVC, didRequestViewResultsOfCard cardId: String)
    func editorPane(_ pane: EditorPaneVC, didRequestCancelCard cardId: String)
    func editorPane(_ pane: EditorPaneVC, didRequestRenameCard cardId: String)
    func editorPane(_ pane: EditorPaneVC, didRequestClearResultsOfCard cardId: String)
    func editorPane(_ pane: EditorPaneVC, didDeleteCard cardId: String, inTab tabId: String)
    func editorPane(_ pane: EditorPaneVC, didEditCard cardId: String)
    /// The card's notes changed (`final` once the user leaves them).
    func editorPane(_ pane: EditorPaneVC, didEditNotesOfCard cardId: String, final: Bool)
    /// What the card's name row shows that only the results side knows.
    func editorPane(_ pane: EditorPaneVC, statusOf card: QueryCard, inTab tabId: String) -> CardStackVC.CardStatus
}

/// The editor area: the tab bar, the header row, and the active tab's query
/// cards (`CardStackVC`). It shows `WindowSession.activeTab`.
///
/// Query variables are not here. They are app-wide (`QueryVariableStore`) and
/// edited in the Variable Manager window; this pane highlights the names the
/// tab's connection can use (`VariableScope`).
class EditorPaneVC: NSViewController {

    /// One completion list for every card of the window.
    let completionProvider = SQLCompletionProvider()
    let cardStack: CardStackVC

    // Editor toolbar (below tab bar)
    /// The header row under the tab bar. Painted the same ground as the tab
    /// bar so the two read as one strip of chrome, not two surfaces.
    private let editorToolbar = EditorHeaderRowView()
    private let formatButton = NSButton()
    /// Whether the cards offer "Describe the query". Kept here, from the
    /// availability sink, for the `@Published` `willSet` reason spelled out
    /// in `ModelAvailability.publisher(for:)`.
    private var describeQueryAvailable = ModelAvailability.shared.isAvailable(for: .describeQuery)
    /// The keys, enum labels and comments last fetched for a draft, so the
    /// fetch that starts when a description opens is the one its draft uses.
    private var draftFacts: (key: String, started: Date, task: Task<[String: SchemaDraftFacts], Never>)?
    /// The table definitions read for drafts, by connection and table, with
    /// when each was read: a retry, or the next card's draft, does not ask
    /// the database for the same DDL again.
    private var draftDefinitions: [String: (read: Date, definition: DraftCatalog.Definition)] = [:]
    /// "Format as SQL list" — hidden until a paste qualifies for the offer.
    private let formatListButton = NSButton()
    private let saveDropdown = NSPopUpButton(frame: .zero, pullsDown: true)
    /// The `{{name}}`s the tab uses, each with Change To (`EditorPaneVC+Variables`).
    let variablesDropdown = NSPopUpButton(frame: .zero, pullsDown: true)
    private let newCardButton = NSButton()
    private let mcpAccessButton = NSButton()
    private let collapseAllButton = NSButton()

    /// Per-tab failure indicator. Hidden until the pane's active tab has a
    /// failure in its log.
    let errorButton = ErrorBadgeButton()

    /// The connection the cards' variables were last applied for.
    var appliedVariableConnectionId: String?

    weak var delegate: EditorPaneDelegate?

    let session: WindowSession
    let stateManager = AppStateManager.shared
    let metadataCache = MetadataCache.shared
    /// The tab's connection › schema, its state and its transaction chip, at
    /// the start of the header row (`EditorPaneVC+TabContext.swift`).
    let tabContextBar = TabContextBar()
    /// Ticks once a second while a transaction is open, for the chip's age.
    var transactionChipTimer: Timer?
    private var cancellables = Set<AnyCancellable>()

    // MARK: - Init

    init(session: WindowSession) {
        self.session = session
        self.cardStack = CardStackVC(completionProvider: completionProvider)
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) not implemented")
    }

    // MARK: - View Lifecycle

    /// The pane's whole header: the tab's context row (connection › schema,
    /// state, transaction chip, then the editor's buttons). The tab bar is the
    /// window's own (native window tabs). 36, to hold regular-size pop-up
    /// buttons; the pane is still shorter than it was with its own tab bar.
    private let editorToolbarHeight: CGFloat = 36
    private var totalHeaderHeight: CGFloat { editorToolbarHeight }

    override func loadView() {
        let container = NSView()
        container.wantsLayer = true
        self.view = container

        // Editor toolbar
        setupEditorToolbar()

        wireCardStack()
        addChild(cardStack)

        // Highlight the app-wide variable names in the cards and offer them
        // after `{{`, and follow the store: an edit in any window's sidebar
        // reaches every card.
        applyQueryVariables()
        NotificationCenter.default.addObserver(
            self, selector: #selector(queryVariablesDidChange(_:)),
            name: QueryVariableStore.didChange, object: nil)

        container.addSubview(editorToolbar)
        container.addSubview(cardStack.view)
        wireTabContext()
        NotificationCenter.default.addObserver(
            self, selector: #selector(tabSessionDidChange(_:)),
            name: TabSessionMonitor.didChange, object: nil)

        NSLayoutConstraint.activate([
            editorToolbar.topAnchor.constraint(equalTo: container.topAnchor),
            editorToolbar.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            editorToolbar.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            editorToolbar.heightAnchor.constraint(equalToConstant: editorToolbarHeight),
        ])

        // The card stack uses frame-based layout — positioned in viewDidLayout.
        cardStack.view.frame = NSRect(
            x: 0, y: 0,
            width: container.bounds.width,
            height: max(0, container.bounds.height - totalHeaderHeight)
        )

        // Observe the active tab. Settled publisher, no run-loop hop: the
        // cards of the new tab are on screen by the time `selectTab` returns
        // (see `AppStateManager.tabsSettled`).
        session.activeTabIdSettled
            .sink { [weak self] tabId in
                self?.activeTabIdChanged(tabId)
            }
            .store(in: &cancellables)

        // Observe tab content changes (isDirty, isExecuting, name) + rebuild menus.
        // Dedup on the fields this sink actually reads. Without this, every
        // keystroke (which updates the tab's document via updateTab)
        // republishes the tabs and rebuilt every surface. Card state is not
        // here: the card stack is driven directly.
        session.tabsSettled
            .removeDuplicates { lhs, rhs in
                guard lhs.count == rhs.count else { return false }
                for i in 0..<lhs.count {
                    let a = lhs[i], b = rhs[i]
                    if a.id != b.id
                        || a.name != b.name
                        || a.isDirty != b.isDirty
                        || a.isExecuting != b.isExecuting
                        || a.connectionId != b.connectionId
                        || a.schemaName != b.schemaName
                        || a.mcpAllowedAppIds != b.mcpAllowedAppIds
                        || a.mcpRestrictToSchema != b.mcpRestrictToSchema
                        || a.runningQueries.map(\.cardId) != b.runningQueries.map(\.cardId)
                    {
                        return false
                    }
                }
                return true
            }
            .sink { [weak self] _ in
                guard let self else { return }
                self.updateEditorToolbarState()
                self.cardStack.refreshStatus()
                self.refreshTabContext()
            }
            .store(in: &cancellables)
        // A card added, deleted or edited while a filter is typed changes the
        // count. Every keystroke republishes the tabs; the update is a no-op
        // when the text is unchanged.
        session.tabsSettled
            .sink { [weak self] _ in self?.updateCardFilterCount() }
            .store(in: &cancellables)

        // Push THIS window's connection's metadata to the completion list, once
        // per change to it. Another window's connection never reaches it.
        session.$activeConnectionId
            .removeDuplicates()
            .map { [metadataCache] id in metadataCache.publisher(for: id).map { (id, $0) } }
            .switchToLatest()
            .receive(on: RunLoop.main)
            .sink { [weak self] id, metadata in
                // One catalog per connection and revision, for every window.
                self?.completionProvider.updateMetadata(
                    schemas: metadata.schemas, tables: metadata.tables, columnsByTable: metadata.columnsByTable,
                    shared: id.map { ($0, metadata.revision) })
            }
            .store(in: &cancellables)

        // The schema completion looks in first: the toolbar's pick for this
        // connection, else the connection's default.
        Publishers.CombineLatest(session.$activeSchema, session.$activeConnectionId)
            .receive(on: RunLoop.main)
            .sink { [weak self] schema, connectionId in
                guard let self else { return }
                let fallback = connectionId.flatMap { self.session.hooks.defaultSchema($0) }
                self.completionProvider.currentSchema = schema ?? fallback
            }
            .store(in: &cancellables)

        // Columns load per schema, lazily: the list asks for the schemas the
        // statement names so they are there by the next keystroke.
        completionProvider.onSchemaNeeded = { [weak self] schema in
            guard let self, let connectionId = self.session.activeConnectionId else { return }
            self.metadataCache.prioritize(schema: schema, connectionId: connectionId)
        }

        // The cards' Describe buttons appear and disappear with the
        // feature. Switched off, every description closes and every draft
        // stops: a strip must not outlive the feature it belongs to.
        ModelAvailability.shared.publisher(for: .describeQuery)
            .receive(on: RunLoop.main)
            .sink { [weak self] available in
                guard let self else { return }
                self.describeQueryAvailable = available
                if available { self.cardStack.refreshStatus() } else { self.cardStack.closeAllDescriptions() }
            }
            .store(in: &cancellables)
        // The buttons' badge follows the model that would write the draft.
        // Switching between two usable models changes no availability, so
        // the choice is followed in its own right.
        AppStateManager.shared.$settings
            .map(\.intelligence.provider)
            .removeDuplicates()
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.cardStack.refreshStatus() }
            .store(in: &cancellables)
        AppStateManager.shared.$settings
            .map { $0.security.mcpServerEnabled }
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.updateMCPAccessButton() }
            .store(in: &cancellables)
        AppStateManager.shared.$settings
            .map { $0.security.mcpApps }
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.updateMCPAccessButton() }
            .store(in: &cancellables)
        NotificationCenter.default.addObserver(
            self, selector: #selector(mcpServerDidChange(_:)),
            name: MCPServerController.didChange, object: nil)
        // A closed tab takes its cards' drafts with it.
        session.$tabs
            .map { Set($0.map(\.id)) }
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] ids in self?.cardStack.drafts.closeAll(exceptTabs: ids) }
            .store(in: &cancellables)

        // The status, not the tab's `connectionId`: a tab can name a
        // connection long before it is connected, and the schema cache is
        // empty until it is. The `tabsSettled` sink cannot see this — its
        // dedup whitelist reads the tab, not the connection. The cards' Run
        // buttons grey out and ungrey on the same change (and on a rename,
        // which their reason quotes).
        stateManager.$connectionStatuses
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.cardStack.refreshStatus()
                self?.refreshTabContext()
                self?.refreshEngineVocabulary()
            }
            .store(in: &cancellables)
        session.$activeConnectionId
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.refreshEngineVocabulary() }
            .store(in: &cancellables)
        stateManager.$connections
            .map { $0.map(\.name) }
            .removeDuplicates()
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.cardStack.refreshStatus() }
            .store(in: &cancellables)
        // The context row lists every connection (and its default schema), and
        // shows a failed connect's reason.
        Publishers.CombineLatest(stateManager.$connections, stateManager.$connectionErrors)
            .receive(on: RunLoop.main)
            .sink { [weak self] _, _ in self?.refreshTabContext() }
            .store(in: &cancellables)
        // The schema pop-up's title follows this tab's connection's metadata.
        session.$activeConnectionId
            .removeDuplicates()
            .map { [metadataCache] id in metadataCache.publisher(for: id) }
            .switchToLatest()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.refreshTabContext() }
            .store(in: &cancellables)
    }

    /// Connect the card stack to the active tab's document and to the
    /// delegate.
    private func wireCardStack() {
        cardStack.document = { [weak self] in
            guard let self, let id = self.cardStack.tabId else { return nil }
            return self.session.tabs.first(where: { $0.id == id })?.document
        }
        cardStack.mutate = { [weak self] change in
            guard let self, let id = self.cardStack.tabId else { return }
            self.session.updateTab(id: id) { change(&$0.document) }
        }
        cardStack.status = { [weak self] card in
            guard let self, let tabId = self.cardStack.tabId,
                  let delegate = self.delegate else { return CardStackVC.CardStatus() }
            return delegate.editorPane(self, statusOf: card, inTab: tabId)
        }
        cardStack.onRun = { [weak self] id, mode in
            guard let self else { return }
            self.delegate?.editorPane(self, didRequestRunCard: id, mode: mode)
        }
        cardStack.onViewResults = { [weak self] id in
            guard let self else { return }
            self.delegate?.editorPane(self, didRequestViewResultsOfCard: id)
        }
        cardStack.onCancel = { [weak self] id in
            guard let self else { return }
            self.delegate?.editorPane(self, didRequestCancelCard: id)
        }
        cardStack.onRenameRequest = { [weak self] id in
            guard let self else { return }
            self.delegate?.editorPane(self, didRequestRenameCard: id)
        }
        cardStack.onClearResults = { [weak self] id in
            guard let self else { return }
            self.delegate?.editorPane(self, didRequestClearResultsOfCard: id)
        }
        cardStack.onCardDeleted = { [weak self] id in
            guard let self, let tabId = self.cardStack.tabId else { return }
            self.delegate?.editorPane(self, didDeleteCard: id, inTab: tabId)
        }
        cardStack.onTextEdited = { [weak self] id, _ in
            guard let self, let tabId = self.cardStack.tabId else { return }
            self.session.updateTab(id: tabId) { $0.isDirty = true }
            self.delegate?.editorPane(self, didEditCard: id)
            self.updateVariablesDropdown()
        }
        cardStack.onNotesEdited = { [weak self] id in
            guard let self, let tabId = self.cardStack.tabId else { return }
            self.session.updateTab(id: tabId) { $0.isDirty = true }
            self.delegate?.editorPane(self, didEditNotesOfCard: id, final: false)
        }
        cardStack.onStructureEdited = { [weak self] in
            guard let self, let tabId = self.cardStack.tabId else { return }
            self.session.updateTab(id: tabId) { $0.isDirty = true }
        }
        cardStack.onNotesEndEditing = { [weak self] id in
            guard let self else { return }
            self.delegate?.editorPane(self, didEditNotesOfCard: id, final: true)
        }
        cardStack.onVariableChosen = { [weak self] name in
            guard let self else { return }
            self.delegate?.editorPane(self, didChooseVariable: name)
        }
        cardStack.onListPasteOffer = { [weak self] offered in
            self?.formatListButton.isHidden = !offered
        }
        cardStack.validationConnectionId = { [weak self] in self?.session.activeConnectionId }
        cardStack.acceptsDataFileDrops = { [weak self] in
            guard let self, let id = self.session.tab?.connectionId else { return false }
            return self.stateManager.connections.first { $0.id == id }?.isDuckDB ?? false
        }
        // The same test `ContentViewController.runCard` applies, on the tab
        // the stack shows.
        cardStack.runUnavailableReason = { [weak self] in
            guard let self, let tabId = self.cardStack.tabId else { return nil }
            let connectionId = self.session.tabs.first(where: { $0.id == tabId })?.connectionId
            return CardRunAvailability.reason(
                connectionId: connectionId,
                connectionName: connectionId.flatMap { id in self.stateManager.connections.first(where: { $0.id == id })?.name },
                status: connectionId.map { self.stateManager.status(for: $0) },
                error: connectionId.flatMap { self.stateManager.connectionError(for: $0) })
        }
        cardStack.validationSchema = { [weak self] in self?.session.activeTab?.schemaName }
        wireCardDrafts()
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        // Non-flipped: y=0 is bottom. The header row is at the top via Auto
        // Layout; the cards fill the rest.
        let below = max(0, view.bounds.height - totalHeaderHeight)
        cardStack.view.frame = NSRect(x: 0, y: 0, width: view.bounds.width, height: below)
    }

    // MARK: - Tab session (the transaction chip)

    @objc private func tabSessionDidChange(_ note: Notification) {
        guard let tabId = note.userInfo?["tabId"] as? String, tabId == session.activeTabId else { return }
        refreshTransactionChip()
        refreshReadOnlyBadge()
    }

    /// The chip's menu, and Query ▸ Commit / Roll Back Transaction.
    func sessionBannerAction(_ action: TabSessionBannerAction) {
        guard let tabId = session.activeTabId else { return }
        switch action {
        case .dismiss:
            TabSessionMonitor.shared.dismissReset(tabId)
        case .commit, .rollBack:
            let commit = action == .commit
            Task { @MainActor [weak self] in
                do {
                    let result = try await PharosCore.sessionEndTransaction(tabId: tabId, commit: commit)
                    TabSessionMonitor.shared.record(result.session)
                    if commit && !result.committed, let view = self?.view {
                        Toast.show(in: view, message: String(localized: "The transaction had failed, so it was rolled back."),
                                   style: .warning, duration: 4.0)
                    }
                } catch {
                    TabSessionMonitor.shared.refresh(tabId)
                    if let view = self?.view {
                        Toast.show(in: view, message: error.localizedDescription, style: .error, duration: 5.0)
                    }
                }
            }
        }
    }

    // MARK: - State Observation

    private var lastActiveTabId: String?

    private func activeTabIdChanged(_ tabId: String?) {
        refreshTabContext()

        // Detect active tab change (the publisher also fires on a re-select).
        if tabId != lastActiveTabId {
            let oldTabId = lastActiveTabId
            lastActiveTabId = tabId
            tabChanged(from: oldTabId, to: tabId)
            delegate?.editorPane(self, didChangeActiveTab: tabId)
        }
    }

    // MARK: - Tab Switching

    private func tabChanged(from oldTabId: String?, to newTabId: String?) {
        // A filter belongs to the tab it was typed for.
        if !cardFilterField.stringValue.isEmpty {
            cardFilterField.stringValue = ""
            cardStack.filter = ""
            updateCardFilterCount()
        }
        guard let newTabId,
              let tab = session.tabs.first(where: { $0.id == newTabId }) else {
            cardStack.show(tabId: nil)
            updateVariablesDropdown()
            updateMCPAccessButton()
            return
        }

        cardStack.show(tabId: newTabId)
        updateVariablesDropdown()
        updateMCPAccessButton()

        // Sync global state to this tab's connection/schema so sidebar updates.
        // Only set when the value actually changes to avoid redundant reloads.
        if let connId = tab.connectionId, connId != session.activeConnectionId {
            session.activeConnectionId = connId
        } else if tab.connectionId == nil && session.activeConnectionId != nil {
            session.activeConnectionId = nil
        }
        if tab.schemaName != session.activeSchema {
            session.activeSchema = tab.schemaName
        }

        updateCollapseAllButton()
    }

    // MARK: - Public API

    /// Put the keyboard in the focused card.
    func focus() {
        guard let id = cardStack.document()?.focusedCardId else { return }
        cardStack.focusCard(id)
    }

    /// Format the focused card. A locked card keeps its text.
    func formatSQL() {
        guard let editor = cardStack.focusedEditor, editor.textView.isEditable else { return }
        editor.formatSQL()
    }

    /// The editor font size (9...24) — for the View menu's Increase/Decrease
    /// Editor Font items to validate against the clamp.
    var editorFontSize: Int {
        cardStack.focusedEditor?.currentFontSize ?? Int(stateManager.settings.editor.fontSize)
    }

    /// Steps the editor font size by one, same clamp and save path as a
    /// trackpad pinch. Used by the View menu's ⌘+ / ⌘− commands.
    func stepEditorFontSize(by delta: Int) {
        if let editor = cardStack.focusedEditor {
            editor.stepFontSize(by: delta)
            return
        }
        let size = FontSizeStepper.stepped(editorFontSize, by: delta)
        var updated = stateManager.settings
        guard updated.editor.fontSize != UInt32(size) else { return }
        updated.editor.fontSize = UInt32(size)
        stateManager.saveSettings(updated)
    }

    /// `range` counts into the card's text.
    func markError(cardId: String, range: NSRange, message: String? = nil) {
        cardStack.editor(for: cardId)?.markError(range: range, message: message)
    }

    func revealError(cardId: String, range: NSRange) {
        cardStack.focusCard(cardId)
        cardStack.editor(for: cardId)?.revealError(range: range)
    }

    func clearErrorMarkers(cardId: String) {
        cardStack.focusedEditor.flatMap { $0.documentId == cardId ? $0 : nil }?.clearErrorMarkers()
    }

    /// Put `text` in at the caret of the focused card, or in a new card when
    /// the focused card is locked.
    func insertText(_ text: String) {
        guard let doc = cardStack.document() else { return }
        if let id = doc.focusedCardId, doc.card(id)?.isLocked == false, let editor = cardStack.editor(for: id) {
            cardStack.focusCard(id)
            let range = editor.textView.selectedRange()
            editor.textView.insertText(text, replacementRange: range)
        } else {
            cardStack.addCard(after: doc.focusedCardId, sql: text)
        }
    }

    /// Push the failure-log state of this pane's active tab onto the badge.
    /// Called by ContentViewController; the `$tabs` sink cannot do this, because
    /// its `removeDuplicates` whitelist does not watch the failure log.
    func setErrorState(total: Int, unread: Int) {
        errorButton.setState(total: total, unread: unread)
    }

    /// Whether this pane is showing `tabId` right now.
    func showsTab(_ tabId: String) -> Bool {
        lastActiveTabId == tabId
    }

    /// The cards' run state or results changed: refresh the name rows.
    func refreshCards() {
        cardStack.refreshStatus()
    }

    /// The active tab's cards changed shape (a split, a new card): rebuild,
    /// keeping `anchor` in place on screen.
    func reloadCards(anchor: String? = nil, splitFrom locked: String? = nil) {
        if let locked, let anchor { cardStack.cardDidSplit(locked: locked, new: anchor) }
        cardStack.reload(anchor: anchor.map { .card($0) })
        updateVariablesDropdown()
        updateCollapseAllButton()
    }

    // MARK: - Editor Toolbar

    private func setupEditorToolbar() {
        editorToolbar.wantsLayer = true
        editorToolbar.translatesAutoresizingMaskIntoConstraints = false

        // Format button (left side)
        let fmtConfig = NSImage.SymbolConfiguration(pointSize: 13, weight: .medium)
        formatButton.image = NSImage(systemSymbolName: "text.alignleft", accessibilityDescription: "Format SQL")?.withSymbolConfiguration(fmtConfig)
        formatButton.bezelStyle = .recessed
        formatButton.isBordered = false
        formatButton.toolTip = "Format SQL (Ctrl+I)"
        formatButton.contentTintColor = .secondaryLabelColor
        formatButton.target = self
        formatButton.action = #selector(formatSQLTapped)
        formatButton.translatesAutoresizingMaskIntoConstraints = false

        // Save dropdown (pull-down button)
        saveDropdown.bezelStyle = .recessed
        saveDropdown.isBordered = false
        saveDropdown.controlSize = .regular
        saveDropdown.translatesAutoresizingMaskIntoConstraints = false
        (saveDropdown.cell as? NSPopUpButtonCell)?.arrowPosition = .noArrow

        let saveConfig = NSImage.SymbolConfiguration(pointSize: 13, weight: .medium)
        let saveImage = NSImage(systemSymbolName: "square.and.arrow.down", accessibilityDescription: "Save")?.withSymbolConfiguration(saveConfig)

        // Pull-down: first item is the displayed button title/image
        saveDropdown.addItem(withTitle: "")
        saveDropdown.item(at: 0)?.image = saveImage

        let saveItem = NSMenuItem(title: "Save", action: #selector(saveTapped), keyEquivalent: "")
        saveItem.target = self
        saveItem.image = NSImage(systemSymbolName: "square.and.arrow.down", accessibilityDescription: "Save")
        saveDropdown.menu?.addItem(saveItem)

        let saveAsItem = NSMenuItem(title: "Save As\u{2026}", action: #selector(saveAsTapped), keyEquivalent: "")
        saveAsItem.target = self
        saveAsItem.image = NSImage(systemSymbolName: "square.and.arrow.down.on.square", accessibilityDescription: "Save As")
        saveDropdown.menu?.addItem(saveAsItem)

        saveDropdown.menu?.addItem(.separator())

        let exportSQLItem = NSMenuItem(title: "Export as SQL File\u{2026}", action: #selector(exportAsSQLTapped), keyEquivalent: "")
        exportSQLItem.target = self
        exportSQLItem.image = NSImage(systemSymbolName: "doc.badge.arrow.up", accessibilityDescription: "Export as SQL File")
        saveDropdown.menu?.addItem(exportSQLItem)

        // "Format as SQL list" button — appears only while a list-paste
        // offer is pending; accent-colored so it stands out.
        formatListButton.bezelStyle = .rounded
        formatListButton.bezelColor = .controlAccentColor
        formatListButton.controlSize = .small
        formatListButton.attributedTitle = NSAttributedString(
            string: "Format as SQL list",
            attributes: [
                .foregroundColor: NSColor.alternateSelectedControlTextColor,
                .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize, weight: .medium),
            ]
        )
        formatListButton.toolTip = "Format pasted values as a quoted, comma-separated SQL list (Tab)"
        formatListButton.isHidden = true
        formatListButton.target = self
        formatListButton.action = #selector(formatListTapped)
        formatListButton.translatesAutoresizingMaskIntoConstraints = false

        // Bottom separator line
        let separator = NSBox()
        separator.boxType = .separator
        separator.translatesAutoresizingMaskIntoConstraints = false
        editorToolbar.addSubview(separator)

        // New query card below the focused one (⌃⌘N).
        newCardButton.image = NSImage(systemSymbolName: "plus.rectangle", accessibilityDescription: String(localized: "New Query Card"))?.withSymbolConfiguration(fmtConfig)
        newCardButton.bezelStyle = .recessed
        newCardButton.isBordered = false
        newCardButton.toolTip = String(localized: "New Query Card (⌃⌘N)")
        newCardButton.contentTintColor = .secondaryLabelColor
        newCardButton.target = self
        newCardButton.action = #selector(newCardTapped)
        newCardButton.translatesAutoresizingMaskIntoConstraints = false
        newCardButton.setAccessibilityIdentifier("editor.newCard")

        setUpVariablesDropdown()

        // AI Apps (MCP): per-tab, per-client, schema-scoped access popover.
        mcpAccessButton.image = NSImage(systemSymbolName: "sparkles", accessibilityDescription: String(localized: "AI Apps (MCP)"))?.withSymbolConfiguration(fmtConfig)
        mcpAccessButton.imagePosition = .imageLeading
        mcpAccessButton.bezelStyle = .recessed
        mcpAccessButton.isBordered = false
        mcpAccessButton.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .semibold)
        mcpAccessButton.target = self
        mcpAccessButton.action = #selector(mcpAccessTapped(_:))
        mcpAccessButton.translatesAutoresizingMaskIntoConstraints = false
        mcpAccessButton.setAccessibilityIdentifier("editor.mcpAccess")
        updateMCPAccessButton()

        // After the tab's context: Format, Save, Variables, New Card,
        // AI Apps (MCP), Format-as-SQL-list.
        let toolbarStack = NSStackView(
            views: [formatButton, saveDropdown, variablesDropdown, newCardButton, mcpAccessButton, formatListButton])
        toolbarStack.orientation = .horizontal
        toolbarStack.spacing = 4
        toolbarStack.translatesAutoresizingMaskIntoConstraints = false

        editorToolbar.addSubview(toolbarStack)
        tabContextBar.translatesAutoresizingMaskIntoConstraints = false
        editorToolbar.addSubview(tabContextBar)

        // The error badge and Collapse All, right-aligned as one group and
        // not part of the leading stack.
        collapseAllButton.bezelStyle = .recessed
        collapseAllButton.isBordered = false
        collapseAllButton.contentTintColor = .secondaryLabelColor
        collapseAllButton.target = self
        collapseAllButton.action = #selector(toggleCollapseAll)
        collapseAllButton.setAccessibilityIdentifier("editor.collapseAll")
        updateCollapseAllButton()

        errorButton.target = self
        errorButton.action = #selector(showErrors)

        let trailingGroup = ErrorBadgeButton.makeToolbarTrailingGroup(
            errorButton: errorButton, trailingButton: collapseAllButton
        )
        editorToolbar.addSubview(trailingGroup)

        // Filter cards: shows the cards whose name or SQL holds the text
        // (Apple HIG, Search fields: filter in place, as you type).
        cardFilterField.placeholderString = String(localized: "Filter Cards")
        cardFilterField.controlSize = .small
        cardFilterField.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        cardFilterField.sendsSearchStringImmediately = true
        cardFilterField.target = self
        cardFilterField.action = #selector(cardFilterChanged(_:))
        cardFilterField.translatesAutoresizingMaskIntoConstraints = false
        cardFilterField.setAccessibilityIdentifier("editor.filterCards")
        editorToolbar.addSubview(cardFilterField)

        cardFilterCountLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        cardFilterCountLabel.textColor = .secondaryLabelColor
        cardFilterCountLabel.alignment = .right
        cardFilterCountLabel.lineBreakMode = .byTruncatingHead
        cardFilterCountLabel.isHidden = true
        cardFilterCountLabel.translatesAutoresizingMaskIntoConstraints = false
        // It gives way before the field and the buttons in a narrow pane.
        cardFilterCountLabel.setContentCompressionResistancePriority(.init(200), for: .horizontal)
        cardFilterCountLabel.setAccessibilityIdentifier("editor.filterCount")
        editorToolbar.addSubview(cardFilterCountLabel)

        NSLayoutConstraint.activate([
            formatButton.widthAnchor.constraint(equalToConstant: 24),
            formatButton.heightAnchor.constraint(equalToConstant: 24),
            saveDropdown.widthAnchor.constraint(equalToConstant: 32),
            variablesDropdown.widthAnchor.constraint(equalToConstant: 32),
            newCardButton.widthAnchor.constraint(equalToConstant: 24),
            newCardButton.heightAnchor.constraint(equalToConstant: 24),
            mcpAccessButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 24),
            mcpAccessButton.heightAnchor.constraint(equalToConstant: 24),

            tabContextBar.leadingAnchor.constraint(equalTo: editorToolbar.leadingAnchor, constant: 10),
            tabContextBar.centerYAnchor.constraint(equalTo: editorToolbar.centerYAnchor),
            // 999: holds whenever the row has a width; gives way quietly in
            // the first layout at width 0 instead of breaking a required one.
            { let gap = toolbarStack.leadingAnchor.constraint(equalTo: tabContextBar.trailingAnchor, constant: 14)
              gap.priority = NSLayoutConstraint.Priority(999)
              return gap }(),
            toolbarStack.centerYAnchor.constraint(equalTo: editorToolbar.centerYAnchor),

            separator.leadingAnchor.constraint(equalTo: editorToolbar.leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: editorToolbar.trailingAnchor),
            separator.bottomAnchor.constraint(equalTo: editorToolbar.bottomAnchor),

            trailingGroup.trailingAnchor.constraint(equalTo: editorToolbar.trailingAnchor, constant: -8),
            trailingGroup.centerYAnchor.constraint(equalTo: editorToolbar.centerYAnchor),

            cardFilterField.trailingAnchor.constraint(equalTo: trailingGroup.leadingAnchor, constant: -8),
            cardFilterField.centerYAnchor.constraint(equalTo: editorToolbar.centerYAnchor),
            // The field is 160 pt when there is room and gives way first in a
            // narrow pane, down to 80 pt. The gap to the leading buttons is
            // 999, not required, so the toolbar's first layout at width 0 does
            // not break (and log) a constraint.
            { let width = cardFilterField.widthAnchor.constraint(equalToConstant: 160)
              width.priority = .defaultHigh
              return width }(),
            cardFilterField.widthAnchor.constraint(greaterThanOrEqualToConstant: 80),
            cardFilterCountLabel.trailingAnchor.constraint(equalTo: cardFilterField.leadingAnchor, constant: -8),
            cardFilterCountLabel.firstBaselineAnchor.constraint(equalTo: cardFilterField.firstBaselineAnchor),
            { let gap = cardFilterField.leadingAnchor.constraint(greaterThanOrEqualTo: toolbarStack.trailingAnchor, constant: 8)
              gap.priority = NSLayoutConstraint.Priority(999)
              return gap }(),
            { let gap = cardFilterCountLabel.leadingAnchor.constraint(greaterThanOrEqualTo: toolbarStack.trailingAnchor, constant: 8)
              gap.priority = NSLayoutConstraint.Priority(999)
              return gap }(),
        ])
    }

    /// The Filter Cards field.
    let cardFilterField = NSSearchField()

    @objc private func cardFilterChanged(_ sender: NSSearchField) {
        cardStack.filter = sender.stringValue
        updateCardFilterCount()
    }

    /// "3 of 12 cards" left of the Filter Cards field while a filter is
    /// typed, so the user sees how much of the tab the filter hides.
    let cardFilterCountLabel = NSTextField(labelWithString: "")

    private func updateCardFilterCount() {
        guard let document = session.tab?.document,
              let count = CardStackLayout.filterCount(document, filter: cardFilterField.stringValue) else {
            cardFilterCountLabel.isHidden = true
            cardFilterCountLabel.stringValue = ""
            return
        }
        let text = CardStackLayout.filterCountText(shown: count.shown, total: count.total)
        guard cardFilterCountLabel.stringValue != text || cardFilterCountLabel.isHidden else { return }
        cardFilterCountLabel.stringValue = text
        cardFilterCountLabel.isHidden = false
    }

    @objc private func showErrors() {
        delegate?.editorPaneDidRequestShowErrors(self)
    }

    /// The app-wide variable list changed (this window's sidebar or another's):
    /// recolour the `{{name}}` tokens the editor highlights.
    @objc private func queryVariablesDidChange(_ note: Notification) {
        applyQueryVariables()
    }

    /// The variables this tab's connection can use (`VariableScope`): a
    /// variable linked to another connection is red here, as an undefined one.
    func applyQueryVariables() {
        let store = QueryVariableStore.shared
        let connectionId = session.tab?.connectionId
        appliedVariableConnectionId = connectionId
        cardStack.setVariables(names: store.definedNames(for: connectionId),
                               completion: store.available(for: connectionId))
    }

    /// Re-apply when the tab moved to another connection: called from
    /// `refreshTabContext`, which runs on every tab change, so only a real
    /// connection change re-colours the cards.
    func applyQueryVariablesIfConnectionChanged() {
        guard session.tab?.connectionId != appliedVariableConnectionId else { return }
        applyQueryVariables()
    }

    @objc private func formatSQLTapped() {
        formatSQL()
    }

    @objc private func formatListTapped() {
        cardStack.focusedEditor?.textView.applyPendingSQLize()
    }

    @objc private func newCardTapped() {
        cardStack.addCardBelowFocused()
    }

    @objc private func mcpServerDidChange(_ note: Notification) {
        updateMCPAccessButton()
    }

    @objc private func mcpAccessTapped(_ sender: NSButton) {
        guard let tab = session.tab else { return }
        let security = stateManager.settings.security
        let approvedApps = security.mcpApps.filter { $0.trust == .local || $0.trust == .cloud }
        let connName = tab.connectionId.flatMap { id in stateManager.connections.first { $0.id == id }?.name }
        let hasMixed = tab.connectionId.map { connId in
            tab.document.cards.contains { card in
                if let runConn = card.lastRun?.connectionId { return runConn != connId }
                return false
            }
        } ?? false
        let connectedIds = Set(MCPServerController.shared.clients.compactMap { $0.app?.id })

        let input = MCPTabAccessPopoverVC.Input(
            connectionName: connName,
            schemaName: tab.schemaName,
            mcpServerEnabled: security.mcpServerEnabled,
            apps: approvedApps,
            connectedAppIds: connectedIds,
            allowedAppIds: tab.mcpAllowedAppIds,
            restrictToSchema: tab.mcpRestrictToSchema,
            hasMixedConnectionRuns: hasMixed
        )
        let vc = MCPTabAccessPopoverVC(input: input)
        let popover = NSPopover()
        let tabId = tab.id
        vc.onChangeAllowedApps = { [weak self] appIds in
            self?.session.updateTab(id: tabId) { $0.mcpAllowedAppIds = appIds }
        }
        vc.onChangeRestrictToSchema = { [weak self] restrict in
            self?.session.updateTab(id: tabId) { $0.mcpRestrictToSchema = restrict }
        }
        vc.onOpenSettings = { [weak popover] in
            popover?.close()
            SettingsWindowController.shared.show(pane: .security)
        }
        popover.contentViewController = vc
        popover.behavior = .transient
        popover.show(relativeTo: sender.bounds, of: sender, preferredEdge: .maxY)
    }

    private func updateMCPAccessButton() {
        let security = stateManager.settings.security
        let approved = security.mcpApps.filter { $0.trust == .local || $0.trust == .cloud }
        let approvedById = Dictionary(uniqueKeysWithValues: approved.map { ($0.id, $0.name) })
        let tab = activeTab
        let activeNames: [String]
        if security.mcpServerEnabled, let tab, tab.connectionId != nil {
            activeNames = tab.mcpAllowedAppIds.compactMap { approvedById[$0] }
        } else {
            activeNames = []
        }

        if !activeNames.isEmpty {
            let connName = tab?.connectionId.flatMap { id in stateManager.connections.first { $0.id == id }?.name } ?? ""
            let schemaDisplay = (tab?.mcpRestrictToSchema == true ? tab?.schemaName : nil) ?? String(localized: "All Schemas")
            mcpAccessButton.title = " \(activeNames.count)"
            mcpAccessButton.contentTintColor = .controlAccentColor
            mcpAccessButton.attributedTitle = NSAttributedString(
                string: " \(activeNames.count)",
                attributes: [
                    .foregroundColor: NSColor.controlAccentColor,
                    .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize, weight: .semibold),
                ]
            )
            let appsList = activeNames.joined(separator: ", ")
            mcpAccessButton.toolTip = String(localized: "AI Apps (MCP): \(appsList) — \(connName) › \(schemaDisplay)")
            mcpAccessButton.setAccessibilityLabel(String(localized: "AI Apps (MCP), \(activeNames.count) allowed"))
        } else {
            mcpAccessButton.title = ""
            mcpAccessButton.attributedTitle = NSAttributedString(string: "")
            mcpAccessButton.contentTintColor = .secondaryLabelColor
            mcpAccessButton.toolTip = String(localized: "AI Apps (MCP): Share this tab with an AI app")
            mcpAccessButton.setAccessibilityLabel(String(localized: "AI Apps (MCP)"))
        }
    }

    /// Collapse every card, or expand them all when every card is collapsed.
    @objc private func toggleCollapseAll() {
        let allCollapsed = cardStack.document()?.cards.allSatisfy(\.isCollapsed) ?? false
        cardStack.setAllCollapsed(!allCollapsed)
        updateCollapseAllButton()
    }

    private func updateCollapseAllButton() {
        let allCollapsed = cardStack.document()?.cards.allSatisfy(\.isCollapsed) ?? false
        let title = allCollapsed ? String(localized: "Expand All Cards") : String(localized: "Collapse All Cards")
        collapseAllButton.image = NSImage(systemSymbolName: allCollapsed ? "rectangle.expand.vertical" : "rectangle.compress.vertical",
                                          accessibilityDescription: title)?
            .withSymbolConfiguration(.init(pointSize: 13, weight: .medium))
        collapseAllButton.toolTip = title
        collapseAllButton.setAccessibilityLabel(title)
    }

    @objc private func saveTapped() {
        delegate?.editorPaneDidRequestSave(self)
    }

    @objc private func saveAsTapped() {
        delegate?.editorPaneDidRequestSaveAs(self)
    }

    @objc private func exportAsSQLTapped() {
        delegate?.editorPaneDidRequestExportAsSQL(self)
    }

    private func updateEditorToolbarState() {
        // "Save" item enabled when the tab has somewhere to save to — either
        // a saved query link or an on-disk source URL.
        let canSaveInPlace = activeTab?.savedQueryId != nil || activeTab?.sourceURL != nil
        if let saveItem = saveDropdown.menu?.item(at: 1) {
            saveItem.isEnabled = canSaveInPlace
        }
        updateMCPAccessButton()
    }

    // MARK: - Describe the Query

    /// Connect the cards' "Describe the query" to this window: whether it is
    /// offered, why a draft cannot start, and what a new draft asks with.
    private func wireCardDrafts() {
        cardStack.describeAvailable = { [weak self] in self?.describeQueryAvailable ?? false }
        cardStack.draftUnavailableReason = { [weak self] in
            guard let self, let tabId = self.cardStack.tabId else { return nil }
            return self.draftDatabase(forTab: tabId) == nil
                ? String(localized: "Connect this tab to a database to draft a query.")
                : nil
        }
        cardStack.makeDraftSession = { [weak self] in
            guard let self, let tabId = self.cardStack.tabId else { return nil }
            // Start the facts query now, while the analyst types.
            _ = self.draftContext(forTab: tabId)
            return CardDraftSession(
                tabId: tabId,
                timeout: {
                    .seconds(Int(max(1, AppStateManager.shared.settings.intelligence.draftTimeoutSeconds)))
                },
                timeoutMessage: CardDraftWorker.timeoutMessage,
                describe: CardDraftWorker.message(for:),
                worker: CardDraftWorker.make { [weak self] in self?.draftContext(forTab: tabId) })
        }
    }

    /// The connected database and the schema of `tabId`, or nil while the tab
    /// has none. Asks the database nothing.
    private func draftDatabase(forTab tabId: String) -> (connectionId: String, schema: String?)? {
        guard let tab = session.tabs.first(where: { $0.id == tabId }), let connectionId = tab.connectionId,
              stateManager.status(for: connectionId) == .connected else { return nil }
        return (connectionId, tab.schemaName)
    }

    /// How long fetched draft facts are used again: long enough for the
    /// fetch started when a description opens to serve its draft and a
    /// retry, short enough that a changed schema is read again.
    private static let draftFactsLifetime: TimeInterval = 120

    /// The database a draft in `tabId` is written against, as the tab stands
    /// now; nil while the tab has no connected database. The tab need not be
    /// the one on screen: a draft goes on after a tab switch.
    private func draftContext(forTab tabId: String) -> CardDraftWorker.Context? {
        guard let (connectionId, schema) = draftDatabase(forTab: tabId) else { return nil }
        let key = "\(connectionId)\u{0}\(schema ?? "")"
        let facts: Task<[String: SchemaDraftFacts], Never>
        if let cached = draftFacts, cached.key == key, Date().timeIntervalSince(cached.started) < Self.draftFactsLifetime {
            facts = cached.task
        } else {
            facts = Self.fetchDraftFacts(
                metadataCache.metadata(for: connectionId), connectionId: connectionId, defaultSchema: schema)
            draftFacts = (key, Date(), facts)
        }
        // The catalogue itself is read when the draft starts, so it holds
        // whatever the cache has loaded by then.
        return CardDraftWorker.Context(
            catalog: { [metadataCache] in
                DraftCatalog.from(metadataCache.metadata(for: connectionId), facts: await facts.value)
            },
            defaultSchema: schema,
            dialect: stateManager.dialectName(for: connectionId),
            definitions: { [weak self] keys in await self?.draftDefinitions(of: keys, connectionId: connectionId) ?? [:] })
    }

    /// The most definitions asked of the database at once.
    private static let draftDefinitionConcurrency = 6

    /// The definitions of `keys`, as View Table DDL's "+ Constraints" level
    /// shows them: columns, keys and checks, and a partitioned table's
    /// `PARTITION BY`. No indexes: they say nothing a SELECT needs. A table
    /// whose DDL cannot be read is left out, and the draft falls back to
    /// names, types and keys.
    private func draftDefinitions(
        of keys: [DraftCatalog.TableKey], connectionId: String
    ) async -> [DraftCatalog.TableKey: DraftCatalog.Definition] {
        func cacheKey(_ key: DraftCatalog.TableKey) -> String { "\(connectionId)\u{0}\(key.schema)\u{0}\(key.name)" }
        let now = Date()
        draftDefinitions = draftDefinitions.filter { now.timeIntervalSince($0.value.read) < Self.draftFactsLifetime }
        var out: [DraftCatalog.TableKey: DraftCatalog.Definition] = [:]
        var missing: [DraftCatalog.TableKey] = []
        for key in keys {
            if let cached = draftDefinitions[cacheKey(key)] { out[key] = cached.definition } else { missing.append(key) }
        }
        guard !missing.isEmpty else { return out }

        let read = await withTaskGroup(of: (DraftCatalog.TableKey, DraftCatalog.Definition?).self) { group in
            var pending = missing.makeIterator()
            var results: [DraftCatalog.TableKey: DraftCatalog.Definition] = [:]
            func addNext() {
                guard !Task.isCancelled, let key = pending.next() else { return }
                group.addTask {
                    do {
                        let ddl = try await PharosCore.generateTableDDL(
                            connectionId: connectionId, schema: key.schema, table: key.name)
                        return (key, DraftCatalog.Definition(
                            ddl: ddl.withConstraints,
                            partitionOf: ddl.shape.partitionOf.map {
                                DraftCatalog.TableKey(schema: $0.schema, name: $0.table)
                            }))
                    } catch {
                        Log.intelligence.error("draft-sql: a table's DDL could not be read")
                        return (key, nil)
                    }
                }
            }
            for _ in 0..<Self.draftDefinitionConcurrency { addNext() }
            for await (key, definition) in group {
                if let definition { results[key] = definition }
                addNext()
            }
            return results
        }
        for (key, definition) in read {
            draftDefinitions[cacheKey(key)] = (now, definition)
            out[key] = definition
        }
        return out
    }

    /// The completion list's engine half: the schema the engine searches
    /// after the current one, and DuckDB's own function names once the
    /// database is open (`DuckDBVocabularyCache`).
    private func refreshEngineVocabulary() {
        let id = session.activeConnectionId
        let engine = id.flatMap { id in stateManager.connections.first { $0.id == id }?.engine } ?? .postgres
        completionProvider.homeSchema = engine.defaultSchema
        guard engine == .duckdb, let id, stateManager.status(for: id) == .connected else {
            completionProvider.engineFunctionNames = []
            if let id, stateManager.status(for: id) == .disconnected { DuckDBVocabularyCache.shared.forget(id) }
            return
        }
        DuckDBVocabularyCache.shared.functionNames(for: id) { [weak self] names in
            guard let self, self.session.activeConnectionId == id else { return }
            self.completionProvider.engineFunctionNames = names
        }
    }

    // MARK: - Per-Tab Connection / Schema Helpers

    /// The active tab.
    private var activeTab: QueryTab? {
        session.activeTab
    }

    /// The most schemas whose draft facts are fetched for one draft. Keys
    /// are stored on the referencing side, so a schema left out still shows
    /// the keys that point INTO it from the schemas fetched.
    private static let draftFactsSchemaLimit = 12

    /// Starts one facts query per schema, in parallel: the tab's schema
    /// first, then `public`, then the rest in catalogue order. A schema that
    /// fails is left out, and its tables keep the cache's types and no keys.
    private static func fetchDraftFacts(
        _ metadata: MetadataCache.ConnectionMetadata, connectionId: String?, defaultSchema: String?
    ) -> Task<[String: SchemaDraftFacts], Never> {
        var names = metadata.schemas.map(\.name)
        for first in [defaultSchema, "public"].compactMap({ $0 }).reversed() {
            if let at = names.firstIndex(of: first) { names.insert(names.remove(at: at), at: 0) }
        }
        let schemas = Array(names.prefix(draftFactsSchemaLimit))
        return Task {
            guard let connectionId else { return [:] }
            return await withTaskGroup(of: (String, SchemaDraftFacts?).self) { group in
                for schema in schemas {
                    group.addTask {
                        do {
                            return (schema, try await PharosCore.getSchemaDraftFacts(connectionId: connectionId, schema: schema))
                        } catch {
                            Log.intelligence.error("draft-sql: facts for a schema failed")
                            return (schema, nil)
                        }
                    }
                }
                var out: [String: SchemaDraftFacts] = [:]
                for await (schema, facts) in group { out[schema] = facts }
                return out
            }
        }
    }

    /// The connection ID for the active tab.
    private var tabConnectionId: String? {
        activeTab?.connectionId
    }

    /// The schema name for the active tab.
    private var tabSchemaName: String? {
        activeTab?.schemaName
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }
}

// MARK: - NSPopoverDelegate

extension EditorPaneVC: NSPopoverDelegate {

    /// The schema popover's close releases the schema pop-up's pressed look.
    func popoverDidClose(_ notification: Notification) {
        tabContextBar.schemaButton.isPresenting = false
    }
}

// MARK: - Header row surface

/// The editor header row's ground: `ContrastInk.chromeGround`, the colour the
/// tab bar above it paints. Drawn, not set on a layer — a layer colour
/// resolved in `loadView` freezes at the launch appearance (tasks/lessons.md,
/// 2026-09-16); `draw(_:)` resolves against the live one every time.
private final class EditorHeaderRowView: NSView {
    override func draw(_ dirtyRect: NSRect) {
        ContrastInk.chromeGround.setFill()
        bounds.fill()
    }
}
