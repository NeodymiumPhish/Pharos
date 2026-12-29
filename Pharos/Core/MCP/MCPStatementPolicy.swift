import Foundation

/// Whether a statement an AI app asked to run is a plain read of the
/// database. One that is runs without asking the user; anything else needs
/// "AI apps that can change data" (Settings ▸ Security & Privacy) and, unless
/// the user also chose "without asking", their confirmation of each run.
///
/// This is an ALLOWLIST: the statement must be one statement, start with a
/// word that reads (SELECT, WITH, …), and hold nothing known to write or to
/// reach outside the database. `DestructiveSQLScanner`'s seven keywords are
/// right for the user's own mis-click and wrong for an app: `DO $$ … $$`,
/// `CREATE TABLE … AS`, `COPY … TO`, `CALL`, `ATTACH` and DuckDB's
/// `read_text('/Users/…')` hold none of them.
///
/// Text is still only text: a function can write whatever it is called. So
/// a run that passes here is sent GUARDED (`SessionRunBody.guarded`), and the
/// core holds it to a read: PostgreSQL in a read-only transaction, DuckDB by
/// checking the parsed statement for files and addresses
/// (`pharos-core/src/db/duckdb/guard.rs`). What the core refuses comes back
/// starting with `guardRefusal`.
///
/// Foundation and `SQLLexer` only (scripts/test-mcp-statement-policy.sh).
enum MCPStatementPolicy {

    /// The first sentence of the core's refusal of a guarded run
    /// (`GUARD_REFUSAL` in tab_session.rs, `REFUSAL` in duckdb/guard.rs).
    static let guardRefusal = "Pharos runs a statement for an AI app without asking the user only when it reads the database and nothing else."

    /// The first sentence of every schema-restriction refusal (matched by
    /// `ContentViewController` so schema violations are never retried behind a
    /// confirmation sheet).
    static let schemaRefusal = "Pharos restricts this tab to a single schema."

    /// What the confirmation says of a statement the core refused: the text
    /// held nothing this file knows, so there is no word to name.
    static let unnamedReason = "more than a read of the database"

    /// The words a read starts with, on every engine.
    private static let heads: Set<String> = ["SELECT", "WITH", "VALUES", "TABLE", "EXPLAIN", "SHOW"]
    /// DuckDB's own: FROM-first queries, DESCRIBE, SUMMARIZE.
    private static let duckDBHeads: Set<String> = ["FROM", "DESCRIBE", "DESC", "SUMMARIZE"]

    /// Words that make a statement write wherever they stand: a
    /// data-modifying CTE, `SELECT … INTO`, `FOR UPDATE`, and what
    /// `EXPLAIN ANALYZE` can run.
    private static let writingWords: Set<String> = [
        "DROP", "DELETE", "TRUNCATE", "UPDATE", "ALTER", "INSERT", "GRANT",
        "MERGE", "INTO", "CREATE", "EXECUTE", "REFRESH", "DECLARE", "REVOKE",
    ]

    /// PostgreSQL functions a read-only transaction does not stop: they
    /// reach the server's files, other sessions, other servers, or change
    /// what outlives the transaction.
    private static let postgresFunctions: Set<String> = [
        "pg_terminate_backend", "pg_cancel_backend", "pg_reload_conf", "pg_rotate_logfile", "pg_switch_wal",
        "pg_promote", "pg_read_file", "pg_read_binary_file", "pg_stat_file", "set_config", "setval", "nextval",
        "pg_notify", "pg_logical_emit_message",
    ]
    private static let postgresFunctionPrefixes = [
        "pg_ls_", "lo_", "dblink", "pg_advisory_", "pg_replication_", "pg_create_", "pg_drop_", "pg_backup_",
        "pg_wal_replay_", "pg_file_", "query_to_xml", "cursor_to_xml",
    ]

    /// DuckDB functions that read files, addresses or other databases. The
    /// core's check of the parsed statement is the one that decides; these
    /// let the user be asked instead of the app being refused.
    private static let duckDBFunctions: Set<String> = [
        "glob", "sniff_csv", "st_read", "query", "query_table", "nextval", "getenv", "duckdb_secrets", "which_secret",
        "export_database", "import_database", "load_aws_credentials",
    ]
    private static let duckDBFunctionPrefixes = [
        "read_", "parquet_", "sqlite_", "postgres_", "mysql_", "iceberg_", "delta_", "http_",
    ]

    private enum Token: Equatable {
        case word(String)        // upper-cased
        case punctuation(unichar)
        case string
        case quoted(String)      // a "quoted identifier", without the quotes
    }

    /// First words that reach outside the database or change how the engine
    /// behaves: files (`COPY`, `EXPORT`, `IMPORT`), other databases
    /// (`ATTACH`), code (`INSTALL`, `LOAD`), settings (`SET`, `PRAGMA`).
    private static let outsideHeads: Set<String> = [
        "COPY", "ATTACH", "DETACH", "INSTALL", "LOAD", "EXPORT", "IMPORT", "SET", "RESET", "PRAGMA", "USE",
    ]

    /// Outside-reaching keywords that are unsafe even inside `EXPLAIN (ANALYZE)`
    /// or a CTE rather than only as the first word of a statement.
    private static let outsideKeywordsAnywhere: Set<String> = [
        "COPY", "ATTACH", "DETACH", "INSTALL", "LOAD", "EXPORT", "IMPORT",
    ]

    /// Guarded functions that write to the database and reach nowhere else.
    private static let writingFunctions: Set<String> = ["nextval", "setval"]

    /// What `finding(in:duckDB:)` found.
    struct Finding: Equatable {
        /// Why the statement is not a plain read, for the refusal and the
        /// confirmation: keywords in capitals, functions as `name()`, in
        /// first-seen order. Empty when it is one.
        var reasons: [String] = []
        /// Those of `reasons` that reach outside the database: a file,
        /// another server or database, the engine's settings. The user is
        /// asked about these even for an app that changes data without
        /// asking; that choice is for changes to the database.
        var outside: [String] = []
    }

    /// `finding(in:duckDB:).reasons`.
    static func reasons(in sql: String, duckDB: Bool) -> [String] {
        finding(in: sql, duckDB: duckDB).reasons
    }

    static func finding(in sql: String, duckDB: Bool) -> Finding {
        var found = Finding()
        func add(_ reason: String, outside: Bool = false) {
            if !found.reasons.contains(reason) { found.reasons.append(reason) }
            if outside, !found.outside.contains(reason) { found.outside.append(reason) }
        }
        func addFunction(_ name: String) {
            add("\(name)()", outside: !writingFunctions.contains(name))
        }

        let statements = tokens(of: sql).split(separator: .punctuation(0x3B), omittingEmptySubsequences: true)
        if statements.count > 1 { add("more than one statement") }

        for statement in statements {
            let tokens = Array(statement)
            switch tokens.first {
            case let .word(word):
                if !(heads.contains(word) || (duckDB && duckDBHeads.contains(word))) {
                    add(word, outside: outsideHeads.contains(word))
                }
            case .punctuation(0x28):   // "(": a parenthesised SELECT
                break
            default:
                add("a statement that does not start with a word")
            }

            for (i, token) in tokens.enumerated() {
                let next = i + 1 < tokens.count ? tokens[i + 1] : nil
                switch token {
                case let .word(word):
                    if writingWords.contains(word) { add(word) }
                    if outsideKeywordsAnywhere.contains(word) { add(word, outside: true) }
                    // U&"…" and U&'…' spell a name in escapes this cannot read.
                    if word == "U", next == .punctuation(0x26), i + 2 < tokens.count {
                        switch tokens[i + 2] {
                        case .string, .quoted: add("a Unicode-escaped name", outside: true)
                        case .word, .punctuation: break
                        }
                    }
                    if next == .punctuation(0x28), isGuardedFunction(word.lowercased(), duckDB: duckDB) {
                        addFunction(word.lowercased())
                    }
                    if duckDB, ["FROM", "JOIN", "DESCRIBE", "DESC", "SUMMARIZE", "TABLE"].contains(word) {
                        // `FROM 'x.csv'`, `FROM "/tmp/x.parquet"`, `DESCRIBE TABLE '/path'`: DuckDB reads a file.
                        if next == .string { add("a file or address read as a table", outside: true) }
                        if case let .quoted(name)? = next, name.contains(where: { "./:\\*".contains($0) }) {
                            add("a file or address read as a table", outside: true)
                        }
                    }
                case let .quoted(name):
                    if next == .punctuation(0x28), isGuardedFunction(name.lowercased(), duckDB: duckDB) {
                        addFunction(name.lowercased())
                    }
                case .punctuation, .string:
                    break
                }
            }
        }
        return found
    }

    private static func isGuardedFunction(_ name: String, duckDB: Bool) -> Bool {
        if duckDB {
            return duckDBFunctions.contains(name) || duckDBFunctionPrefixes.contains(where: name.hasPrefix)
        }
        return postgresFunctions.contains(name) || postgresFunctionPrefixes.contains(where: name.hasPrefix)
    }

    /// `sql` as words, punctuation, strings and quoted identifiers, by the
    /// shared lexer's state map: a comment is nothing, a string (dollar-quoted
    /// too) is one token whatever it holds.
    private static func tokens(of sql: String) -> [Token] {
        let chars = Array(sql.utf16)
        let states = SQLLexer.buildStateMap(chars: chars, length: chars.count)
        var tokens: [Token] = []
        var word = ""
        var quoted: [unichar]?
        var inString = false

        func flushWord() {
            if !word.isEmpty { tokens.append(.word(word.uppercased())) }
            word = ""
        }
        func flushQuoted() {
            guard let units = quoted else { return }
            // The state map marks both quotes as part of the identifier.
            var name = String(utf16CodeUnits: units, count: units.count)
            if name.hasPrefix("\"") { name.removeFirst() }
            if name.hasSuffix("\"") { name.removeLast() }
            tokens.append(.quoted(name.replacingOccurrences(of: "\"\"", with: "\"", options: .literal)))
            quoted = nil
        }

        for (i, ch) in chars.enumerated() {
            switch states[i] {
            case .normal:
                flushQuoted()
                inString = false
                if isWordChar(ch) {
                    word.append(Character(Unicode.Scalar(ch) ?? " "))
                } else {
                    flushWord()
                    if !isSpace(ch) { tokens.append(.punctuation(ch)) }
                }
            case .doubleQuote:
                flushWord()
                inString = false
                quoted = (quoted ?? []) + [ch]
            case .singleQuote, .dollarQuote:
                flushWord()
                flushQuoted()
                if !inString { tokens.append(.string) }
                inString = true
            case .lineComment, .blockComment:
                flushWord()
                flushQuoted()
                inString = false
            }
        }
        flushWord()
        flushQuoted()
        return tokens
    }

    /// A character of an unquoted name. Anything outside ASCII counts: a
    /// keyword must not be cut out of `é_delete` and left standing.
    private static func isWordChar(_ ch: unichar) -> Bool {
        (ch >= 0x30 && ch <= 0x39) || (ch >= 0x41 && ch <= 0x5A) || (ch >= 0x61 && ch <= 0x7A)
            || ch == 0x5F || ch == 0x24 || ch >= 0x80
    }

    private static func isSpace(_ ch: unichar) -> Bool {
        ch == 0x20 || ch == 0x09 || ch == 0x0A || ch == 0x0D || ch == 0x0C || ch == 0x0B
    }

    // MARK: - Schema restriction

    /// Catalog-wide DuckDB functions that expose objects outside the allowed schema.
    private static let duckDBCatalogFunctions: Set<String> = [
        "duckdb_tables", "duckdb_views", "duckdb_schemas", "duckdb_columns",
        "duckdb_databases", "duckdb_constraints", "duckdb_indexes", "duckdb_sequences",
        "duckdb_types", "duckdb_functions", "pragma_database_list", "pragma_show_tables",
        "show_tables", "show_tables_expanded",
    ]

    /// PostgreSQL metadata/path helpers that reveal definitions or file paths
    /// of objects outside the allowed schema.
    private static let pgCrossSchemaFunctions: Set<String> = [
        "pg_get_viewdef", "pg_get_functiondef", "pg_get_indexdef", "pg_get_constraintdef",
        "pg_get_triggerdef", "pg_get_ruledef", "pg_get_partkeydef", "pg_relation_filepath",
    ]

    /// Functions whose `FROM` keyword introduces an argument, not a table list.
    private static let fromArgumentFunctions: Set<String> = [
        "EXTRACT", "SUBSTRING", "TRIM", "OVERLAY", "POSITION", "BTRIM", "LTRIM", "RTRIM",
    ]

    private static let fromListTerminators: Set<String> = [
        "WHERE", "GROUP", "ORDER", "HAVING", "LIMIT", "OFFSET", "UNION", "INTERSECT",
        "EXCEPT", "WINDOW", "FETCH", "FOR", "SET", "VALUES", "SELECT", "RETURNING",
        "ON", "QUALIFY", "CONNECT", "START",
    ]

    private static let tableKeywords: Set<String> = [
        "JOIN", "INTO", "UPDATE", "TABLE", "TRUNCATE", "DESCRIBE", "DESC",
        "SUMMARIZE", "COPY", "REFERENCES", "VIEW", "SEQUENCE", "INDEX", "TRIGGER",
    ]

    /// Checks whether `sql` attempts to access another schema, catalog,
    /// `search_path`, or system catalog when the tab is locked to `allowedSchema`.
    /// Returns nil when permitted, or a user/agent-facing refusal starting with
    /// `schemaRefusal`.
    static func schemaViolation(in sql: String, allowedSchema: String, duckDB: Bool) -> String? {
        let (allowedCatalog, allowedSchemaName): (String?, String) = {
            if duckDB, let dot = allowedSchema.firstIndex(of: ".") {
                let cat = String(allowedSchema[..<dot])
                let sch = String(allowedSchema[allowedSchema.index(after: dot)...])
                return (cat.isEmpty ? nil : cat, sch)
            }
            return (nil, allowedSchema)
        }()

        func matches(_ token: Token, expected: String) -> Bool {
            switch token {
            case let .word(w):
                return w.caseInsensitiveCompare(expected) == .orderedSame
            case let .quoted(q):
                return duckDB ? q.caseInsensitiveCompare(expected) == .orderedSame : q == expected
            case .punctuation, .string:
                return false
            }
        }

        func rawName(_ token: Token) -> String? {
            switch token {
            case let .word(w): return w.lowercased()
            case let .quoted(q): return q
            case .punctuation, .string: return nil
            }
        }

        func refusal(_ why: String) -> String {
            "\(schemaRefusal) \(why) This tab is locked to schema “\(allowedSchema)”."
        }

        func checkQualifierChain(_ chain: [Token]) -> String? {
            if chain.count == 2 {
                let schToken = chain[0]
                if !matches(schToken, expected: allowedSchemaName) {
                    let sch = rawName(schToken) ?? "unknown"
                    if sch.caseInsensitiveCompare("pg_catalog") == .orderedSame
                        || sch.caseInsensitiveCompare("information_schema") == .orderedSame {
                        return refusal("Direct queries against “\(sch)” are blocked; use list_tables and describe_table instead.")
                    }
                    return refusal("Cannot access schema “\(sch)”.")
                }
            } else if chain.count >= 3 {
                let catToken = chain[0]
                let schToken = chain[1]
                if let allowedCatalog {
                    if !matches(catToken, expected: allowedCatalog) || !matches(schToken, expected: allowedSchemaName) {
                        return refusal("Cannot access “\(rawName(catToken) ?? "").\(rawName(schToken) ?? "")”.")
                    }
                } else {
                    return refusal("Cross-database references (“\(rawName(catToken) ?? "")”) are not allowed.")
                }
            }
            return nil
        }

        let statements = tokens(of: sql).split(separator: .punctuation(0x3B), omittingEmptySubsequences: true)
        for statementSlice in statements {
            let toks = Array(statementSlice)
            guard !toks.isEmpty else { continue }

            // Block SET/RESET search_path or schema, USE, ATTACH/DETACH, and schema DDL.
            if case let .word(head) = toks[0] {
                if head == "USE" {
                    return refusal("USE statements cannot change the active schema.")
                }
                if head == "SET" || head == "RESET" {
                    let touchesPath = toks.contains {
                        if case let .word(w) = $0 { return w == "SEARCH_PATH" || w == "SCHEMA" }
                        if case let .quoted(q) = $0 { return q.caseInsensitiveCompare("search_path") == .orderedSame }
                        return false
                    }
                    if touchesPath {
                        return refusal("Changing search_path or schema is not allowed.")
                    }
                }
                if ["CREATE", "ALTER", "DROP"].contains(head), toks.count > 1,
                   case let .word(obj) = toks[1], obj == "SCHEMA" || obj == "DATABASE" {
                    return refusal("Schema and database DDL statements are not allowed.")
                }
                if head == "SHOW", toks.count >= 2, case let .word(second) = toks[1] {
                    if second == "DATABASES" || second == "ALL" {
                        return refusal("Catalog-wide SHOW statements are blocked; use list_tables instead.")
                    }
                }
            }

            // Track paren depth + whether the current paren belongs to EXTRACT/TRIM/SUBSTRING.
            var parenStack: [Bool] = [] // true if inside a fromArgumentFunction call
            var expectTable = false
            var inFromList = false
            var i = 0

            while i < toks.count {
                let tok = toks[i]
                let next = i + 1 < toks.count ? toks[i + 1] : nil

                // Check schema-qualified function calls anywhere: a.b( or a.b.c(
                if (rawName(tok) != nil), next == .punctuation(0x2E) {
                    var chain = [tok]
                    var j = i + 1
                    while j + 1 < toks.count, toks[j] == .punctuation(0x2E), rawName(toks[j + 1]) != nil {
                        chain.append(toks[j + 1])
                        j += 2
                    }
                    let afterChain = j < toks.count ? toks[j] : nil
                    if chain.count >= 2 && afterChain == .punctuation(0x28) {
                        if let msg = checkQualifierChain(chain) { return msg }
                    }
                }

                // Block set_config(), cross-schema PG helpers, and DuckDB catalog functions anywhere.
                if case let .word(w) = tok, next == .punctuation(0x28) {
                    let lower = w.lowercased()
                    if lower == "set_config" {
                        return refusal("set_config() is not allowed when restricted to a schema.")
                    }
                    if pgCrossSchemaFunctions.contains(lower) {
                        return refusal("Function \(lower)() can expose objects outside this schema.")
                    }
                    if duckDB && duckDBCatalogFunctions.contains(lower) {
                        return refusal("Catalog function \(lower)() is blocked; use list_tables and describe_table instead.")
                    }
                }
                if case let .quoted(q) = tok, next == .punctuation(0x28) {
                    let lower = q.lowercased()
                    if lower == "set_config" {
                        return refusal("set_config() is not allowed when restricted to a schema.")
                    }
                    if pgCrossSchemaFunctions.contains(lower) {
                        return refusal("Function \(lower)() can expose objects outside this schema.")
                    }
                    if duckDB && duckDBCatalogFunctions.contains(lower) {
                        return refusal("Catalog function \(lower)() is blocked; use list_tables and describe_table instead.")
                    }
                }

                switch tok {
                case .punctuation(0x28): // '('
                    let prevIsFromArg = i > 0 && {
                        if case let .word(pw) = toks[i - 1] { return fromArgumentFunctions.contains(pw) }
                        return false
                    }()
                    parenStack.append(prevIsFromArg)
                    expectTable = false
                    inFromList = false

                case .punctuation(0x29): // ')'
                    _ = parenStack.popLast()
                    expectTable = false
                    inFromList = false

                case .punctuation(0x2C): // ','
                    if inFromList { expectTable = true }

                case let .word(w):
                    if w == "FROM" {
                        let insideFromArgFn = parenStack.last == true
                        if !insideFromArgFn {
                            expectTable = true
                            inFromList = true
                        }
                    } else if tableKeywords.contains(w) {
                        expectTable = true
                        if w == "JOIN" { inFromList = true }
                    } else if w == "DELETE" {
                        // DELETE tbl or DELETE FROM tbl
                        if next != .word("FROM") {
                            expectTable = true
                        }
                    } else if expectTable && ["ONLY", "LATERAL", "IF", "NOT", "EXISTS", "CONCURRENTLY"].contains(w) {
                        // Keep expectTable true across table-clause modifiers
                    } else if w == "USING" {
                        // JOIN t USING (col) is a column list; MERGE/DELETE ... USING s is a table reference.
                        if next == .punctuation(0x28) {
                            expectTable = false
                            inFromList = false
                        } else {
                            expectTable = true
                            inFromList = true
                        }
                    } else if inFromList && fromListTerminators.contains(w) {
                        expectTable = false
                        inFromList = false
                    } else if expectTable {
                        // Read identifier chain starting at `i`
                        var chain = [tok]
                        var j = i + 1
                        while j + 1 < toks.count, toks[j] == .punctuation(0x2E), rawName(toks[j + 1]) != nil {
                            chain.append(toks[j + 1])
                            j += 2
                        }
                        if chain.count >= 2 {
                            if let msg = checkQualifierChain(chain) { return msg }
                        }
                        expectTable = false
                        i = j
                        continue
                    }

                case .quoted:
                    if expectTable {
                        var chain = [tok]
                        var j = i + 1
                        while j + 1 < toks.count, toks[j] == .punctuation(0x2E), rawName(toks[j + 1]) != nil {
                            chain.append(toks[j + 1])
                            j += 2
                        }
                        if chain.count >= 2 {
                            if let msg = checkQualifierChain(chain) { return msg }
                        }
                        expectTable = false
                        i = j
                        continue
                    }

                case .string, .punctuation:
                    if expectTable && tok != .punctuation(0x2E) {
                        expectTable = false
                    }
                }

                i += 1
            }
        }
        return nil
    }
}
