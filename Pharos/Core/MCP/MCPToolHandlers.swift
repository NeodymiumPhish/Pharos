import AppKit
import Foundation

/// What each MCP tool does, on the main actor, through the same paths the
/// editor uses: a card a client creates goes into the tab's document and the
/// card stack shows it; a run goes through `ContentViewController.runCard`,
/// so the run queue, the variable substitution, the schema restriction, and
/// the destructive-SQL confirmation apply exactly as for ⌘↩.
/// The schemas are `MCPToolCatalog`.
@MainActor
enum MCPToolHandlers {

    static func call(_ name: String, _ args: MCPArguments, client: MCPClientInfo) async throws -> JSONValue {
        switch name {
        case "list_tabs": return listTabs()
        case "list_tables": return try await listTables(args)
        case "describe_table": return try await describeTable(args)
        case "list_variables": return try listVariables(args)
        case "create_variable": return try await createVariable(args, client: client)
        case "update_variable": return try await updateVariable(args, client: client)
        case "delete_variable": return try await deleteVariable(args, client: client)
        case "list_cards": return try listCards(args)
        case "get_card": return try getCard(args)
        case "create_card": return try createCard(args, client: client)
        case "update_card": return try updateCard(args, client: client)
        case "run_card": return try await runCard(args, client: client)
        case "get_card_result": return try await getCardResult(args)
        case "cancel_card": return try cancelCard(args)
        case "save_session": return try await saveSession(args, client: client)
        default: throw MCPToolError.notFound("Pharos has no tool named \(name).")
        }
    }

    // MARK: - Lookups

    private static var state: AppStateManager { AppStateManager.shared }
    private static var delegate: AppDelegate? { NSApp.delegate as? AppDelegate }

    private struct Located {
        let session: WindowSession
        let tab: QueryTab
        let controller: ContentViewController
    }

    /// Whether this call comes from an app the user marked Local.
    private static var isLocal: Bool { MCPCallContext.isLocal }
    /// The verified code-signature identity of this call's app.
    private static var appId: String { MCPCallContext.appId }

    /// Connections across all open tabs explicitly granted to this app.
    private static var grantedConnections: Set<String> {
        MCPVariableAccess.grantedConnectionIds(
            appId: appId,
            tabs: state.sessions.flatMap(\.tabs).map { ($0.connectionId, $0.mcpAllowedAppIds) }
        )
    }

    /// The variables this call's app may have a card on `connectionId` filled
    /// in with (`MCPVariableAccess`): those the user shares with it, among
    /// the ones a tab on that connection can use.
    private static func usableVariables(for connectionId: String?) -> [QueryVariable] {
        guard let connectionId else { return [] }
        return MCPVariableAccess.usable(
            QueryVariableStore.shared.available(for: connectionId),
            isLocal: isLocal,
            allowed: [connectionId]
        )
    }

    /// The `{{name}}` tokens in `texts` this call's app may not have filled
    /// in, for something that ran on `connectionId` and was filled in at
    /// `filledInAt` (nil when that is not known). A variable that took its
    /// name after that is not the one that filled it in.
    private static func withheldNames(in texts: [String?], connectionId: String?, filledInAt: Date?) -> [String] {
        MCPVariableAccess.withheldNames(in: texts, usable: usableVariables(for: connectionId), filledInAt: .some(filledInAt))
    }

    /// When a finished run was filled in: no later than when it was sent,
    /// which is its end less the time the server took.
    private static func filledInAt(finishedAt: Date, executionTimeMs: UInt64) -> Date {
        finishedAt.addingTimeInterval(-Double(executionTimeMs) / 1000)
    }

    /// The tokens that keep this call's app from the card's result: those of
    /// the run that made it, and of the result itself.
    private static func withheldFromResult(of card: QueryCard, in located: Located) -> [String] {
        let result = located.session.resultStore[located.tab.id].result(forCard: card.id)
        let connectionId = card.lastRun?.connectionId ?? located.tab.connectionId
        // The run's own time where there is one: a result read back from
        // storage is stamped when it was read, not when it ran.
        let time: Date?
        if let run = card.lastRun {
            time = filledInAt(finishedAt: run.finishedAt, executionTimeMs: run.executionTimeMs)
        } else {
            time = result.map { filledInAt(finishedAt: $0.timestamp, executionTimeMs: $0.executionTimeMs) }
        }
        return withheldNames(in: [card.lastRun?.rawSQL, result?.rawSQL], connectionId: connectionId, filledInAt: time)
    }

    private static func withheldMessage(_ names: [String], what: String) -> String {
        "\(what) used \(MCPVariableAccess.tokenList(names)), which the user has not shared with this app, or which was deleted, renamed or defined again since, so Pharos does not show it. The user can share a variable in Pharos's Variable Manager (AI apps); a variable defined after a run does not show that run."
    }

    private static func isShared(_ tab: QueryTab) -> Bool {
        MCPAccessPolicy.allowsTab(connectionId: tab.connectionId, allowedAppIds: tab.mcpAllowedAppIds, appId: appId)
    }

    /// A tab the client may use. A tab that is not shared with this app
    /// reads as one that does not exist, so a client cannot probe other tabs.
    private static func locate(_ tabId: String) throws -> Located {
        guard let session = state.session(owningTabId: tabId),
              let tab = session.tabs.first(where: { $0.id == tabId }),
              isShared(tab),
              let controller = delegate?.contentController(for: session) else {
            throw MCPToolError.notFound("No open tab shared with this app has the id \(tabId). Call list_tabs for the tabs you can use.")
        }
        return Located(session: session, tab: tab, controller: controller)
    }

    private static func card(_ cardId: String, in located: Located) throws -> QueryCard {
        guard let card = located.tab.document.card(cardId) else {
            throw MCPToolError.notFound("Tab “\(located.tab.name)” has no card with the id \(cardId). Call list_cards for its cards.")
        }
        return card
    }

    /// Wait on the main actor, a little at a time, until `condition` holds.
    private static func wait(seconds: Double, until condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() {
            if Date() >= deadline { return false }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return true
    }

    private static func ensureConnected(_ connectionId: String) async throws {
        do {
            try await PharosIntentBridge.ensureConnected(connectionId)
        } catch let error as PharosIntentError {
            throw MCPToolError.failed(String(localized: error.localizedStringResource))
        }
    }

    private static let isoFormatter = ISO8601DateFormatter()

    // MARK: - Tabs & Schema Introspection

    private static func describe(tab: QueryTab) -> JSONValue {
        let config = tab.connectionId.flatMap { id in state.connections.first { $0.id == id } }
        let status = tab.connectionId.map { state.status(for: $0).rawValue }
        let allowedSchema = MCPAccessPolicy.effectiveAllowedSchema(tabSchema: tab.schemaName,
                                                                   restrictToSchema: tab.mcpRestrictToSchema)
        return [
            "id": .string(tab.id),
            "name": .string(tab.name),
            "connection_name": .optional(config?.name),
            "engine": .optional(config?.engine.rawValue),
            "database": .optional(config?.database),
            "connection_status": .optional(status),
            "read_only": .bool(config?.readOnly ?? false),
            "schema": .optional(tab.schemaName),
            "schema_restricted": .bool(allowedSchema != nil),
            "saved_session_id": .optional(tab.savedQueryId),
            "file": .optional(tab.sourceURL?.path),
            "card_count": .int(tab.document.cards.count),
            "has_unsaved_changes": .bool(tab.isDirty),
            "is_running": .bool(tab.isExecuting),
        ]
    }

    private static func listTabs() -> JSONValue {
        let key = state.keySession
        let tabs: [JSONValue] = state.sessions.flatMap { session in
            session.tabs.filter(isShared).map { tab -> JSONValue in
                guard case var .object(o) = describe(tab: tab) else { return .null }
                o["is_front"] = .bool(session === key)
                return .object(o)
            }
        }
        var out: [String: JSONValue] = ["tabs": .array(tabs)]
        if tabs.isEmpty {
            out["message"] = .string("No open tab is shared with this app. Ask the user to open the query tab in Pharos, click the AI Apps (MCP) button in the editor toolbar, and enable this app.")
        }
        return .object(out)
    }

    private static func listTables(_ args: MCPArguments) async throws -> JSONValue {
        let located = try locate(try args.string("tab_id"))
        guard let connectionId = located.tab.connectionId else {
            throw MCPToolError.refused("Tab “\(located.tab.name)” has no database connection.")
        }
        try await ensureConnected(connectionId)
        let allowedSchema = MCPAccessPolicy.effectiveAllowedSchema(
            tabSchema: located.tab.schemaName,
            restrictToSchema: located.tab.mcpRestrictToSchema
        )
        let search = args.optionalString("search")?.trimmingCharacters(in: .whitespaces).lowercased() ?? ""

        let tables: [TableInfo]
        do {
            if let allowedSchema {
                tables = try await PharosCore.getTables(connectionId: connectionId, schema: allowedSchema)
            } else {
                let schemas = try await PharosCore.getSchemas(connectionId: connectionId)
                var all: [TableInfo] = []
                for schema in schemas {
                    let rows = try await PharosCore.getTables(connectionId: connectionId, schema: schema.name)
                    all.append(contentsOf: rows)
                }
                tables = all
            }
        } catch {
            throw MCPToolError.failed("Pharos could not list tables: \(error.localizedDescription)")
        }

        let filtered = tables.filter { search.isEmpty || $0.name.lowercased().contains(search) }
        let rows: [JSONValue] = filtered.map { t in
            var o: [String: JSONValue] = [
                "schema": .string(t.schemaName),
                "name": .string(t.name),
                "type": .string(t.tableType.rawValue),
            ]
            if let est = t.rowCountEstimate { o["row_count_estimate"] = .int(Int(est)) }
            return .object(o)
        }
        return [
            "tab_id": .string(located.tab.id),
            "schema": .optional(allowedSchema),
            "schema_restricted": .bool(allowedSchema != nil),
            "tables": .array(rows),
        ]
    }

    private static func describeTable(_ args: MCPArguments) async throws -> JSONValue {
        let located = try locate(try args.string("tab_id"))
        guard let connectionId = located.tab.connectionId else {
            throw MCPToolError.refused("Tab “\(located.tab.name)” has no database connection.")
        }
        let table = try args.string("table")
        let allowedSchema = MCPAccessPolicy.effectiveAllowedSchema(
            tabSchema: located.tab.schemaName,
            restrictToSchema: located.tab.mcpRestrictToSchema
        )
        let requestedSchema = args.optionalString("schema")?.trimmingCharacters(in: .whitespacesAndNewlines)
        let schema: String
        if let allowedSchema {
            if let requested = requestedSchema, !requested.isEmpty,
               requested.caseInsensitiveCompare(allowedSchema) != .orderedSame {
                throw MCPToolError.refused("This tab is locked to schema “\(allowedSchema)”, so tables in “\(requested)” cannot be inspected.")
            }
            schema = allowedSchema
        } else {
            let fallback = state.connections.first { $0.id == connectionId }?.effectiveDefaultSchema ?? "public"
            schema = (requestedSchema?.isEmpty == false ? requestedSchema : nil) ?? located.tab.schemaName ?? fallback
        }

        try await ensureConnected(connectionId)
        let tables: [TableInfo]
        do {
            tables = try await PharosCore.getTables(connectionId: connectionId, schema: schema)
        } catch {
            throw MCPToolError.failed("Pharos could not check tables in schema “\(schema)”: \(error.localizedDescription)")
        }
        guard let matched = tables.first(where: { $0.name == table })
            ?? tables.first(where: { $0.name.caseInsensitiveCompare(table) == .orderedSame }) else {
            throw MCPToolError.notFound("No table or view named “\(table)” exists in schema “\(schema)”. Call list_tables for available objects.")
        }

        let columns: [ColumnInfo]
        do {
            columns = try await PharosCore.getColumns(connectionId: connectionId, schema: schema, table: matched.name)
        } catch {
            throw MCPToolError.failed("Pharos could not describe “\(matched.name)”: \(error.localizedDescription)")
        }

        let colRows: [JSONValue] = columns.map { col in
            [
                "name": .string(col.name),
                "data_type": .string(col.dataType),
                "is_nullable": .bool(col.isNullable),
                "is_primary_key": .bool(col.isPrimaryKey),
                "ordinal_position": .int(Int(col.ordinalPosition)),
                "default_value": .optional(col.columnDefault),
            ]
        }
        return [
            "tab_id": .string(located.tab.id),
            "schema": .string(schema),
            "table": .string(matched.name),
            "type": .string(matched.tableType.rawValue),
            "columns": .array(colRows),
        ]
    }

    // MARK: - Variables

    private static func listVariables(_ args: MCPArguments) throws -> JSONValue {
        let located = try locate(try args.string("tab_id"))
        guard let connectionId = located.tab.connectionId else {
            throw MCPToolError.refused("Tab “\(located.tab.name)” has no database connection.")
        }
        let store = QueryVariableStore.shared
        try? store.loadIfNeeded()
        let variables = store.available(for: connectionId)
        let shareValues = sharesVariableValues
        let allowed = grantedConnections
        let rows: [JSONValue] = MCPVariableAccess.usable(variables, isLocal: isLocal, allowed: [connectionId]).map { v in
            describe(variable: v, links: MCPAccessPolicy.variableLinks(v.connectionIds, allowed: allowed).links,
                     shareValues: shareValues)
        }
        var out: [String: JSONValue] = [
            "tab_id": .string(located.tab.id),
            "variables": .array(rows),
            "values_shared": .bool(shareValues),
        ]
        var notes = ["Only the variables the user shares with this app are listed: they choose each one's AI apps in Pharos's Variable Manager. A card that uses any other {{name}} does not run for this app."]
        if !shareValues {
            notes.append("Values are not shared with this app: the user can allow it in Pharos, Settings ▸ Security & Privacy ▸ AI apps that can read variable values. run_card fills them in either way.")
        }
        out["message"] = .string(notes.joined(separator: " "))
        return .object(out)
    }

    private static var sharesVariableValues: Bool {
        state.settings.security.mcpVariableValues.allows(isLocal: isLocal)
    }

    private static func describe(variable v: QueryVariable, links: [String], shareValues: Bool) -> JSONValue {
        var o: [String: JSONValue] = [
            "id": .string(v.id.uuidString),
            "name": .string(v.name),
            "type": .string(v.type.rawValue),
            "scope": .string(v.isGlobal ? "global" : "linked"),
            "connection_ids": .array(links.map(JSONValue.string)),
        ]
        if shareValues { o["value"] = .string(v.value) }
        return .object(o)
    }

    /// The loaded store. Unlike a read, a write must not go on after a failed
    /// load: every save writes the whole list, so it would erase the rest.
    private static func loadedVariables() throws -> QueryVariableStore {
        let store = QueryVariableStore.shared
        do { try store.loadIfNeeded() } catch {
            throw MCPToolError.failed("Pharos could not read its variables: \(error.localizedDescription)")
        }
        return store
    }

    /// A variable the client may change or delete on `connectionId`. One it
    /// cannot see reads as one that does not exist.
    private static func changeableVariable(_ id: String, on connectionId: String,
                                           in store: QueryVariableStore,
                                           grantedConnections: Set<String>) throws -> QueryVariable {
        guard let uuid = UUID(uuidString: id),
              let variable = store.variables.first(where: { $0.id == uuid }), !variable.name.isEmpty,
              MCPVariableAccess.allows(variable, isLocal: isLocal, allowed: [connectionId]) else {
            throw MCPToolError.notFound("No variable shared with this app on this tab has the id \(id). Call list_variables for the ones you can use.")
        }
        guard MCPAccessPolicy.allowsVariableChange(variable.connectionIds, allowed: grantedConnections) else {
            throw MCPToolError.refused("{{\(variable.name)}} is also linked to a connection not shared with this app, so only the user can change it, in Pharos's Variable Manager.")
        }
        return variable
    }

    private static func checkVariableName(_ name: String, in variables: [QueryVariable], excluding id: UUID?) throws {
        guard VariableSubstitutor.isValidName(name) else {
            throw MCPToolError.invalidArgument("“\(name)” is not a variable name: use letters, digits and underscores, with at least one letter or underscore, and no {{ }}.")
        }
        if variables.contains(where: { $0.id != id && $0.name.trimmingCharacters(in: .whitespacesAndNewlines) == name }) {
            throw MCPToolError.refused("A variable named {{\(name)}} already exists, though it may be one this app cannot see. Choose another name.")
        }
    }

    private static func checkVariableValue(_ value: String, as type: VariableType) throws {
        if case let .invalid(reason) = VariableValueRules.render(value, as: type) {
            throw MCPToolError.invalidArgument("That value does not fit the type \(type.rawValue): the value is \(reason).")
        }
    }

    private static func variableType(_ args: MCPArguments) throws -> VariableType {
        guard let type = VariableType(rawValue: try args.string("type")) else {
            let names = VariableType.allCases.map(\.rawValue).joined(separator: ", ")
            throw MCPToolError.invalidArgument("“type” must be one of: \(names).")
        }
        return type
    }

    private static func variableValue(_ args: MCPArguments) throws -> String {
        guard let value = args.optionalString("value") else {
            throw MCPToolError.invalidArgument("“value” must be a string, even for a number or a date.")
        }
        return value
    }

    private static func saveVariables(_ variables: [QueryVariable], in store: QueryVariableStore) throws {
        do { try store.save(variables) } catch {
            throw MCPToolError.failed("Pharos could not save its variables: \(error.localizedDescription)")
        }
    }

    // What the user reads in the confirmation.

    private static func sheetText(forValue value: String) -> String {
        guard !value.isEmpty else { return String(localized: "(empty)") }
        return DisplayEscape.escaped(MCPResultShaper.cut(value, to: 200).0)
    }

    private static func sheetText(forLinks links: [String]) -> String {
        guard !links.isEmpty else { return String(localized: "every connection") }
        let names = links.map { id in DisplayEscape.escaped(state.connections.first { $0.id == id }?.name ?? id) }
        return ListFormatter.localizedString(byJoining: names)
    }

    private static func sheetLine(_ label: String, from old: String? = nil, to new: String) -> String {
        guard let old, old != new else { return "\(label): \(new)" }
        return "\(label): \(old) → \(new)"
    }

    /// Ask the user, in Pharos, to allow a variable change.
    private static func confirmVariableChange(_ client: MCPClientInfo, message: String, lines: [String],
                                              action: String, destructive: Bool) async throws -> Bool {
        if state.settings.security.mcpUnconfirmedVariableChanges.allows(isLocal: isLocal) { return true }
        guard let session = state.keySession, let controller = delegate?.contentController(for: session) else {
            throw MCPToolError.failed("Pharos has no window to ask the user in.")
        }
        let seconds = MCPToolCatalog.variableConfirmationSeconds
        switch await controller.confirmAgentChange(client, message: message, detail: lines.joined(separator: "\n"),
                                                   action: action, destructive: destructive, timeoutSeconds: seconds) {
        case .approved: return false
        case .declined:
            throw MCPToolError.refused("The user declined this in Pharos. Nothing was changed.")
        case .timedOut:
            throw MCPToolError.refused("The user did not answer Pharos's confirmation within \(seconds) seconds, so nothing was changed. Check with them before trying again.")
        case .busy:
            throw MCPToolError.refused("Pharos is waiting for the user to answer another dialog. Nothing was changed. Try again once they have.")
        }
    }

    private static func noteUnaskedVariableChange(_ message: String) {
        guard let session = state.keySession, let controller = delegate?.contentController(for: session) else { return }
        controller.showAgentNotice(message, duration: 5)
    }

    private static let variableChangedMeanwhile = MCPToolError.refused(
        "The variable changed while Pharos was waiting for the user's answer, so nothing was saved. Call list_variables and try again.")

    private static func createVariable(_ args: MCPArguments, client: MCPClientInfo) async throws -> JSONValue {
        let located = try locate(try args.string("tab_id"))
        guard let connectionId = located.tab.connectionId else {
            throw MCPToolError.refused("Tab “\(located.tab.name)” has no database connection.")
        }
        let store = try loadedVariables()
        let name = try args.string("name")
        try checkVariableName(name, in: store.variables, excluding: nil)
        let type = try variableType(args)
        let value = try variableValue(args)
        try checkVariableValue(value, as: type)
        let links = [connectionId]
        let access: VariableAIAccess = isLocal ? .local : .all

        let who = DisplayEscape.escaped(client.displayName)
        let unasked = try await confirmVariableChange(
            client, message: String(localized: "\(who) wants to create the variable {{\(name)}}"),
            lines: [sheetLine(String(localized: "Type"), to: type.displayName),
                    sheetLine(String(localized: "Value"), to: sheetText(forValue: value)),
                    sheetLine(String(localized: "Available on"), to: sheetText(forLinks: links)),
                    sheetLine(String(localized: "AI apps"), to: access.displayLabel)],
            action: String(localized: "Create"), destructive: false)

        try checkVariableName(name, in: store.variables, excluding: nil)
        let variable = QueryVariable(name: name, value: value, type: type, connectionIds: links, mcpAccess: access)
        try saveVariables(store.variables + [variable], in: store)
        Log.ui.info("MCP client \(client.displayName, privacy: .public) created a variable")
        if unasked { noteUnaskedVariableChange(String(localized: "\(who) created the variable {{\(name)}}.")) }
        return ["variable": describe(variable: variable, links: links, shareValues: sharesVariableValues),
                "values_shared": .bool(sharesVariableValues)]
    }

    private static func updateVariable(_ args: MCPArguments, client: MCPClientInfo) async throws -> JSONValue {
        let located = try locate(try args.string("tab_id"))
        guard let connectionId = located.tab.connectionId else {
            throw MCPToolError.refused("Tab “\(located.tab.name)” has no database connection.")
        }
        let store = try loadedVariables()
        let id = try args.string("variable_id")
        let granted = grantedConnections
        let original = try changeableVariable(id, on: connectionId, in: store, grantedConnections: granted)
        guard args.has("name") || args.has("type") || args.has("value") else {
            throw MCPToolError.invalidArgument("Give name, type, or value to change.")
        }
        let name = args.has("name") ? try args.string("name") : nil
        let type = args.has("type") ? try variableType(args) : nil
        let value = args.has("value") ? try variableValue(args) : nil

        if let name { try checkVariableName(name, in: store.variables, excluding: original.id) }
        if let value {
            try checkVariableValue(value, as: type ?? original.type)
        } else if let type, type != original.type {
            guard sharesVariableValues else {
                throw MCPToolError.refused("This app cannot read variable values, so give a value along with the new type.")
            }
            try checkVariableValue(original.value, as: type)
        }

        var updated = original
        updated.name = name ?? original.name
        updated.type = type ?? original.type
        updated.value = value ?? original.value

        var lines: [String] = []
        if name != nil { lines.append(sheetLine(String(localized: "Name"), from: original.name, to: updated.name)) }
        if type != nil { lines.append(sheetLine(String(localized: "Type"), from: original.type.displayName, to: updated.type.displayName)) }
        if value != nil { lines.append(sheetLine(String(localized: "Value"), from: sheetText(forValue: original.value), to: sheetText(forValue: updated.value))) }
        if name != nil && updated.name != original.name {
            lines.append(String(localized: "Cards that use {{\(original.name)}} are not rewritten."))
        }

        let who = DisplayEscape.escaped(client.displayName)
        let unasked = try await confirmVariableChange(
            client, message: String(localized: "\(who) wants to change the variable {{\(original.name)}}"),
            lines: lines, action: String(localized: "Change"), destructive: true)

        guard try changeableVariable(id, on: connectionId, in: store, grantedConnections: grantedConnections) == original else {
            throw variableChangedMeanwhile
        }
        if name != nil { try checkVariableName(updated.name, in: store.variables, excluding: original.id) }
        try saveVariables(store.variables.map { $0.id == original.id ? updated : $0 }, in: store)
        Log.ui.info("MCP client \(client.displayName, privacy: .public) changed a variable")
        if unasked { noteUnaskedVariableChange(String(localized: "\(who) changed the variable {{\(original.name)}}.")) }
        return ["variable": describe(variable: updated, links: updated.connectionIds, shareValues: sharesVariableValues),
                "values_shared": .bool(sharesVariableValues)]
    }

    private static func deleteVariable(_ args: MCPArguments, client: MCPClientInfo) async throws -> JSONValue {
        let located = try locate(try args.string("tab_id"))
        guard let connectionId = located.tab.connectionId else {
            throw MCPToolError.refused("Tab “\(located.tab.name)” has no database connection.")
        }
        let store = try loadedVariables()
        let id = try args.string("variable_id")
        let granted = grantedConnections
        let original = try changeableVariable(id, on: connectionId, in: store, grantedConnections: granted)

        let who = DisplayEscape.escaped(client.displayName)
        let unasked = try await confirmVariableChange(
            client, message: String(localized: "\(who) wants to delete the variable {{\(original.name)}}"),
            lines: [sheetLine(String(localized: "Available on"), to: sheetText(forLinks: original.connectionIds)),
                    String(localized: "Cards that use it cannot run until it is defined again.")],
            action: String(localized: "Delete"), destructive: true)

        guard try changeableVariable(id, on: connectionId, in: store, grantedConnections: grantedConnections) == original else {
            throw variableChangedMeanwhile
        }
        try saveVariables(store.variables.filter { $0.id != original.id }, in: store)
        Log.ui.info("MCP client \(client.displayName, privacy: .public) deleted a variable")
        if unasked { noteUnaskedVariableChange(String(localized: "\(who) deleted the variable {{\(original.name)}}.")) }
        return ["deleted": true, "name": .string(original.name)]
    }

    // MARK: - Cards

    private static func describe(card: QueryCard, in located: Located) -> JSONValue {
        let phase = located.controller.runPhase(ofCard: card.id, inTab: located.tab.id)
        let status: String
        if phase != .idle {
            status = phase.rawValue
        } else if card.lastFailureId != nil {
            status = "failed"
        } else if card.lastRun != nil {
            status = "succeeded"
        } else {
            status = "never_run"
        }
        var o: [String: JSONValue] = [
            "id": .string(card.id),
            "name": .optional(card.name),
            "version": .int(card.version),
            "lineage_id": .string(card.lineageId),
            "locked": .bool(card.isLocked),
            "kind": .string(card.kind.rawValue),
            "sql": .string(card.sql),
            "notes": .optional(card.hasNotes ? card.notes : nil),
            "status": .string(status),
            "has_result": .bool(located.session.resultStore[located.tab.id].result(forCard: card.id)?.hasResult ?? false),
            "is_displayed": .bool(located.tab.document.displayedCardId == card.id),
        ]
        var withheld = withheldFromResult(of: card, in: located)
        if let run = card.lastRun {
            var r: [String: JSONValue] = [
                "run_id": .string(run.runId),
                "finished_at": .string(isoFormatter.string(from: run.finishedAt)),
                "execution_time_ms": .int(Int(run.executionTimeMs)),
            ]
            let referencesVariables = run.rawSQL.map { !VariableSubstitutor.referencedNames(in: $0).isEmpty } ?? false
            if withheld.isEmpty && (sharesVariableValues || !referencesVariables) {
                r["ran_sql"] = .string(run.renderedSQL)
            }
            switch run.summary {
            case let .rows(count, hasMore):
                r["rows"] = .int(count)
                r["server_has_more"] = .bool(hasMore)
            case let .affected(n):
                r["rows_affected"] = .int(n)
            }
            o["last_run"] = .object(r)
        }
        if let failureId = card.lastFailureId,
           let failure = located.tab.failureLog.entries.first(where: { $0.id == failureId }) {
            let failed = withheldNames(in: [failure.rawSQL ?? card.sql], connectionId: located.tab.connectionId,
                                       filledInAt: failure.timestamp)
            if failed.isEmpty { o["last_error"] = .string(failure.message) }
            withheld = Array(Set(withheld + failed)).sorted()
        }
        if !withheld.isEmpty {
            o["withheld"] = .string(withheldMessage(withheld, what: "This card's last run"))
        }
        if card.resultsRemoved { o["results_removed"] = true }
        return .object(o)
    }

    private static func listCards(_ args: MCPArguments) throws -> JSONValue {
        let located = try locate(try args.string("tab_id"))
        return [
            "tab": describe(tab: located.tab),
            "cards": .array(located.tab.document.cards.map { describe(card: $0, in: located) }),
        ]
    }

    private static func getCard(_ args: MCPArguments) throws -> JSONValue {
        let located = try locate(try args.string("tab_id"))
        let card = try card(try args.string("card_id"), in: located)
        return ["tab_id": .string(located.tab.id), "card": describe(card: card, in: located)]
    }

    private static func createCard(_ args: MCPArguments, client: MCPClientInfo) throws -> JSONValue {
        let sql = try args.string("sql")
        var located = try locate(try args.string("tab_id"))
        let after = args.optionalString("after_card_id")
        if let after { _ = try card(after, in: located) }
        let name = args.optionalString("name").map(AuthoredLabelSanitizer.committed).flatMap { $0.isEmpty ? nil : $0 }
        let notes = args.optionalString("notes")
        var newId = ""
        located.session.updateTab(id: located.tab.id) { tab in
            newId = after.map { tab.document.insertCard(after: $0, sql: sql, name: name) }
                ?? tab.document.appendCard(sql: sql, name: name)
            if let notes { tab.document.setNotes(cardId: newId, notes) }
        }
        located.controller.agentChangedCards(inTab: located.tab.id, anchor: newId)
        located.controller.showAgentNotice(String(localized: "\(client.displayName) added a card."))
        Log.ui.info("MCP client \(client.displayName, privacy: .public) added a card")
        located = try locate(located.tab.id)
        let card = try card(newId, in: located)
        return ["tab_id": .string(located.tab.id), "card": describe(card: card, in: located)]
    }

    private static func updateCard(_ args: MCPArguments, client: MCPClientInfo) throws -> JSONValue {
        var located = try locate(try args.string("tab_id"))
        let cardId = try args.string("card_id")
        let original = try card(cardId, in: located)
        guard args.has("sql") || args.has("name") || args.has("notes") else {
            throw MCPToolError.invalidArgument("Give sql, name or notes to change.")
        }
        if args.has("sql") {
            guard original.kind == .sql else {
                throw MCPToolError.refused("This card holds a psql command or COPY data, which Pharos does not run; its text cannot be edited here.")
            }
            if original.isLocked {
                let newest = located.tab.document.cards.last { $0.lineageId == original.lineageId }
                throw MCPToolError.refused("This card is a locked version: its SQL is what its results came from. Edit the newest version (card \(newest?.id ?? cardId)), or create_card for a new query.")
            }
            guard located.controller.runPhase(ofCard: cardId, inTab: located.tab.id) == .idle else {
                throw MCPToolError.refused("This card is running or waiting to run. Wait for it (get_card) or cancel_card first.")
            }
        }
        let sql = args.optionalString("sql")
        let name = args.optionalString("name")
        let notes = args.optionalString("notes")
        located.session.updateTab(id: located.tab.id) { tab in
            if let sql { tab.document.updateSQL(cardId: cardId, sql) }
            if let name { tab.document.rename(cardId: cardId, name: AuthoredLabelSanitizer.committed(name)) }
            if let notes { tab.document.setNotes(cardId: cardId, notes.isEmpty ? nil : notes) }
        }
        located.controller.agentChangedCards(inTab: located.tab.id, anchor: cardId)
        located.controller.showAgentNotice(String(localized: "\(client.displayName) edited a card."))
        located = try locate(located.tab.id)
        return ["tab_id": .string(located.tab.id), "card": describe(card: try card(cardId, in: located), in: located)]
    }

    private static func runCard(_ args: MCPArguments, client: MCPClientInfo) async throws -> JSONValue {
        var located = try locate(try args.string("tab_id"))
        let cardId = try args.string("card_id")
        let replace = try args.bool("replace", default: false)
        let waitSeconds = try args.int("wait_seconds", default: MCPToolCatalog.defaultWaitSeconds,
                                       range: 0...MCPToolCatalog.maxWaitSeconds)
        let limit = try args.int("limit", default: 20, range: 0...MCPToolCatalog.maxRowLimit)
        let maxCell = try args.int("max_cell_chars", default: MCPToolCatalog.defaultMaxCellChars,
                                   range: 1...MCPToolCatalog.maxCellChars)
        let card = try card(cardId, in: located)
        guard card.kind == .sql else {
            throw MCPToolError.refused("This card holds a psql command or COPY data, which Pharos does not run.")
        }
        guard !card.sql.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw MCPToolError.refused("This card has no SQL. Give it some with update_card.")
        }
        guard let connectionId = located.tab.connectionId else {
            throw MCPToolError.refused("Tab “\(located.tab.name)” has no connection. Choose one in Pharos.")
        }
        let tabId = located.tab.id
        let controller = located.controller
        let allowedSchema = MCPAccessPolicy.effectiveAllowedSchema(
            tabSchema: located.tab.schemaName,
            restrictToSchema: located.tab.mcpRestrictToSchema
        )
        var runIdsBefore = Set(located.tab.document.cards.compactMap { $0.lastRun?.runId })
        var failureBefore = card.lastFailureId

        if controller.runPhase(ofCard: cardId, inTab: tabId) == .idle {
            let rendered = VariableSubstitutor.render(card.sql, with: usableVariables(for: connectionId))
            if !rendered.unresolved.isEmpty || !rendered.invalid.isEmpty {
                let parts = rendered.unresolved.map { "{{\($0)}} is not defined for this connection, or the user has not shared it with this app (Variable Manager, AI apps)" }
                    + rendered.invalid.map { "{{\($0.name)}}: \($0.reason)" }
                throw MCPToolError.refused("The card's variables cannot be filled in: \(parts.joined(separator: "; ")). Fix them with list_variables and create_variable or update_variable, which the user confirms, or ask the user to in Pharos's Variable Manager.")
            }
            let engine = state.connections.first { $0.id == connectionId }?.engine ?? .postgres
            let duckDB = engine == .duckdb
            if let allowedSchema,
               let violation = MCPStatementPolicy.schemaViolation(in: rendered.sql, allowedSchema: allowedSchema, duckDB: duckDB) {
                throw MCPToolError.refused(violation)
            }
            let reasons = MCPStatementPolicy.reasons(in: rendered.sql, duckDB: duckDB)
            if !reasons.isEmpty && !state.settings.security.mcpWrites.allows(isLocal: isLocal) {
                throw MCPToolError.refused("Pharos lets this app run only statements that read the database: one SELECT, WITH, VALUES, TABLE, EXPLAIN or SHOW\(duckDB ? " (or FROM, DESCRIBE, SUMMARIZE)" : ""), with nothing that changes data or reaches files or other servers. This card has \(reasons.joined(separator: ", ")). The user can allow it in Pharos: Settings ▸ Security & Privacy ▸ AI apps that can change data. Each run is then confirmed in Pharos, unless the user also lets this app change data without asking.")
            }
            try await ensureConnected(connectionId)
            located = try locate(tabId)
            guard located.tab.document.card(cardId) != nil else {
                throw MCPToolError.notFound("The card was deleted.")
            }
            guard located.tab.connectionId == connectionId,
                  MCPAccessPolicy.effectiveAllowedSchema(
                    tabSchema: located.tab.schemaName,
                    restrictToSchema: located.tab.mcpRestrictToSchema
                  ) == allowedSchema else {
                throw MCPToolError.refused("This tab's connection or schema changed before the run could start. Inspect list_tabs and try again.")
            }
            runIdsBefore = Set(located.tab.document.cards.compactMap { $0.lastRun?.runId })
            failureBefore = located.tab.document.card(cardId)?.lastFailureId
            controller.agentRunRequests[cardId] = ContentViewController.AgentRunRequest(
                client: client,
                appId: appId,
                isLocal: isLocal,
                unconfirmed: state.settings.security.mcpUnconfirmedWrites.allows(isLocal: isLocal),
                allowedSchema: allowedSchema,
                connectionId: connectionId
            )
            controller.runCard(cardId, mode: replace ? .replace : .run, inTab: tabId)
            controller.showAgentNotice(String(localized: "\(client.displayName) ran a card."))
        }

        _ = await wait(seconds: Double(waitSeconds)) {
            controller.runPhase(ofCard: cardId, inTab: tabId) == .idle
        }

        located = try locate(tabId)
        let phase = controller.runPhase(ofCard: cardId, inTab: tabId)
        if phase != .idle {
            let note = phase == .awaitingConfirmation
                ? "The user has not answered Pharos's confirmation yet."
                : "The run has not finished yet."
            let current = located.tab.document.card(cardId)
            return [
                "tab_id": .string(tabId), "card_id": .string(cardId), "status": .string(phase.rawValue),
                "message": .string(note + " Call get_card to follow it, then get_card_result."),
                "card": current.map { describe(card: $0, in: located) } ?? .null,
            ]
        }

        if let resultCard = located.tab.document.cards.first(where: { c in
            c.lastRun.map { !runIdsBefore.contains($0.runId) } ?? false
        }) {
            var out: [String: JSONValue] = [
                "tab_id": .string(tabId), "card_id": .string(resultCard.id), "status": "succeeded",
                "card": describe(card: resultCard, in: located),
            ]
            if resultCard.id != cardId {
                out["message"] = .string("The card had run before and its SQL changed, so the result is on a new version: card \(resultCard.id). The old version is locked.")
            }
            if limit > 0, withheldFromResult(of: resultCard, in: located).isEmpty,
               let result = located.session.resultStore[tabId].result(forCard: resultCard.id) {
                out["result"] = try await page(of: result, offset: 0, limit: limit, maxCellChars: maxCell)
            }
            return .object(out)
        }
        let current = located.tab.document.card(cardId)
        if let failureId = current?.lastFailureId, failureId != failureBefore {
            let failure = located.tab.failureLog.entries.first { $0.id == failureId }
            let failed = withheldNames(in: [failure?.rawSQL ?? current?.sql], connectionId: located.tab.connectionId,
                                       filledInAt: failure?.timestamp)
            let message = failed.isEmpty ? failure?.message ?? "The run failed."
                : withheldMessage(failed, what: "The run failed. It")
            return [
                "tab_id": .string(tabId), "card_id": .string(cardId), "status": "failed",
                "error": .string(message),
                "card": current.map { describe(card: $0, in: located) } ?? .null,
            ]
        }
        return [
            "tab_id": .string(tabId), "card_id": .string(cardId), "status": "cancelled",
            "message": "The run did not happen: the user cancelled it or answered Cancel to Pharos's confirmation, or while it waited the tab's MCP grant or schema changed, a variable stopped being shared, or the card came to hold more than this app may run.",
            "card": current.map { describe(card: $0, in: located) } ?? .null,
        ]
    }

    private static func getCardResult(_ args: MCPArguments) async throws -> JSONValue {
        let located = try locate(try args.string("tab_id"))
        let cardId = try args.string("card_id")
        let card = try card(cardId, in: located)
        let offset = try args.int("offset", default: 0, range: 0...Int(Int32.max))
        let limit = try args.int("limit", default: MCPToolCatalog.defaultRowLimit, range: 1...MCPToolCatalog.maxRowLimit)
        let maxCell = try args.int("max_cell_chars", default: MCPToolCatalog.defaultMaxCellChars,
                                   range: 1...MCPToolCatalog.maxCellChars)
        guard let result = located.session.resultStore[located.tab.id].result(forCard: cardId), result.hasResult else {
            throw MCPToolError.notFound("This card holds no result. Run it with run_card first.")
        }
        let withheld = withheldFromResult(of: card, in: located)
        guard withheld.isEmpty else {
            throw MCPToolError.refused(withheldMessage(withheld, what: "The run that made this card's result"))
        }
        return [
            "tab_id": .string(located.tab.id), "card_id": .string(cardId),
            "result": try await page(of: result, offset: offset, limit: limit, maxCellChars: maxCell),
        ]
    }

    /// A page of a result: rows in memory, or read from where a reopened
    /// workspace or Session stored them.
    private static func page(of result: CardResult, offset: Int, limit: Int, maxCellChars: Int) async throws -> JSONValue {
        if let affected = result.executeResult {
            return ["kind": "statement", "rows_affected": .int(Int(affected.rowsAffected)),
                    "execution_time_ms": .int(Int(affected.executionTimeMs))]
        }
        var rows = result.queryResult
        if rows == nil, result.isLoadable {
            let stored = result
            rows = await Task.detached(priority: .userInitiated) {
                ContentViewController.loadStoredRows(stored)
            }.value
        }
        guard let rows else { throw MCPToolError.failed("Pharos could not read this card's stored rows.") }
        let columns = rows.columns.map { MCPResultShaper.Column(name: $0.name, type: $0.dataType) }
        let page = MCPResultShaper.page(columns: columns, rowCount: rows.rows.rowCount, serverHasMore: rows.hasMore,
                                        offset: offset, limit: limit, maxCellChars: maxCellChars) { r, c in
            rows.rows.string(r, c)
        }
        guard case var .object(o) = page else { return page }
        o["kind"] = "rows"
        o["execution_time_ms"] = .int(Int(result.executionTimeMs))
        return .object(o)
    }

    private static func cancelCard(_ args: MCPArguments) throws -> JSONValue {
        let located = try locate(try args.string("tab_id"))
        let cardId = try args.string("card_id")
        _ = try card(cardId, in: located)
        let message: String
        switch located.controller.cancelCard(cardId, inTab: located.tab.id) {
        case .removedFromQueue: message = "The card was waiting to run; it no longer will."
        case .cancelling: message = "Pharos asked the server to cancel the run. Call get_card to see it end."
        case .awaitingConfirmation:
            throw MCPToolError.refused("The run is waiting for the user to answer Pharos's confirmation; only they can cancel it there.")
        case .notRunning: message = "The card was not running."
        }
        return ["tab_id": .string(located.tab.id), "card_id": .string(cardId), "message": .string(message)]
    }

    // MARK: - Saving

    private static func saveSession(_ args: MCPArguments, client: MCPClientInfo) async throws -> JSONValue {
        let located = try locate(try args.string("tab_id"))
        let tabId = located.tab.id
        let controller = located.controller
        guard !ContentViewController.sessionWritesInFlight.contains(tabId) else {
            throw MCPToolError.refused("This tab is being saved already. Try again in a moment.")
        }

        if located.tab.savedQueryId != nil || located.tab.sourceURL != nil {
            let ok = await withCheckedContinuation { (done: CheckedContinuation<Bool, Never>) in
                controller.saveTabInPlace(id: tabId, reportErrors: false) { done.resume(returning: $0) }
            }
            guard ok else { throw MCPToolError.failed("Pharos could not save the tab. The log has the reason.") }
            controller.showAgentNotice(String(localized: "\(client.displayName) saved this tab."))
            let tab = try locate(tabId).tab
            return ["saved": true, "saved_session_id": .optional(tab.savedQueryId),
                    "file": .optional(tab.sourceURL?.path), "name": .string(tab.name)]
        }

        let name = AuthoredLabelSanitizer.committed(args.optionalString("name") ?? located.tab.name)
        guard !name.isEmpty else { throw MCPToolError.invalidArgument("The Session needs a name.") }
        let folder = args.optionalString("folder").map(AuthoredLabelSanitizer.committed).flatMap { $0.isEmpty ? nil : $0 }
        let existing = (try? PharosCore.loadSavedQueries()) ?? []
        if existing.contains(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame && ($0.folder ?? "") == (folder ?? "") }) {
            throw MCPToolError.refused("A saved Session named “\(name)” is already in \(folder.map { "folder “\($0)”" } ?? "the library"). Choose another name.")
        }
        let outcome = await withCheckedContinuation { (done: CheckedContinuation<Result<SavedQuery, MCPToolError>, Never>) in
            controller.saveAsNewSession(tabId: tabId, name: name, folder: folder) { done.resume(returning: $0) }
        }
        let saved = try outcome.get()
        controller.showAgentNotice(String(localized: "\(client.displayName) saved this tab as “\(saved.name)”."))
        Log.ui.info("MCP client \(client.displayName, privacy: .public) saved a Session")
        return ["saved": true, "saved_session_id": .string(saved.id), "name": .string(saved.name),
                "folder": .optional(saved.folder)]
    }
}
