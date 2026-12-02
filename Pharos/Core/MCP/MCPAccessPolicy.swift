import Foundation

/// Which tabs, schemas, and query variables an MCP client may reach.
///
/// An MCP client has no carte-blanche access to connections, saved Sessions,
/// workspaces, or query history. Instead, the user explicitly grants each
/// approved client access to individual open query tabs in the query editor
/// bar, optionally (and by default) restricted to the tab's chosen schema.
/// Query variables still have their own opt-in (`allowsVariable`).
/// Foundation only (`scripts/test-mcp-access-policy.sh`).
enum MCPAccessPolicy {

    /// A tab is shared with `appId` only when the tab has a connection AND
    /// `allowedAppIds` explicitly includes `appId`.
    static func allowsTab(connectionId: String?, allowedAppIds: [String], appId: String) -> Bool {
        guard let connectionId, !connectionId.isEmpty, !appId.isEmpty else { return false }
        return allowedAppIds.contains(appId)
    }

    /// The single schema an MCP call on a tab is locked to, or nil when the
    /// tab allows all schemas (either because `restrictToSchema` is false or
    /// because the tab's schema is set to "All Schemas" / nil).
    static func effectiveAllowedSchema(tabSchema: String?, restrictToSchema: Bool) -> String? {
        guard restrictToSchema,
              let s = tabSchema?.trimmingCharacters(in: .whitespacesAndNewlines),
              !s.isEmpty else {
            return nil
        }
        return s
    }

    /// A query variable: a global one is shared (it names no database); a
    /// linked one only when one of its connections is among `allowed` (the
    /// connections of the client's granted tabs). `links` are the shared ones
    /// among them, which is all a client is told.
    static func variableLinks(_ connectionIds: [String], allowed: Set<String>) -> (shared: Bool, links: [String]) {
        guard !connectionIds.isEmpty else { return (true, []) }
        let links = connectionIds.filter(allowed.contains)
        return (!links.isEmpty, links)
    }

    /// A query variable a client may use: the user shares it with the app's
    /// tier (`sharedWithApp`: the variable's own "AI apps" choice, off until
    /// they choose), and it is global or linked to a connection in `allowed`.
    static func allowsVariable(connectionIds: [String], sharedWithApp: Bool, allowed: Set<String>) -> Bool {
        sharedWithApp && variableLinks(connectionIds, allowed: allowed).shared
    }

    /// The `{{name}}` tokens of a card (`referenced`) that the client may not
    /// have filled in, sorted: every one that is not the name of a variable it
    /// may use now (`usable`). A name that is no longer defined counts, since
    /// nothing says what value it stood for; so does one whose variable took
    /// the name after the run, which the caller leaves out of `usable`
    /// (`MCPVariableAccess.withheldNames`). While any is left, what the run
    /// sent, returned and failed with is withheld.
    static func withheldNames(referenced: Set<String>, usable: Set<String>) -> [String] {
        referenced.subtracting(usable).sorted()
    }

    /// Whether a client may change or delete a query variable: every
    /// connection it is linked to is in `allowed` (the connections of the
    /// client's granted tabs). A global one names no database and is allowed;
    /// the user confirms each change.
    static func allowsVariableChange(_ connectionIds: [String], allowed: Set<String>) -> Bool {
        connectionIds.allSatisfy(allowed.contains)
    }
}
