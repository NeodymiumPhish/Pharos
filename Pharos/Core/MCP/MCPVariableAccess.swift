import Foundation

/// Which query variables an AI app may use, and which `{{name}}` tokens of a
/// card or a past run it may not have filled in.
///
/// A variable is the app's to use on a granted tab when both hold
/// (`MCPAccessPolicy.allowsVariable`): its own "AI apps" choice
/// (`QueryVariable.mcpAccess`, off until the user chooses in the Variable
/// Manager) includes the app's tier, and it is global or linked to a
/// connection among the granted tab(s) (`allowed`).
enum MCPVariableAccess {

    /// The connection IDs reachable by `appId` across a set of open tabs.
    static func grantedConnectionIds(appId: String, tabs: [(connectionId: String?, allowedAppIds: [String])]) -> Set<String> {
        var ids: Set<String> = []
        for tab in tabs {
            if let connId = tab.connectionId,
               MCPAccessPolicy.allowsTab(connectionId: connId, allowedAppIds: tab.allowedAppIds, appId: appId) {
                ids.insert(connId)
            }
        }
        return ids
    }

    /// Whether an app of this tier may use `variable` given `allowed` connections.
    static func allows(_ variable: QueryVariable, isLocal: Bool, allowed: Set<String>) -> Bool {
        MCPAccessPolicy.allowsVariable(connectionIds: variable.connectionIds,
                                       sharedWithApp: variable.mcpAccess.allows(isLocal: isLocal),
                                       allowed: allowed)
    }

    /// Those of `variables` an app of this tier may use. Unnamed rows (a new
    /// one the user has not named yet) are left out.
    static func usable(_ variables: [QueryVariable], isLocal: Bool, allowed: Set<String>) -> [QueryVariable] {
        variables.filter { !$0.name.isEmpty && allows($0, isLocal: isLocal, allowed: allowed) }
    }

    /// The `{{name}}` tokens in `texts` that are not among `usable`, sorted:
    /// a variable not shared with the app, one linked elsewhere, or one that
    /// no longer exists.
    static func withheldNames(in texts: [String?], usable: [QueryVariable], filledInAt: Date?? = .none) -> [String] {
        var referenced: Set<String> = []
        for text in texts {
            if let text { referenced.formUnion(VariableSubstitutor.referencedNames(in: text)) }
        }
        let names: [String]
        switch filledInAt {
        case .none:
            names = usable.map(\.name)
        case let .some(time):
            names = usable.filter { variable in
                guard let since = variable.nameSince else { return true }
                guard let time else { return false }
                return since <= time
            }.map(\.name)
        }
        return MCPAccessPolicy.withheldNames(referenced: referenced, usable: Set(names))
    }

    /// `{{a}}, {{b}}`, for a message to the app.
    static func tokenList(_ names: [String]) -> String {
        names.map { "{{\($0)}}" }.joined(separator: ", ")
    }
}
