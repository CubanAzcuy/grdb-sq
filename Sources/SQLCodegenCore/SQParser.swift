import CSQLiteMetadata
import Foundation

// MARK: - Parsed model

/// A single top-level schema statement in a `.sq` file
/// (`CREATE TABLE`, `CREATE INDEX`, `CREATE VIEW`, `CREATE TRIGGER`,
/// `CREATE VIRTUAL TABLE`, `ALTER TABLE`).
public struct SQSchemaStatement: Sendable, Equatable {
    public let sql: String
    public let file: String
    public let line: Int

    public init(sql: String, file: String, line: Int) {
        self.sql = sql
        self.file = file
        self.line = line
    }
}

/// A named statement: a `name:` label followed by SQL terminated by `;`.
public struct SQNamedStatement: Sendable, Equatable {
    public let name: String
    public let sql: String
    public let file: String
    public let line: Int

    public init(name: String, sql: String, file: String, line: Int) {
        self.name = name
        self.sql = sql
        self.file = file
        self.line = line
    }
}

/// The parsed content of a `.sq` file.
public struct SQFile: Sendable, Equatable {
    /// Derived from the filename, e.g. `Media.sq` -> `Media`.
    public let moduleName: String
    public let schemaStatements: [SQSchemaStatement]
    public let namedStatements: [SQNamedStatement]

    public init(
        moduleName: String,
        schemaStatements: [SQSchemaStatement],
        namedStatements: [SQNamedStatement]
    ) {
        self.moduleName = moduleName
        self.schemaStatements = schemaStatements
        self.namedStatements = namedStatements
    }
}

/// A numbered `.sqm` migration file (`1.sqm`, `2.sqm`, ...).
public struct SQMigrationFile: Sendable, Equatable {
    public let version: Int
    public let name: String
    public let sql: String

    public init(version: Int, name: String, sql: String) {
        self.version = version
        self.name = name
        self.sql = sql
    }
}

/// Structured error carrying the exact `.sq` file and line number for
/// `file:line: error: ...` build diagnostics.
public enum SQLCodegenError: Error, Equatable, Sendable, CustomStringConvertible {
    case parseError(file: String, line: Int, message: String)
    case sqlError(file: String, line: Int, statement: String, message: String)
    case noSchema(files: [String])

    public var description: String {
        switch self {
        case let .parseError(file, line, message):
            return "\(file):\(line): error: \(message)"
        case let .sqlError(file, line, statement, message):
            let indented = statement
                .replacingOccurrences(of: "\n", with: "\n    ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return "\(file):\(line): error: \(message)\n    \(indented)"
        case let .noSchema(files):
            return "error: no schema statements found in \(files.joined(separator: ", "))"
        }
    }
}

// MARK: - Parser

/// Parses `.sq` and `.sqm` files into a structured model.
///
/// `.sq` files contain top-level schema statements (`CREATE TABLE`, ...) and
/// named statements introduced by an `identifier:` label. Parsing honors
/// `--` line comments, `/* ... */` block comments, single-quoted string
/// literals, and quoted identifiers, so a `;` or a `name:` inside a string
/// or comment never ends a statement or starts a new one.
public struct SQParser {
    public init() {}

    public func parseSQ(content: String, file: String) throws -> SQFile {
        var scanner = SQScanner(content: content, file: file)
        var schemaStatements: [SQSchemaStatement] = []
        var namedStatements: [SQNamedStatement] = []
        var seenNames: Set<String> = []

        while !scanner.isAtEnd {
            try scanner.skipWhitespaceAndComments()
            guard !scanner.isAtEnd else { break }

            if let label = scanner.peekNamedLabel() {
                let labelLine = scanner.line
                scanner.consumeLabel()
                let (sql, _) = try scanner.readStatementSQL(preserveLeadingComments: true)
                let trimmed = sql.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else {
                    throw SQLCodegenError.parseError(
                        file: file,
                        line: labelLine,
                        message: "named statement '\(label)' has no SQL")
                }
                guard seenNames.insert(label).inserted else {
                    throw SQLCodegenError.parseError(
                        file: file,
                        line: labelLine,
                        message: "duplicate named statement '\(label)'")
                }
                namedStatements.append(
                    SQNamedStatement(name: label, sql: sql, file: file, line: labelLine))
            } else {
                let (sql, line) = try scanner.readStatementSQL()
                try Self.requireSchemaStatement(sql, file: file, line: line)
                schemaStatements.append(SQSchemaStatement(sql: sql, file: file, line: line))
            }
        }

        return SQFile(
            moduleName: Self.moduleName(forFile: file),
            schemaStatements: schemaStatements,
            namedStatements: namedStatements)
    }

    public func parseSQM(content: String, file: String) throws -> SQMigrationFile {
        let stem = URL(fileURLWithPath: file).deletingPathExtension().lastPathComponent
        guard let version = Int(stem) else {
            throw SQLCodegenError.parseError(
                file: file,
                line: 1,
                message: "migration file name must be a plain number (e.g. '1.sqm'), got '\(stem)'")
        }
        let content = content.replacingOccurrences(of: "\r\n", with: "\n")

        var name: String? = nil
        for line in content.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { continue }
            if trimmed.hasPrefix("--") {
                let comment = trimmed.dropFirst(2).trimmingCharacters(in: .whitespaces)
                if name == nil && !comment.isEmpty { name = comment }
                continue
            }
            break
        }

        let sql = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sql.isEmpty else {
            throw SQLCodegenError.parseError(file: file, line: 1, message: "migration file is empty")
        }
        return SQMigrationFile(version: version, name: name ?? "\(version)", sql: sql)
    }

    // MARK: Helpers

    /// Derives a valid Swift identifier from a filename, e.g. `Media.sq` -> `Media`.
    public static func moduleName(forFile file: String) -> String {
        let stem = URL(fileURLWithPath: file).deletingPathExtension().lastPathComponent
        var sanitized = SQLiteValidator.sanitizeSwiftName(stem)
        if sanitized == "_" { sanitized = "Module" }
        return sanitized
    }

    /// Top-level statements must be `CREATE` or `ALTER`; everything else
    /// belongs in a named block.
    private static func requireSchemaStatement(_ sql: String, file: String, line: Int) throws {
        var rest = Substring(sql)
        while true {
            while let first = rest.first, first == " " || first == "\t" || first == "\r" || first == "\n" {
                rest = rest.dropFirst()
            }
            if rest.hasPrefix("--") {
                if let newline = rest.firstIndex(of: "\n") {
                    rest = rest[rest.index(after: newline)...]
                } else {
                    rest = ""
                }
            } else if rest.hasPrefix("/*") {
                if let end = rest.range(of: "*/") {
                    rest = rest[end.upperBound...]
                } else {
                    rest = ""
                }
            } else {
                break
            }
        }
        guard !rest.isEmpty else {
            throw SQLCodegenError.parseError(file: file, line: line, message: "empty statement")
        }
        let firstWord = rest
            .prefix(while: { $0.isLetter || $0.isNumber || $0 == "_" })
            .lowercased()
        guard firstWord == "create" || firstWord == "alter" else {
            throw SQLCodegenError.parseError(
                file: file,
                line: line,
                message: "top-level statements must be CREATE or ALTER; use a named block (name:) for other statements")
        }
    }
}

// MARK: - Scanner

/// Character-level scanner for `.sq` syntax.
struct SQScanner {
    let chars: [Character]
    let file: String
    var index: Int = 0
    var line: Int = 1

    init(content: String, file: String) {
        // "\r\n" is one Character, equal to neither: comments would swallow the file and lines go uncounted.
        self.chars = Array(content.replacingOccurrences(of: "\r\n", with: "\n"))
        self.file = file
    }

    var isAtEnd: Bool { index >= chars.count }

    var current: Character { chars[index] }

    func peek(_ offset: Int) -> Character? {
        let i = index + offset
        return i < chars.count ? chars[i] : nil
    }

    mutating func advance() {
        if chars[index] == "\n" { line += 1 }
        index += 1
    }

    static func isIdentifierStart(_ c: Character) -> Bool {
        c == "_" || c.isLetter
    }

    static func isIdentifierChar(_ c: Character) -> Bool {
        c == "_" || c.isLetter || c.isNumber
    }

    /// Skips whitespace, `--` line comments, and `/* ... */` block comments.
    mutating func skipWhitespaceAndComments() throws {
        while !isAtEnd {
            let c = current
            if c == " " || c == "\t" || c == "\r" || c == "\n" {
                advance()
            } else if c == "-" && peek(1) == "-" {
                while !isAtEnd && current != "\n" { advance() }
            } else if c == "/" && peek(1) == "*" {
                advance()
                advance()
                var closed = false
                while !isAtEnd {
                    if current == "*" && peek(1) == "/" {
                        advance()
                        advance()
                        closed = true
                        break
                    }
                    advance()
                }
                if !closed {
                    throw SQLCodegenError.parseError(file: file, line: line, message: "unterminated block comment")
                }
            } else {
                break
            }
        }
    }

    /// Returns the label name when the current position starts a named block:
    /// `identifier:` followed by nothing but whitespace/comments to end of line.
    func peekNamedLabel() -> String? {
        guard !isAtEnd, Self.isIdentifierStart(current) else { return nil }
        var nameEnd = index
        while nameEnd < chars.count && Self.isIdentifierChar(chars[nameEnd]) { nameEnd += 1 }
        guard nameEnd < chars.count, chars[nameEnd] == ":" else { return nil }
        let name = String(chars[index..<nameEnd])

        var i = nameEnd + 1
        while i < chars.count, chars[i] == " " || chars[i] == "\t" || chars[i] == "\r" { i += 1 }
        if i < chars.count && chars[i] == "-" && i + 1 < chars.count && chars[i + 1] == "-" {
            while i < chars.count && chars[i] != "\n" { i += 1 }
        }
        guard i >= chars.count || chars[i] == "\n" else { return nil }
        return name
    }

    mutating func consumeLabel() {
        while !isAtEnd && Self.isIdentifierChar(current) { advance() }
        if !isAtEnd && current == ":" { advance() }
    }

    /// Reads SQL up to the next top-level `;` (outside comments, string
    /// literals, and quoted identifiers) and returns it with the line number
    /// of its first non-comment character. The `;` itself is consumed.
    mutating func readStatementSQL(preserveLeadingComments: Bool = false) throws -> (sql: String, line: Int) {
        if preserveLeadingComments {
            while !isAtEnd && (current == " " || current == "\t" || current == "\r" || current == "\n") {
                advance()
            }
        } else {
            try skipWhitespaceAndComments()
        }
        guard !isAtEnd else {
            throw SQLCodegenError.parseError(file: file, line: line, message: "unterminated statement (missing ';')")
        }
        let startLine = line
        var sql = ""
        while !isAtEnd {
            let c = current
            if c == ";" {
                advance()
                // Inside a trigger's BEGIN … END it only ends a statement of the body; SQLite knows.
                if sqlite3_complete(sql + ";") != 0 { return (sql, startLine) }
                sql.append(";")
                continue
            }
            if c == "-" && peek(1) == "-" {
                while !isAtEnd && current != "\n" {
                    sql.append(current)
                    advance()
                }
                if !isAtEnd {
                    sql.append(current)
                    advance()
                }
            } else if c == "/" && peek(1) == "*" {
                sql.append("/")
                advance()
                sql.append("*")
                advance()
                while !isAtEnd {
                    if current == "*" && peek(1) == "/" {
                        sql.append("*")
                        advance()
                        sql.append("/")
                        advance()
                        break
                    }
                    sql.append(current)
                    advance()
                }
            } else if c == "'" || c == "\"" || c == "`" {
                sql.append(c)
                advance()
                while !isAtEnd {
                    let quote = current
                    sql.append(quote)
                    advance()
                    if quote == c {
                        if !isAtEnd && current == c {          // the quote may end the file
                            sql.append(current)
                            advance()
                        } else {
                            break
                        }
                    }
                }
            } else if c == "[" {
                sql.append(c)
                advance()
                while !isAtEnd && current != "]" {
                    sql.append(current)
                    advance()
                }
                if !isAtEnd {
                    sql.append("]")
                    advance()
                }
            } else {
                sql.append(c)
                advance()
            }
        }
        throw SQLCodegenError.parseError(file: file, line: startLine, message: "unterminated statement (missing ';')")
    }
}
