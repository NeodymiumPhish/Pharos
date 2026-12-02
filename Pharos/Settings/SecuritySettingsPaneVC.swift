import AppKit

/// Settings ▸ Security & Privacy. What Pharos does with your data on this Mac.
///
/// Both switches take effect while the window is open: `SettingsEffects`
/// follows the stored values and starts or stops the service behind each one.
/// Neither sends anything anywhere, which is what the section caption says in
/// as few words as it can be said.
final class SecuritySettingsPaneVC: SettingsFormPaneVC {

    init() { super.init(paneId: .security) }

    required init?(coder: NSCoder) { fatalError("init(coder:) not implemented") }

    private var mcpObserver: NSObjectProtocol?
    private lazy var mcpAppsView = MCPAppsListView()

    override func reloadFromSettings() {
        super.reloadFromSettings()
        mcpAppsView.reload()
    }

    override func loadView() {
        super.loadView()
        // Who is connected changes without a settings change.
        mcpObserver = NotificationCenter.default.addObserver(
            forName: MCPServerController.didChange, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.reloadFromSettings() }
        }
    }

    deinit {
        if let mcpObserver { NotificationCenter.default.removeObserver(mcpObserver) }
    }

    /// Put the `mcpServers` entry for Claude desktop and LM Studio on the
    /// pasteboard.
    private func copyMCPConfiguration() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(MCPServerController.clientConfigJSON, forType: .string)
        Toast.show(in: view, message: String(localized: "Configuration copied. Paste it into your AI app's MCP settings."),
                   style: .success)
    }

    /// The privacy note's caption: what never happens, what the user
    /// decides, and where the intelligence features send at this moment.
    private static func privacyCaption() -> String {
        let fixed = String(localized: "No account, no telemetry and no analytics. Your work goes to your databases. What an AI model is sent is decided by what you choose: the model and the features you turn on in Settings ▸ Intelligence, and the AI apps you allow below.")
        let now: String
        if !ModelAvailability.shared.isAvailable {
            now = String(localized: "Right now the intelligence features are off.")
        } else {
            switch IntelligenceSource.current() {
            case .apple:
                now = String(localized: "Right now the intelligence features use Apple's on-device model, which sends nothing.")
            case .endpoint(_, _, true):
                now = String(localized: "Right now the intelligence features use a model on this Mac, which sends nothing off it.")
            case .endpoint(_, let host, false):
                now = String(localized: "Right now the intelligence features send to \(host).")
            }
        }
        return fixed + " " + now
    }

    override var sections: [SettingsSection] {
        [
            SettingsSection(title: String(localized: "Privacy"), items: [
                SettingsItem(
                    id: "privacyNote",
                    // The headline is a claim about Pharos, and holds
                    // whatever the user sets up. What reaches an AI model is
                    // the user's own doing — the model and features chosen
                    // in Settings ▸ Intelligence, the AI apps allowed below —
                    // so the caption says that, and then what those choices
                    // amount to right now.
                    title: String(localized: "Pharos collects nothing."),
                    dynamicCaption: { Self.privacyCaption() },
                    icon: "lock.shield",
                    help: String(localized: "Everything below is written to your own disk and read by your own Mac."),
                    kind: .display),
            ]),
            SettingsSection(title: String(localized: "AI Apps (MCP)"), items: [
                SettingsItem(
                    id: "mcpServerEnabled",
                    title: String(localized: "Allow AI apps to use Pharos"),
                    dynamicCaption: { MCPServerController.shared.statusText },
                    icon: "sparkles",
                    help: String(localized: "AI apps on this Mac that speak the Model Context Protocol (Claude, LM Studio and others) can work only with open query tabs that you explicitly share with them from the query editor bar. Everything they do appears in the Pharos window. They connect through a file only your user account can open; nothing listens on the network."),
                    kind: .toggle(.settings(\.security.mcpServerEnabled))),
                SettingsItem(
                    id: "mcpApps",
                    title: String(localized: "AI apps"),
                    caption: String(localized: "Each app that has used Pharos, told apart by its code signature. Choose Local for an app whose model runs on this Mac, such as LM Studio, and Cloud for one whose model runs elsewhere, such as Claude. Approved apps still see no tabs until you grant access in a query tab's toolbar."),
                    icon: "app.badge.checkmark",
                    kind: .custom { [unowned self] in self.mcpAppsView },
                    dependsOn: "mcpServerEnabled"),
                SettingsItem(
                    id: "mcpWrites",
                    title: String(localized: "AI apps that can change data"),
                    caption: String(localized: "Anything but a read of the database: a statement that changes data or settings, more than one statement, or one that reads or writes a file or another server. Other apps are refused; these still confirm each run in Pharos."),
                    icon: "exclamationmark.shield",
                    kind: .popup(.cases(\.security.mcpWrites, title: { $0.displayLabel })),
                    dependsOn: "mcpServerEnabled"),
                SettingsItem(
                    id: "mcpUnconfirmedWrites",
                    title: String(localized: "AI apps that can change data without asking"),
                    caption: String(localized: "These apps' changes to the database run without the confirmation sheet. A statement that reaches outside it (a file, another server or database, an extension, a setting) still asks. Only apps that can change data are affected."),
                    icon: "exclamationmark.triangle",
                    kind: .popup(.cases(\.security.mcpUnconfirmedWrites, title: { $0.displayLabel })),
                    dependsOn: "mcpServerEnabled"),
                SettingsItem(
                    id: "mcpVariableValues",
                    title: String(localized: "AI apps that can read variable values"),
                    caption: String(localized: "Of the variables you share with AI apps (Variable Manager ▸ AI apps). Other apps see a shared variable's name and type, not its value. Values are filled in when a card runs either way."),
                    icon: "curlybraces",
                    kind: .popup(.cases(\.security.mcpVariableValues, title: { $0.displayLabel })),
                    dependsOn: "mcpServerEnabled"),
                SettingsItem(
                    id: "mcpUnconfirmedVariableChanges",
                    title: String(localized: "AI apps that can change variables without asking"),
                    caption: String(localized: "These apps create, change and delete query variables without the confirmation sheet. Pharos says in its window what they changed."),
                    icon: "curlybraces.square",
                    kind: .popup(.cases(\.security.mcpUnconfirmedVariableChanges, title: { $0.displayLabel })),
                    dependsOn: "mcpServerEnabled"),
                SettingsItem(
                    id: "mcpConfiguration",
                    title: String(localized: "Configuration for your AI app"),
                    caption: String(localized: "The mcpServers entry that adds Pharos to Claude desktop or LM Studio."),
                    icon: "doc.on.clipboard",
                    kind: .action(title: String(localized: "Copy"), destructive: false) { [weak self] in
                        self?.copyMCPConfiguration()
                    }),
                SettingsItem(
                    id: "mcpClaudeExtension",
                    title: String(localized: "Claude desktop extension"),
                    caption: String(localized: "For an organization whose Claude does not start local MCP servers. An Owner adds this file in Claude: Organization settings ▸ Connectors ▸ Desktop."),
                    icon: "puzzlepiece.extension",
                    help: String(localized: "Downloads Pharos.mcpb from Pharos's latest release on GitHub, in your browser. The extension holds no copy of Pharos: it starts the Pharos installed on each Mac, so everyone who uses it still installs Pharos, turns on Allow AI apps to use Pharos and approves Claude here."),
                    kind: .action(title: String(localized: "Download"), destructive: false) {
                        NSWorkspace.shared.open(AppInfo.claudeExtensionURL)
                    }),
            ]),
            SettingsSection(title: String(localized: "Spotlight"), items: [
                SettingsItem(
                    id: "indexSavedQueriesInSpotlight",
                    title: String(localized: "Find saved queries in Spotlight"),
                    caption: String(localized: "Puts each saved query's name, folder and SQL in the system index, so Spotlight opens it."),
                    icon: "magnifyingglass",
                    help: String(localized: "Turning this off removes them again."),
                    kind: .toggle(.settings(\.security.indexSavedQueriesInSpotlight))),
            ]),
            SettingsSection(title: String(localized: "Passwords"), items: [
                SettingsItem(
                    id: "clearPasswordCacheOnSleep",
                    title: String(localized: "Forget typed passwords when this Mac sleeps"),
                    caption: String(localized: "A password you type into a connection that does not remember it is held until Pharos quits."),
                    icon: "moon.zzz",
                    help: String(localized: "This drops it when the Mac goes to sleep instead, so you are asked again on waking. Passwords kept in your keychain are not affected."),
                    kind: .toggle(.settings(\.security.clearPasswordCacheOnSleep))),
            ]),
            SettingsSection(title: String(localized: "Diagnostics"), items: [
                SettingsItem(
                    id: "collectPerformanceMetrics",
                    title: String(localized: "Collect performance reports"),
                    caption: String(localized: "Writes the system's daily hang and performance payloads to ~/Library/Logs/Pharos, for you to read or attach to a bug report."),
                    icon: "waveform.path.ecg",
                    help: String(localized: "Nothing is uploaded."),
                    kind: .toggle(.settings(\.security.collectPerformanceMetrics))),
            ]),
        ]
    }
}
