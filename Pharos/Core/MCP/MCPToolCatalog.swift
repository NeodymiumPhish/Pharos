import Foundation

/// The tools Pharos offers MCP clients, with their JSON schemas.
///
/// Foundation only: the stdio bridge answers `tools/list` from this same list
/// while Pharos is not reachable, and scripts/test-mcp-protocol.sh checks it.
/// The handlers are `MCPToolHandlers` (app only).
enum MCPToolCatalog {

    struct Tool {
        let name: String
        let title: String
        let description: String
        let properties: [String: JSONValue]
        let required: [String]
        /// Reads only: no card, tab or Session changes.
        let readOnly: Bool
        /// Can change data in a database (behind the confirmation).
        let destructive: Bool

        var inputSchema: JSONValue {
            .object([
                "type": "object",
                "properties": .object(properties),
                "required": .array(required.map(JSONValue.string)),
                "additionalProperties": false,
            ])
        }

        var definition: JSONValue {
            .object([
                "name": .string(name),
                "title": .string(title),
                "description": .string(description),
                "inputSchema": inputSchema,
                "annotations": .object([
                    "title": .string(title),
                    "readOnlyHint": .bool(readOnly),
                    "destructiveHint": .bool(destructive),
                    "idempotentHint": .bool(readOnly),
                    "openWorldHint": .bool(false),
                ]),
            ])
        }
    }

    // MARK: - Limits

    /// Rows a result page holds when the client does not say.
    static let defaultRowLimit = 50
    static let maxRowLimit = 500
    /// Characters of one cell before it is cut, when the client does not say.
    static let defaultMaxCellChars = 200
    static let maxCellChars = 10_000
    /// Roughly how much row text one response carries. A page stops early
    /// rather than hand a model's context a megabyte of rows.
    static let rowByteBudget = 100_000
    /// How long `run_card` waits for the run to end, when the client does not say.
    static let defaultWaitSeconds = 30
    static let maxWaitSeconds = 300
    /// How long a variable change waits for the user's answer. Shorter than
    /// the minute after which common MCP clients give up on a call.
    static let variableConfirmationSeconds = 45

    // MARK: - Schema pieces

    private static func string(_ description: String) -> JSONValue {
        ["type": "string", "description": .string(description)]
    }

    private static func integer(_ description: String, minimum: Int, maximum: Int, default value: Int) -> JSONValue {
        ["type": "integer", "description": .string(description),
         "minimum": .int(minimum), "maximum": .int(maximum), "default": .int(value)]
    }

    private static let tabId = string("A query tab's id, from list_tabs.")
    private static let cardId = string("A card's id, from list_cards or create_card.")

    private static let pageProperties: [String: JSONValue] = [
        "offset": integer("First row to return (0-based).", minimum: 0, maximum: Int(Int32.max), default: 0),
        "limit": integer("Rows to return.", minimum: 1, maximum: maxRowLimit, default: defaultRowLimit),
        "max_cell_chars": integer("Characters of a cell before it is cut short.",
                                  minimum: 1, maximum: maxCellChars, default: defaultMaxCellChars),
    ]

    // MARK: - Writing guidance

    // The rules of docs/ai-agent-query-format.md, for the fields a client
    // fills in directly. Repeated on the fields because some clients do not
    // pass the server's instructions to their model.

    private static let cardNameGuide = "Two to four words in Title Case, at most 40 characters, saying what the query returns rather than how it gets it. Keep identifiers as written (pg_class, orders.id). No quotes or ending punctuation, and a different name from the tab's other cards."

    private static let cardNotesGuide = "Plain text, not Markdown. Write only the text: no /* */ and no lines of = characters, which Pharos adds itself when it saves a .sql file. First line: Q<n>. and the title in capitals, where n is the card's place in the tab. Then what the query returns, in a sentence or two, and what to compare it with or how to read the result. Keep lines short: the notes sit beside the SQL."

    private static let variableNameGuide = "Without braces. Letters, digits and underscores, with at least one letter or underscore. Use lower_snake_case that says what the value is (start_date, customer_id). Unique across all of Pharos's variables."

    private static let variableType: JSONValue = [
        "type": "string",
        "enum": ["literal", "text", "number", "bool", "date", "timestamp", "timestamptz", "list_text", "list_number"],
        "description": "How the value goes into the SQL. text is quoted for you, so write {{name}} without quotes. list_text and list_number include their parentheses, so write IN {{name}}. Use literal only for SQL itself, such as a table or column name: it goes in verbatim. Prefer a typed variable for data.",
    ]

    private static let variableValueGuide = "By type. number: 42 or 2.5. bool: true, false or NULL. date: YYYY-MM-DD or today. timestamp: YYYY-MM-DD HH:MM:SS or now. timestamptz: YYYY-MM-DD HH:MM:SS followed by an IANA zone such as Europe/Paris, or now. list_text and list_number: one item per line. text and literal: any text."

    private static let variableId = string("A variable's id, from list_variables or create_variable.")

    // MARK: - The tools

    static let tools: [Tool] = [
        Tool(name: "list_tabs", title: "List shared tabs",
             description: "The open query tabs in Pharos that the user explicitly shared with this app: id, name, database connection, engine, schema, whether the tab is locked to that schema, connection status, read-only state, bound Session, card count, and whether it has unsaved changes. Tabs the user has not shared with this app are not listed.",
             properties: [:], required: [], readOnly: true, destructive: false),

        Tool(name: "list_tables", title: "List tables in tab's schema",
             description: "Lists tables and views available to a shared tab. If the tab is locked to a specific schema, only objects in that schema are returned; otherwise objects across the tab's connection are listed. Use this instead of querying information_schema or pg_catalog directly.",
             properties: [
                "tab_id": tabId,
                "search": string("Only tables or views whose name contains this text (case-insensitive)."),
             ],
             required: ["tab_id"], readOnly: true, destructive: false),

        Tool(name: "describe_table", title: "Describe a table",
             description: "Returns the columns (name, data type, nullability, default value, and whether it is part of the primary key) of a table or view in a shared tab's allowed schema. Use this instead of querying information_schema or pg_catalog directly.",
             properties: [
                "tab_id": tabId,
                "table": string("The table or view name (from list_tables)."),
                "schema": string("Optional schema name when the tab is not locked to a single schema. Refused if the tab is locked to a different schema."),
             ],
             required: ["tab_id", "table"], readOnly: true, destructive: false),

        Tool(name: "list_variables", title: "List query variables",
             description: "The query variables a shared tab's cards can use as {{name}}: each one's id, name, type (literal, text, number, bool, date, timestamp, timestamptz, list_text or list_number) and whether it is global or linked to the tab's connection. Only the variables the user shares with this app are listed: they choose each variable's AI apps in Pharos's Variable Manager, and a card that uses any other {{name}} does not run for this app. Values are included only if the user allows it in Pharos's settings; run_card fills them in either way.",
             properties: ["tab_id": tabId],
             required: ["tab_id"], readOnly: true, destructive: false),

        Tool(name: "create_variable", title: "Create a query variable",
             description: "Define a new query variable linked to a shared tab's connection so cards can use it as {{name}}. It is shared with this app; the user decides which other AI apps can use it. Pharos asks the user to confirm in its window, unless they let this app change variables without asking, and this call waits for the answer; if they decline or do not answer, nothing is created.",
             properties: [
                "tab_id": tabId,
                "name": string("The variable's name. " + variableNameGuide),
                "type": variableType,
                "value": string("The value. " + variableValueGuide),
             ],
             required: ["tab_id", "name", "type", "value"], readOnly: false, destructive: false),

        Tool(name: "update_variable", title: "Edit a query variable",
             description: "Change a variable's name, type or value; give only what changes. Changing a value changes what every card using the variable runs. Renaming does not rewrite cards that use the old {{name}}: update them with update_card. Pharos asks the user to confirm in its window, unless they let this app change variables without asking, and this call waits for the answer. A variable linked to a connection this app has no shared tab on cannot be changed.",
             properties: [
                "tab_id": tabId,
                "variable_id": variableId,
                "name": string("The new name. " + variableNameGuide),
                "type": variableType,
                "value": string("The new value. " + variableValueGuide + " Required with a new type if this app cannot read variable values."),
             ],
             required: ["tab_id", "variable_id"], readOnly: false, destructive: true),

        Tool(name: "delete_variable", title: "Delete a query variable",
             description: "Delete a query variable. Cards that use it cannot run until it is defined again. Pharos asks the user to confirm in its window, unless they let this app change variables without asking, and this call waits for the answer. A variable linked to a connection this app has no shared tab on cannot be deleted.",
             properties: [
                "tab_id": tabId,
                "variable_id": variableId,
             ],
             required: ["tab_id", "variable_id"], readOnly: false, destructive: true),

        Tool(name: "list_cards", title: "List cards",
             description: "The query cards of a shared tab, top to bottom: id, name, version, whether it is locked, its SQL and notes, its run status (idle, queued, running, awaiting_confirmation) and its last run's summary or error.",
             properties: ["tab_id": tabId], required: ["tab_id"], readOnly: true, destructive: false),

        Tool(name: "get_card", title: "Get a card",
             description: "One card of a shared tab, as list_cards describes it. Use it to follow a run that run_card left running.",
             properties: ["tab_id": tabId, "card_id": cardId],
             required: ["tab_id", "card_id"], readOnly: true, destructive: false),

        Tool(name: "create_card", title: "Create a card",
             description: "Add a query card holding SQL to a shared tab and show it in Pharos. The card is not run: call run_card. Write one statement per card; Pharos query variables ({{name}}) are allowed, and create_variable defines a new one.",
             properties: [
                "tab_id": tabId,
                "sql": string("The card's SQL."),
                "name": string("The card's name. " + cardNameGuide),
                "notes": string("Notes about the query, shown beside it. " + cardNotesGuide),
                "after_card_id": string("Insert after this card. Default: at the end."),
             ],
             required: ["tab_id", "sql"], readOnly: false, destructive: false),

        Tool(name: "update_card", title: "Edit a card",
             description: "Change a card's SQL, name or notes. A locked card (an earlier version that has run) cannot change its SQL. Running an edited card that has run before keeps the old version and puts the edit in a new version below it.",
             properties: [
                "tab_id": tabId, "card_id": cardId,
                "sql": string("The new SQL."),
                "name": string("The new name. An empty string clears it. " + cardNameGuide),
                "notes": string("The new notes. An empty string clears them. " + cardNotesGuide),
             ],
             required: ["tab_id", "card_id"], readOnly: false, destructive: false),

        Tool(name: "run_card", title: "Run a card",
             description: "Run a card on its shared tab's connection (and locked schema, if restricted), wait for it to finish (up to wait_seconds), and return its status with the first page of rows. Only a statement that reads the database runs freely: one SELECT, WITH, VALUES, TABLE, EXPLAIN or SHOW (on DuckDB also FROM, DESCRIBE, SUMMARIZE) that changes nothing and reads no file or other server; Pharos holds such a run to that. Anything else (INSERT, UPDATE, DELETE, DDL, CREATE, COPY, ATTACH, SET, CALL, DO, more than one statement, DuckDB's read_csv and other file readers) is refused unless the user allows it in Pharos's settings. Then the user confirms each one in Pharos, and the status is awaiting_confirmation meanwhile, unless they let this app change data without asking; a statement that reaches outside the database (COPY, ATTACH, INSTALL, LOAD, EXPORT, SET, a file or another server) is confirmed every time. When the tab is locked to a schema, queries referencing other schemas, pg_catalog, or information_schema are refused. If the card had run before and its SQL changed, the result goes on a new version of the card: use the card_id this returns.",
             properties: [
                "tab_id": tabId, "card_id": cardId,
                "replace": ["type": "boolean", "default": false,
                            "description": "Replace the card's results in place instead of making a new version after an edit."],
                "wait_seconds": integer("How long to wait for the run to end before returning its status.",
                                        minimum: 0, maximum: maxWaitSeconds, default: defaultWaitSeconds),
                "limit": integer("Rows to return with the result.", minimum: 0, maximum: maxRowLimit, default: 20),
                "max_cell_chars": pageProperties["max_cell_chars"]!,
             ],
             required: ["tab_id", "card_id"], readOnly: false, destructive: true),

        Tool(name: "get_card_result", title: "Get a card's rows",
             description: "A page of the rows a card's last run returned: columns with their types, rows as text or null. Pages through the rows Pharos has loaded (its row limit, Settings ▸ Query); server_has_more says the database has more than that. Long cells are cut to max_cell_chars, and a page stops early when it grows too large: continue from next_offset.",
             properties: ["tab_id": tabId, "card_id": cardId].merging(pageProperties) { a, _ in a },
             required: ["tab_id", "card_id"], readOnly: true, destructive: false),

        Tool(name: "cancel_card", title: "Cancel a run",
             description: "Cancel a card's run: a queued card leaves the queue, a running one is cancelled on the server.",
             properties: ["tab_id": tabId, "card_id": cardId],
             required: ["tab_id", "card_id"], readOnly: false, destructive: false),

        Tool(name: "save_session", title: "Save a tab as a Session",
             description: "Save a shared tab's cards, and the results they hold, as a saved Session in the Pharos library. A tab already bound to a Session (or a .sql file) is saved in place; otherwise a new Session is created with the name given.",
             properties: [
                "tab_id": tabId,
                "name": string("The new Session's name. Default: the tab's name. Ignored for a tab already bound to a Session."),
                "folder": string("The library folder for a new Session. Default: none."),
             ],
             required: ["tab_id"], readOnly: false, destructive: false),
    ]

    static func tool(named name: String) -> Tool? { tools.first { $0.name == name } }

    static var listResult: JSONValue { ["tools": .array(tools.map(\.definition))] }

    /// What the server tells the client's model about working with Pharos.
    static let instructions = """
    Pharos is a SQL client for PostgreSQL and DuckDB. Its query tabs hold query cards: one SQL statement each, with a name, notes and the result of its last run. \
    You see only the open query tabs that the user explicitly shared with your app in Pharos's query editor bar. Start with list_tabs. If no tabs are listed, ask the user to click the AI Apps (MCP) button in a tab's editor toolbar and enable your app. \
    Use list_tables and describe_table to inspect tables and columns within a tab's allowed schema; when a tab is locked to a schema, SQL queries may access only that schema and direct reads of pg_catalog or information_schema are refused. \
    To query, call create_card (with tab_id), then run_card, then page through get_card_result. \
    Name each card: \(cardNameGuide) \
    Give each card notes: \(cardNotesGuide) \
    Use a {{name}} query variable for a value the user may want to change and run again, such as a date or an id. list_variables shows the ones available to a tab; reuse one before defining another. create_variable, update_variable and delete_variable each ask the user to confirm in Pharos, unless they let your app change variables without asking. If they decline, do not ask again unless they tell you to. \
    You see and can use only the variables the user shares with your app. A card that uses another {{name}} does not run for you, and what an earlier run of it sent and returned is withheld; the user shares a variable in Pharos's Variable Manager. \
    Everything you do appears in the user's Pharos window. A statement that does anything but read the database (it changes data, holds more than one statement, or reads or writes a file or another server) needs the user's permission in Pharos and their confirmation for each run. \
    Results are paged and long cells are cut short; prefer aggregates and LIMIT over reading many rows.
    """
}

/// A tool's arguments, read with the errors a model can act on.
struct MCPArguments {
    let values: [String: JSONValue]

    init(_ values: [String: JSONValue]) { self.values = values }

    /// A required, non-blank string.
    func string(_ key: String) throws -> String {
        guard let value = optionalString(key), !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw MCPToolError.invalidArgument("“\(key)” is required.")
        }
        return value
    }

    /// A string, nil when absent or null. A non-string throws.
    func optionalString(_ key: String) -> String? {
        values[key]?.stringValue
    }

    /// A list of strings. Anything else, or nothing, throws.
    func stringArray(_ key: String) throws -> [String] {
        let invalid = MCPToolError.invalidArgument("“\(key)” must be a list of strings.")
        guard let items = values[key]?.arrayValue else { throw invalid }
        return try items.map {
            guard let text = $0.stringValue else { throw invalid }
            return text
        }
    }

    func has(_ key: String) -> Bool {
        guard let v = values[key] else { return false }
        return !v.isNull
    }

    /// A whole number in `range`, `defaultValue` when absent.
    func int(_ key: String, default defaultValue: Int, range: ClosedRange<Int>) throws -> Int {
        guard let raw = values[key], !raw.isNull else { return defaultValue }
        guard let n = raw.intValue else { throw MCPToolError.invalidArgument("“\(key)” must be a whole number.") }
        guard range.contains(n) else {
            throw MCPToolError.invalidArgument("“\(key)” must be from \(range.lowerBound) to \(range.upperBound).")
        }
        return n
    }

    func bool(_ key: String, default defaultValue: Bool) throws -> Bool {
        guard let raw = values[key], !raw.isNull else { return defaultValue }
        guard let b = raw.boolValue else { throw MCPToolError.invalidArgument("“\(key)” must be true or false.") }
        return b
    }

    /// Names not in the tool's schema: a misspelt argument should not be
    /// silently ignored.
    func unknownKeys(for tool: MCPToolCatalog.Tool) -> [String] {
        values.keys.filter { tool.properties[$0] == nil }.sorted()
    }
}

/// A tool call that did not do what was asked. The message goes back to the
/// client's model as an `isError` result, so it says what to do instead.
enum MCPToolError: Error, Equatable {
    case invalidArgument(String)
    case notFound(String)
    case refused(String)
    case failed(String)

    var message: String {
        switch self {
        case let .invalidArgument(m), let .notFound(m), let .refused(m), let .failed(m): return m
        }
    }
}
