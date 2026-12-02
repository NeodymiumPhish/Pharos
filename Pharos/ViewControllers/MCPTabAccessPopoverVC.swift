import AppKit

/// Popover for choosing which approved MCP clients may access a single query
/// tab, and whether that tab's MCP queries are forcibly restricted to its
/// selected schema.
@MainActor
final class MCPTabAccessPopoverVC: NSViewController {

    struct Input {
        let connectionName: String?
        let schemaName: String?
        let mcpServerEnabled: Bool
        let apps: [MCPAppRecord]
        let connectedAppIds: Set<String>
        var allowedAppIds: [String]
        var restrictToSchema: Bool
        let hasMixedConnectionRuns: Bool
    }

    var onChangeAllowedApps: (([String]) -> Void)?
    var onChangeRestrictToSchema: ((Bool) -> Void)?
    var onOpenSettings: (() -> Void)?

    private var input: Input
    private let restrictCheckbox = NSButton(checkboxWithTitle: String(localized: "Limit MCP access to this tab's database & schema"),
                                            target: nil, action: nil)
    private let schemaCaptionLabel = NSTextField(wrappingLabelWithString: "")
    private var appCheckboxes: [(id: String, button: NSButton)] = []

    init(input: Input) {
        self.input = input
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) not used") }

    override func loadView() {
        let container = NSView()
        container.translatesAutoresizingMaskIntoConstraints = false
        self.view = container

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(stack)

        NSLayoutConstraint.activate([
            container.widthAnchor.constraint(equalToConstant: 310),
            stack.topAnchor.constraint(equalTo: container.topAnchor, constant: 12),
            stack.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -12),
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -12),
        ])

        let titleLabel = NSTextField(labelWithString: String(localized: "AI Apps (MCP)"))
        titleLabel.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
        stack.addArrangedSubview(titleLabel)

        let scopeText: String
        if let conn = input.connectionName {
            let escapedConn = DisplayEscape.escaped(conn)
            let schemaDisplay = input.schemaName.map { DisplayEscape.escaped($0) } ?? String(localized: "All Schemas")
            scopeText = String(localized: "Scope: \(escapedConn) › \(schemaDisplay)")
        } else {
            scopeText = String(localized: "Choose a database connection for this tab before sharing it with an AI app.")
        }
        let scopeLabel = captionLabel(scopeText)
        stack.addArrangedSubview(scopeLabel)

        let hasConnection = input.connectionName != nil
        let controlsEnabled = hasConnection && input.mcpServerEnabled

        if !input.mcpServerEnabled {
            let banner = makeSettingsNotice(
                text: String(localized: "AI apps are turned off in Settings ▸ Security & Privacy."),
                buttonTitle: String(localized: "Open Settings…")
            )
            stack.addArrangedSubview(banner)
        }

        stack.addArrangedSubview(fullWidthSeparator())

        // Schema restriction toggle
        restrictCheckbox.state = input.restrictToSchema ? .on : .off
        restrictCheckbox.isEnabled = controlsEnabled
        restrictCheckbox.controlSize = .small
        restrictCheckbox.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .medium)
        restrictCheckbox.target = self
        restrictCheckbox.action = #selector(restrictToggled(_:))
        restrictCheckbox.setAccessibilityIdentifier("editor.mcpPopover.restrictToSchema")
        stack.addArrangedSubview(restrictCheckbox)

        schemaCaptionLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        schemaCaptionLabel.textColor = .secondaryLabelColor
        schemaCaptionLabel.preferredMaxLayoutWidth = 286
        updateSchemaCaption()
        stack.addArrangedSubview(schemaCaptionLabel)

        if input.hasMixedConnectionRuns {
            let warn = captionLabel(String(localized: "Note: this tab holds cards that ran on another database. Granted AI apps can read cards currently in this tab."))
            warn.textColor = .systemOrange
            stack.addArrangedSubview(warn)
        }

        stack.addArrangedSubview(fullWidthSeparator())

        let appsHeader = NSTextField(labelWithString: String(localized: "Allowed AI Apps"))
        appsHeader.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .semibold)
        appsHeader.textColor = .secondaryLabelColor
        stack.addArrangedSubview(appsHeader)

        if input.apps.isEmpty {
            let empty = makeSettingsNotice(
                text: String(localized: "No approved AI apps yet. Use Pharos once from an AI app, then set it to Local or Cloud in Settings ▸ Security & Privacy."),
                buttonTitle: String(localized: "Open Security & Privacy…")
            )
            stack.addArrangedSubview(empty)
        } else {
            for app in input.apps {
                stack.addArrangedSubview(makeAppRow(app, enabled: controlsEnabled))
            }
        }

        let footerButton = NSButton(title: String(localized: "Manage AI Apps…"), target: self, action: #selector(openSettingsClicked))
        footerButton.bezelStyle = .inline
        footerButton.controlSize = .small
        footerButton.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        stack.addArrangedSubview(footerButton)
    }

    private func makeAppRow(_ app: MCPAppRecord, enabled: Bool) -> NSView {
        let checkbox = NSButton(checkboxWithTitle: DisplayEscape.escaped(app.name),
                                target: self, action: #selector(appToggled(_:)))
        checkbox.state = input.allowedAppIds.contains(app.id) ? .on : .off
        checkbox.isEnabled = enabled
        checkbox.controlSize = .regular
        checkbox.identifier = NSUserInterfaceItemIdentifier(app.id)
        checkbox.setAccessibilityIdentifier("editor.mcpPopover.app.\(app.id)")
        appCheckboxes.append((app.id, checkbox))

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let tierText = app.trust.displayLabel
        let badgeText = input.connectedAppIds.contains(app.id)
            ? String(localized: "\(tierText) · Connected")
            : tierText
        let badge = NSTextField(labelWithString: badgeText)
        badge.font = .systemFont(ofSize: 10, weight: .medium)
        badge.textColor = input.connectedAppIds.contains(app.id) ? .controlAccentColor : .secondaryLabelColor
        badge.setContentCompressionResistancePriority(.required, for: .horizontal)

        let row = NSStackView(views: [checkbox, spacer, badge])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 6
        row.translatesAutoresizingMaskIntoConstraints = false
        row.widthAnchor.constraint(equalToConstant: 286).isActive = true
        return row
    }

    private func makeSettingsNotice(text: String, buttonTitle: String) -> NSView {
        let label = captionLabel(text)
        let btn = NSButton(title: buttonTitle, target: self, action: #selector(openSettingsClicked))
        btn.bezelStyle = .rounded
        btn.controlSize = .small
        let box = NSStackView(views: [label, btn])
        box.orientation = .vertical
        box.alignment = .leading
        box.spacing = 6
        return box
    }

    private func captionLabel(_ text: String) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        label.textColor = .secondaryLabelColor
        label.preferredMaxLayoutWidth = 286
        return label
    }

    private func fullWidthSeparator() -> NSView {
        let sep = NSBox()
        sep.boxType = .separator
        sep.translatesAutoresizingMaskIntoConstraints = false
        sep.widthAnchor.constraint(equalToConstant: 286).isActive = true
        return sep
    }

    private func updateSchemaCaption() {
        if let schema = input.schemaName, !schema.isEmpty {
            let escapedSchema = DisplayEscape.escaped(schema)
            if input.restrictToSchema {
                schemaCaptionLabel.stringValue = String(localized: "MCP queries on this tab are restricted to schema “\(escapedSchema)” only.")
                schemaCaptionLabel.textColor = .secondaryLabelColor
            } else {
                let conn = DisplayEscape.escaped(input.connectionName ?? String(localized: "this database"))
                schemaCaptionLabel.stringValue = String(localized: "Unchecked: granted AI apps can query any schema on \(conn).")
                schemaCaptionLabel.textColor = .systemOrange
            }
        } else {
            schemaCaptionLabel.stringValue = String(localized: "All Schemas is currently selected. Choose a specific schema in the toolbar to lock MCP access to one schema.")
            schemaCaptionLabel.textColor = input.restrictToSchema ? .systemOrange : .secondaryLabelColor
        }
    }

    @objc private func restrictToggled(_ sender: NSButton) {
        input.restrictToSchema = (sender.state == .on)
        updateSchemaCaption()
        onChangeRestrictToSchema?(input.restrictToSchema)
    }

    @objc private func appToggled(_ sender: NSButton) {
        guard let id = sender.identifier?.rawValue else { return }
        var next = Set(input.allowedAppIds)
        if sender.state == .on {
            next.insert(id)
        } else {
            next.remove(id)
        }
        input.allowedAppIds = Array(next).sorted()
        onChangeAllowedApps?(input.allowedAppIds)
    }

    @objc private func openSettingsClicked() {
        onOpenSettings?()
    }
}
