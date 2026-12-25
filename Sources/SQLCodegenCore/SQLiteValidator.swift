import CSQLiteMetadata
import Foundation

/// Validates `.sq` schema and named statements against a real in-memory
/// SQLite database on the host (via `CSQLiteMetadata` / host `libsqlite3`),
/// and extracts typed parameters and result columns for code generation.
///
/// Every SQL error is reported as `SQLCodegenError.sqlError` carrying the
/// exact `.sq` file and line number of the offending statement.
public struct SQLiteValidator {
    public init() {}

    // MARK: - Results

    /// A named statement prepared successfully against the loaded schema.
    public struct ValidatedStatement: Sendable, Equatable {
        public let statement: SQNamedStatement
        /// `true` for SELECT-like statements returning rows,
        /// `false` for write statements (INSERT / UPDATE / DELETE).
        public let isQuery: Bool
        public let parameters: [SqlParameter]
        public let columns: [SQLColumn]
    }

    /// A named bind parameter in first-appearance order.
    public struct SqlParameter: Sendable, Equatable {
        /// Parameter name without the `:` / `@` / `$` prefix.
        public let name: String
        public let swiftType: String
    }

    /// A result column of a validated query.
    public struct SQLColumn: Sendable, Equatable {
        /// Exact SQL column name as it appears in the result set
        /// (e.g. `is_favorite` or the full alias `itemCount: Int64`).
        public let name: String
        /// camelCase Swift property name (e.g. `isFavorite`).
        public let swiftName: String
        public let swiftType: String
    }

    // MARK: - Validation

    /// Loads `migrations` (in order) and `schema` into an in-memory SQLite
    /// database, then prepares every named statement and inspects its
    /// parameters and result columns.
    public func validate(
        schema: [SQSchemaStatement],
        named: [SQNamedStatement],
        migrations: [SQMigrationFile]
    ) throws -> [ValidatedStatement] {
        if schema.isEmpty && migrations.isEmpty {
            if !named.isEmpty {
                throw SQLCodegenError.noSchema(files: Array(Set(named.map(\.file))).sorted())
            }
            return []
        }

        var open: OpaquePointer? = nil
        guard sqlite3_open(":memory:", &open) == SQLITE_OK, let db = open else {
            let message = open.map { String(cString: sqlite3_errmsg($0)) } ?? "unknown error"
            sqlite3_close(open)
            throw SQLCodegenError.sqlError(
                file: "", line: 1, statement: "",
                message: "could not open in-memory SQLite database: \(message)")
        }
        defer { sqlite3_close(db) }

        if !migrations.isEmpty {
            // Migrations build the final schema; the `.sq` schema statements
            // re-declare the same objects, so "already exists" is expected.
            for migration in migrations {
                try exec(db, sql: migration.sql, file: "\(migration.version).sqm", line: 1)
            }
            for statement in schema {
                try exec(db, sql: statement.sql, file: statement.file, line: statement.line, ignoreAlreadyExists: true)
            }
        } else {
            for statement in schema {
                try exec(db, sql: statement.sql, file: statement.file, line: statement.line)
            }
        }

        return try named.map { try validateStatement(db, $0) }
    }

    // MARK: - Database helpers

    private func exec(
        _ db: OpaquePointer,
        sql: String,
        file: String,
        line: Int,
        ignoreAlreadyExists: Bool = false
    ) throws {
        var errorMessage: UnsafeMutablePointer<CChar>? = nil
        let rc = sqlite3_exec(db, sql, nil, nil, &errorMessage)
        if rc != SQLITE_OK {
            let message = errorMessage.map { String(cString: $0) } ?? "unknown error"
            if errorMessage != nil { sqlite3_free(errorMessage) }
            if ignoreAlreadyExists
                && (message.contains("already exists") || message.contains("duplicate column")) {
                return
            }
            throw SQLCodegenError.sqlError(file: file, line: line, statement: sql, message: message)
        }
    }

    private func validateStatement(_ db: OpaquePointer, _ statement: SQNamedStatement) throws -> ValidatedStatement {
        var compiled: OpaquePointer? = nil
        let rc = sqlite3_prepare_v2(db, statement.sql, -1, &compiled, nil)
        guard rc == SQLITE_OK, let handle = compiled else {
            let message = String(cString: sqlite3_errmsg(db))
            throw SQLCodegenError.sqlError(
                file: statement.file, line: statement.line, statement: statement.sql, message: message)
        }
        defer { sqlite3_finalize(handle) }

        let columnCount = sqlite3_column_count(handle)
        let parameters = try extractParameters(db, handle, statement)
        let columns = try extractColumns(db, handle, statement, columnCount: columnCount)
        return ValidatedStatement(
            statement: statement,
            isQuery: columnCount > 0,
            parameters: parameters,
            columns: columns)
    }

    private func extractParameters(
        _ db: OpaquePointer,
        _ handle: OpaquePointer,
        _ statement: SQNamedStatement
    ) throws -> [SqlParameter] {
        let count = sqlite3_bind_parameter_count(handle)
        guard count > 0 else { return [] }
        let annotations = Self.parameterAnnotations(in: statement.sql)
        var seen: Set<String> = []
        var parameters: [SqlParameter] = []
        for index in 1...count {
            guard let nameC = sqlite3_bind_parameter_name(handle, index), nameC.pointee != UInt8(ascii: "?") else {      // `?1` has a name
                throw SQLCodegenError.sqlError(
                    file: statement.file, line: statement.line, statement: statement.sql,
                    message: "unnamed parameter \(index) ('?') is not supported; use a named parameter like :param")
            }
            var name = String(cString: nameC)
            if name.hasPrefix(":") || name.hasPrefix("@") || name.hasPrefix("$") {
                name.removeFirst()
            }
            guard seen.insert(name).inserted else { continue }
            let inferred = inferParameterType(db, sql: statement.sql, param: name)
            let type = annotations[name] ?? inferred ?? "any DatabaseValueConvertible & Sendable"
            parameters.append(SqlParameter(name: name, swiftType: type))
        }
        return parameters
    }

    private func extractColumns(
        _ db: OpaquePointer,
        _ handle: OpaquePointer,
        _ statement: SQNamedStatement,
        columnCount: Int32
    ) throws -> [SQLColumn] {
        guard columnCount > 0 else { return [] }
        var columns: [SQLColumn] = []
        let missing = Self.missingRows(Self.tokenize(statement.sql))
        for index in 0..<columnCount {
            guard let nameC = sqlite3_column_name(handle, index) else {
                throw SQLCodegenError.sqlError(
                    file: statement.file, line: statement.line, statement: statement.sql,
                    message: "result column \(index) has no name")
            }
            let name = String(cString: nameC)
            let table = sqlite3_column_table_name(handle, index).map { String(cString: $0) }
            let origin = sqlite3_column_origin_name(handle, index).map { String(cString: $0) }
            let database = sqlite3_column_database_name(handle, index).map { String(cString: $0) }

            var swiftName: String? = nil
            var swiftType: String? = nil
            if let override = Self.typeOverride(in: name) {
                // `AS "alias: SwiftType"` inline override for computed columns.
                swiftName = override.name
                swiftType = override.type
            } else if let table, let origin, let database,
                      let metadata = columnMetadata(db, database: database, table: table, column: origin),
                      let mapped = Self.swiftType(forDeclaredType: metadata.declaredType) {
                // Real table column: declared affinity + NOT NULL / PRIMARY KEY.
                // Or a row that an outer join, a UNION or a subquery found nothing for.
                let isOptional = missing.mayMiss(table) || (metadata.notNull == 0
                    && !(metadata.primaryKey != 0 && mapped == "Int64"))
                swiftName = Self.camelCase(name)       // the alias, if it has one
                swiftType = isOptional ? mapped + "?" : mapped
            }
            if let swiftName, let swiftType {
                columns.append(SQLColumn(name: name, swiftName: swiftName, swiftType: swiftType))
            } else {
                columns.append(
                    SQLColumn(name: name, swiftName: Self.camelCase(name), swiftType: "DatabaseValue"))
            }
        }
        var seen: Set<String> = []
        if let twice = columns.first(where: { !seen.insert($0.swiftName).inserted }) {
            throw SQLCodegenError.sqlError(
                file: statement.file, line: statement.line, statement: statement.sql,
                message: "two result columns are called '\(twice.swiftName)'; give one another name with AS")
        }
        return columns
    }

    /// The tables a statement may find no row for: SQLite says where a column comes from, but not that the row may be missing.
    struct MissingRows: Equatable {
        /// Any table.
        var all = false
        /// Lowercased.
        var tables: Set<String> = []
        func mayMiss(_ table: String) -> Bool { all || tables.contains(table.lowercased()) }
    }

    static func missingRows(_ tokens: [String]) -> MissingRows {
        var missing = MissingRows()
        let words = tokens.map { $0.lowercased() }
        func word(_ i: Int) -> String { words.indices.contains(i) ? words[i] : "" }
        /// One for each open bracket: whether it is among the result columns of a SELECT.
        var amongColumns = [false]
        for (i, w) in words.enumerated() {
            switch w {
            case "(":
                // EXISTS and IN give a value of their own, never a row's.
                amongColumns.append(amongColumns.last! && word(i - 1) != "exists" && word(i - 1) != "in")
            case ")":
                if amongColumns.count > 1 { amongColumns.removeLast() }
            case "select":
                if amongColumns.last! { missing.all = true }      // a subquery in place of a value
                amongColumns[amongColumns.count - 1] = true
            case "from":
                amongColumns[amongColumns.count - 1] = false
            case "union":
                missing.all = true
            case "left", "right", "full":
                let join = word(i + 1) == "outer" ? i + 2 : i + 1
                guard word(join) == "join" else { continue }
                // Only the joined table's rows may be missing. A quoted name is no word here: then any may.
                let name = word(join + 1)
                if w == "left", tokens.indices.contains(join + 1), isWordToken(tokens[join + 1]),
                   !["on", "using", "as", "main", "temp"].contains(name) {
                    missing.tables.insert(name)
                } else {
                    missing.all = true
                }
            default: break
            }
        }
        return missing
    }

    private func columnMetadata(
        _ db: OpaquePointer,
        database: String,
        table: String,
        column: String
    ) -> (declaredType: String?, notNull: Int32, primaryKey: Int32)? {
        var dataType: UnsafePointer<CChar>? = nil
        var collSeq: UnsafePointer<CChar>? = nil
        var notNull: Int32 = 0
        var primaryKey: Int32 = 0
        var autoinc: Int32 = 0
        let rc = csqlite_table_column_metadata(
            db, database, table, column,
            &dataType, &collSeq, &notNull, &primaryKey, &autoinc)
        guard rc == SQLITE_OK else { return nil }
        return (dataType.map { String(cString: $0) }, notNull, primaryKey)
    }

    /// Infers a parameter's Swift type from column context
    /// (`col = :param` or `:param = col`, including `INSERT INTO t (col, ...)
    /// VALUES (:param, ...)`), falling back to `nil` for the default type.
    private func inferParameterType(_ db: OpaquePointer, sql: String, param: String) -> String? {
        let tokens = Self.tokenize(sql)
        let columns = Self.columnCandidates(tokens: tokens, param: param)
        guard !columns.isEmpty else { return nil }
        let tables = Self.tableCandidates(tokens)
        // What is written may be missing where the column allows it; what is compared with NULL finds nothing.
        let inserted = Set((Self.insertColumnParams(tokens) + Self.setColumnParams(tokens)).filter { $0.param == param }.map(\.column))
        for column in columns {
            for table in tables {
                if let metadata = columnMetadata(db, database: "main", table: table, column: column),
                   let mapped = Self.swiftType(forDeclaredType: metadata.declaredType) {
                    let mayBeNull = metadata.notNull == 0 && (metadata.primaryKey == 0 || mapped == "Int64")
                    return inserted.contains(column) && mayBeNull ? mapped + "?" : mapped
                }
            }
        }
        return nil
    }

    // MARK: - SQL tokenizing (quote/comment aware)

    private static func isParamToken(_ token: String) -> Bool {
        let first = token.first
        return first == ":" || first == "@" || first == "$"
    }

    private static func paramName(_ token: String) -> String {
        String(token.dropFirst())
    }

    /// The name a word or a quoted name stands for.
    private static func name(_ token: String) -> String? {
        if isWordToken(token) { return token }
        guard let first = token.first, first == "\"" || first == "`" || first == "[", token.count > 2 else { return nil }
        return String(token.dropFirst().dropLast())
    }

    private static func isWordToken(_ token: String) -> Bool {
        token.first.map { SQScanner.isIdentifierStart($0) } ?? false
    }

    /// Words, parameters and marks; a quoted name with its quotes, and `#` for a number or a text.
    static func tokenize(_ sql: String) -> [String] {
        var tokens: [String] = []
        let chars = Array(sql.replacingOccurrences(of: "\r\n", with: "\n"))
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if c == " " || c == "\t" || c == "\r" || c == "\n" {
                i += 1
            } else if c == "-" && i + 1 < chars.count && chars[i + 1] == "-" {
                while i < chars.count && chars[i] != "\n" { i += 1 }
            } else if c == "/" && i + 1 < chars.count && chars[i + 1] == "*" {
                i += 2
                while i + 1 < chars.count && !(chars[i] == "*" && chars[i + 1] == "/") { i += 1 }
                i += 2
            } else if c == "'" || c == "\"" || c == "`" {
                let start = i
                i += 1
                while i < chars.count {
                    if chars[i] == c {
                        if i + 1 < chars.count && chars[i + 1] == c {
                            i += 2
                            continue
                        }
                        i += 1
                        break
                    }
                    i += 1
                }
                tokens.append(c == "'" ? "#" : String(chars[start..<i]))
            } else if c == "[" {
                let start = i
                while i < chars.count && chars[i] != "]" { i += 1 }
                i = min(i + 1, chars.count)
                tokens.append(String(chars[start..<i]))
            } else if c.isNumber {
                while i < chars.count, SQScanner.isIdentifierChar(chars[i]) || chars[i] == "." { i += 1 }
                tokens.append("#")
            } else if c == ":" || c == "@" || c == "$",
                      i + 1 < chars.count, SQScanner.isIdentifierStart(chars[i + 1]) {
                var j = i + 1
                while j < chars.count && SQScanner.isIdentifierChar(chars[j]) { j += 1 }
                tokens.append(String(chars[i..<j]))
                i = j
            } else if SQScanner.isIdentifierStart(c) {
                var j = i
                while j < chars.count && SQScanner.isIdentifierChar(chars[j]) { j += 1 }
                tokens.append(String(chars[i..<j]))
                i = j
            } else if c == "(" || c == ")" || c == "," || c == ";" || c == "=" {
                tokens.append(String(c))
                i += 1
            } else {
                i += 1
            }
        }
        return tokens
    }

    /// `(column, param)` pairs from `column = :param` and `:param = column`.
    private static func equalityPairs(_ tokens: [String]) -> [(column: String, param: String)] {
        var result: [(column: String, param: String)] = []
        for index in 0..<tokens.count {
            guard index + 2 < tokens.count, tokens[index + 1] == "=" else { continue }
            let left = tokens[index]
            let right = tokens[index + 2]
            if isParamToken(left), let column = name(right) {
                result.append((column, paramName(left)))
            } else if isParamToken(right), let column = name(left) {
                result.append((column, paramName(right)))
            }
        }
        return result
    }

    /// `(column, param)` pairs from `INSERT INTO t (cols) VALUES (:params, ...), ...`, also after `INSERT OR REPLACE` and `REPLACE`.
    /// Only a value that is nothing but the parameter has the column's type.
    static func insertColumnParams(_ tokens: [String]) -> [(column: String, param: String)] {
        var result: [(column: String, param: String)] = []
        for into in tokens.indices where tokens[into].lowercased() == "into" {
            // The table's name, with its database's before it or not.
            guard let open = tokens[into...].prefix(4).firstIndex(of: "("), open > into + 1 else { continue }
            let (columns, afterColumns) = listItems(tokens, from: open)
            var cursor = afterColumns
            guard cursor < tokens.count, tokens[cursor].lowercased() == "values" else { continue }
            cursor += 1
            while cursor < tokens.count, tokens[cursor] == "(" {
                let (values, next) = listItems(tokens, from: cursor)
                for (column, value) in zip(columns, values) where value.count == 1 && isParamToken(value[0]) {
                    if let column = column.first.flatMap(name) { result.append((column, paramName(value[0]))) }
                }
                cursor = next
                guard cursor < tokens.count, tokens[cursor] == "," else { break }
                cursor += 1
            }
        }
        return result
    }

    /// `(column, param)` pairs from `SET column = :param`, of an UPDATE or an upsert, where the parameter is all of the value.
    static func setColumnParams(_ tokens: [String]) -> [(column: String, param: String)] {
        var result: [(column: String, param: String)] = [], assigning = false, depth = 0
        let ends = [",", "where", "from", "returning", ";"]
        for (i, token) in tokens.enumerated() {
            let word = token.lowercased()
            if token == "(" { depth += 1 } else if token == ")" { depth -= 1 }
            guard depth == 0 else { continue }
            if word == "set" { assigning = true } else if ["where", "from", "returning", ";"].contains(word) { assigning = false }
            guard assigning, i >= 3, isParamToken(token), tokens[i - 1] == "=",
                  tokens[i - 3] == "," || tokens[i - 3].lowercased() == "set",
                  i + 1 == tokens.count || ends.contains(tokens[i + 1].lowercased()),
                  let column = name(tokens[i - 2]) else { continue }
            result.append((column, paramName(token)))
        }
        return result
    }

    /// The tokens of each item of the bracketed list that opens at `open`, and what comes after the list.
    private static func listItems(_ tokens: [String], from open: Int) -> (items: [[String]], next: Int) {
        var items: [[String]] = [], item: [String] = [], depth = 0, i = open + 1
        while i < tokens.count {
            let token = tokens[i]
            i += 1
            if depth == 0, token == "," || token == ")" {
                items.append(item)
                item = []
                if token == ")" { break }
                continue
            }
            if token == "(" { depth += 1 } else if token == ")" { depth -= 1 }
            item.append(token)
        }
        return (items, i)
    }

    /// Tables referenced by `FROM` / `UPDATE` / `JOIN` / `INTO` / `DELETE`.
    private static func tableCandidates(_ tokens: [String]) -> [String] {
        let keywords: Set<String> = ["from", "update", "into", "join", "delete"]
        var result: [String] = []
        for index in 0..<tokens.count {
            guard keywords.contains(tokens[index].lowercased()), index + 1 < tokens.count else { continue }
            // The database's name may come first.
            let first = ["main", "temp"].contains(tokens[index + 1].lowercased()) && index + 2 < tokens.count ? index + 2 : index + 1
            if let next = name(tokens[first]), !result.contains(next) { result.append(next) }
        }
        return result
    }

    private static func columnCandidates(tokens: [String], param: String) -> [String] {
        var result: [String] = []
        for (column, name) in equalityPairs(tokens) where name == param {
            if !result.contains(column) { result.append(column) }
        }
        for (column, name) in insertColumnParams(tokens) where name == param {
            if !result.contains(column) { result.append(column) }
        }
        return result
    }

    // MARK: - Name & type mapping

    /// `snake_case` -> `camelCase` (e.g. `is_favorite` -> `isFavorite`).
    static func camelCase(_ sqlName: String) -> String {
        var name = sqlName
        if name.count > 1 && name.hasPrefix("\"") && name.hasSuffix("\"") {
            name = String(name.dropFirst().dropLast())
        }
        let words = name.split(separator: "_").map(String.init)
        guard !words.isEmpty else { return sanitizeSwiftName(name) }
        var result = ""
        for (offset, word) in words.enumerated() {
            if offset == 0 {
                result += word.first.map { String($0).lowercased() + word.dropFirst() } ?? word
            } else {
                result += word.first.map { String($0).uppercased() + word.dropFirst() } ?? word
            }
        }
        return sanitizeSwiftName(result)
    }

    static func sanitizeSwiftName(_ name: String) -> String {
        var sanitized = String(name.map { $0.isLetter || $0.isNumber || $0 == "_" ? $0 : "_" })
        if sanitized.isEmpty { sanitized = "_" }
        if sanitized.first?.isNumber == true { sanitized = "_" + sanitized }
        return sanitized
    }

    static func isSwiftKeyword(_ name: String) -> Bool {
        swiftKeywords.contains(name)
    }

    private static let swiftKeywords: Set<String> = [
        "associatedtype", "class", "deinit", "enum", "extension", "fileprivate", "func", "import",
        "init", "inout", "internal", "let", "open", "operator", "private", "precedencegroup",
        "protocol", "public", "rethrows", "static", "struct", "subscript", "typealias", "var",
        "break", "case", "catch", "continue", "default", "defer", "do", "else", "fallthrough",
        "for", "guard", "if", "in", "repeat", "return", "throw", "switch", "where", "while",
        "as", "false", "nil", "self", "super", "try", "true", "throws", "is", "some", "any",
        "await", "async", "each", "macro", "consume", "borrowing", "copy", "discard", "sending",
    ]

    /// Parses the `"alias: SwiftType"` column alias convention
    /// (e.g. `AS "itemCount: Int64"`, `AS "totalDurationMs: Int64?"`).
    static func typeOverride(in columnName: String) -> (name: String, type: String)? {
        guard let colon = columnName.firstIndex(of: ":") else { return nil }
        let rawName = String(columnName[..<colon]).trimmingCharacters(in: .whitespaces)
        let rawType = String(columnName[columnName.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
        guard isValidSwiftIdentifier(rawName), isValidSwiftType(rawType) else { return nil }
        return (rawName, rawType)
    }

    /// Parses explicit `-- :param: SwiftType` annotation comments.
    static func parameterAnnotations(in sql: String) -> [String: String] {
        var result: [String: String] = [:]
        for line in sql.split(separator: "\n", omittingEmptySubsequences: false) {
            var trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("--") else { continue }
            trimmed = String(trimmed.dropFirst(2)).trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix(":") else { continue }
            let body = trimmed.dropFirst()
            guard let second = body.firstIndex(of: ":") else { continue }
            let name = String(body[..<second]).trimmingCharacters(in: .whitespaces)
            let type = String(body[body.index(after: second)...]).trimmingCharacters(in: .whitespaces)
            if isValidSwiftIdentifier(name) && isValidSwiftType(type) {
                result[name] = type
            }
        }
        return result
    }

    static func isValidSwiftIdentifier(_ name: String) -> Bool {
        guard !name.isEmpty, let first = name.first, first.isLetter || first == "_" else { return false }
        return name.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" }
    }

    static func isValidSwiftType(_ type: String) -> Bool {
        guard !type.isEmpty, let first = type.first, first.isLetter || first == "_" || first == "[" else {
            return false
        }
        return type.allSatisfy { $0.isLetter || $0.isNumber || "_?.<>[],& ".contains($0) }
    }

    /// Declared SQLite affinity -> Swift type
    /// (`TEXT` -> `String`, `INT`/`INTEGER` -> `Int64`,
    /// `REAL`/`FLOAT`/`DOUBLE`/`NUMERIC` -> `Double`, `BLOB` -> `Data`, `BOOLEAN` -> `Bool`, `DATE`/`DATETIME` -> `Date`).
    static func swiftType(forDeclaredType declaredType: String?) -> String? {
        guard let declaredType, !declaredType.isEmpty else { return nil }
        let up = declaredType.uppercased()
        if up.contains("BOOL") { return "Bool" }          // also SQLDelight's `INTEGER AS Boolean`
        if up.contains("DATE") || up.contains("TIMESTAMP") { return "Date" }
        if up.contains("INT") { return "Int64" }
        if up.contains("CHAR") || up.contains("CLOB") || up.contains("TEXT") { return "String" }
        if up.contains("BLOB") { return "Data" }
        if up.contains("REAL") || up.contains("FLOA") || up.contains("DOUB") || up.contains("NUMERIC") || up.contains("DECIMAL") { return "Double" }
        return nil
    }
}
