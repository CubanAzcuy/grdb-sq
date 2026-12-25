import XCTest
@testable import SQLCodegenCore

final class SQLCodegenTests: XCTestCase {
    // The exact `Media.sq` example from the engineering spec (Section 3.1).
    private static let mediaSQ = """
    -- Media.sq
    CREATE TABLE media_item (
        id TEXT PRIMARY KEY NOT NULL,
        title TEXT NOT NULL,
        section TEXT NOT NULL,
        duration_ms INTEGER NOT NULL,
        is_favorite INTEGER NOT NULL DEFAULT 0,
        updated_at INTEGER NOT NULL
    );

    CREATE INDEX idx_media_section_updated ON media_item(section, updated_at DESC);

    search:
    SELECT id, title, section, duration_ms, is_favorite
    FROM media_item
    WHERE section = :section
      AND (:text = '' OR title LIKE '%' || :text || '%')
    ORDER BY updated_at DESC;

    sectionStats:
    SELECT
        section,
        COUNT(*) AS "itemCount: Int64",
        SUM(duration_ms) AS "totalDurationMs: Int64?"
    FROM media_item
    GROUP BY section;

    toggleFavorite:
    UPDATE media_item
    SET is_favorite = CASE WHEN is_favorite = 0 THEN 1 ELSE 0 END
    WHERE id = :id;
    """

    private static let migrationOneSQM = """
    -- create media tables
    CREATE TABLE media_item (
        id TEXT PRIMARY KEY NOT NULL,
        title TEXT NOT NULL,
        section TEXT NOT NULL,
        duration_ms INTEGER NOT NULL,
        is_favorite INTEGER NOT NULL,
        updated_at INTEGER NOT NULL
    );
    """

    private func line(ofPrefix prefix: String) -> Int {
        let lines = Self.mediaSQ.components(separatedBy: "\n")
        guard let index = lines.firstIndex(where: { $0.hasPrefix(prefix) }) else {
            return 0
        }
        return index + 1
    }

    private func parseMediaSQ(file: String = "Media.sq") throws -> SQFile {
        try SQParser().parseSQ(content: Self.mediaSQ, file: file)
    }

    private func validateMediaSQ() throws -> [SQLiteValidator.ValidatedStatement] {
        let file = try parseMediaSQ()
        return try SQLiteValidator().validate(
            schema: file.schemaStatements,
            named: file.namedStatements,
            migrations: [])
    }

    // MARK: - Parsing

    func testParseMediaSQ() throws {
        let file = try parseMediaSQ()
        XCTAssertEqual(file.moduleName, "Media")
        XCTAssertEqual(file.schemaStatements.count, 2)
        XCTAssertTrue(file.schemaStatements[0].sql.contains("CREATE TABLE media_item"))
        XCTAssertTrue(file.schemaStatements[1].sql.contains("CREATE INDEX idx_media_section_updated"))
        XCTAssertEqual(file.schemaStatements[0].line, line(ofPrefix: "CREATE TABLE"))
        XCTAssertEqual(file.schemaStatements[1].line, line(ofPrefix: "CREATE INDEX"))
        XCTAssertEqual(file.namedStatements.map(\.name), ["search", "sectionStats", "toggleFavorite"])
        XCTAssertEqual(file.namedStatements[0].line, line(ofPrefix: "search:"))
        XCTAssertEqual(file.namedStatements[1].line, line(ofPrefix: "sectionStats:"))
        XCTAssertEqual(file.namedStatements[2].line, line(ofPrefix: "toggleFavorite:"))
        XCTAssertTrue(file.namedStatements[0].sql.contains("WHERE section = :section"))
        XCTAssertTrue(file.namedStatements[1].sql.contains("COUNT(*) AS \"itemCount: Int64\""))
        XCTAssertTrue(file.namedStatements[1].sql.contains("SUM(duration_ms) AS \"totalDurationMs: Int64?\""))
        XCTAssertTrue(file.namedStatements[2].sql.contains("SET is_favorite = CASE"))
    }

    func testModuleNameSanitizesFilenames() {
        XCTAssertEqual(SQParser.moduleName(forFile: "/a/b/Media.sq"), "Media")
        XCTAssertEqual(SQParser.moduleName(forFile: "Media.sql"), "Media")
        XCTAssertEqual(SQParser.moduleName(forFile: "1.sq"), "_1")
        XCTAssertEqual(SQParser.moduleName(forFile: "media item.sq"), "media_item")
    }

    func testParseSQM() throws {
        let migration = try SQParser().parseSQM(content: Self.migrationOneSQM, file: "1.sqm")
        XCTAssertEqual(migration.version, 1)
        XCTAssertEqual(migration.name, "create media tables")
        XCTAssertTrue(migration.sql.contains("CREATE TABLE media_item"))
    }

    func testParseSQMRejectsNonNumericName() {
        XCTAssertThrowsError(try SQParser().parseSQM(content: "SELECT 1;", file: "baseline.sqm")) { error in
            guard case let SQLCodegenError.parseError(file, line, message) = error else {
                return XCTFail("expected parseError")
            }
            XCTAssertEqual(file, "baseline.sqm")
            XCTAssertEqual(line, 1)
            XCTAssertTrue(message.contains("plain number"))
        }
    }

    // MARK: - Validation

    func testValidateSearchQuery() throws {
        let validated = try validateMediaSQ()
        let search = try XCTUnwrap(validated.first { $0.statement.name == "search" })
        XCTAssertTrue(search.isQuery)

        // Parameters in order of first appearance, with inferred types.
        XCTAssertEqual(search.parameters.map(\.name), ["section", "text"])
        XCTAssertEqual(search.parameters.first { $0.name == "section" }?.swiftType, "String")
        // `:text` is only compared against a literal, so it keeps the default type.
        XCTAssertEqual(
            search.parameters.first { $0.name == "text" }?.swiftType,
            "any DatabaseValueConvertible & Sendable")

        // Result columns: exact SQL names, camelCase Swift names, affinity types.
        XCTAssertEqual(search.columns.map(\.name), ["id", "title", "section", "duration_ms", "is_favorite"])
        XCTAssertEqual(search.columns.map(\.swiftName), ["id", "title", "section", "durationMs", "isFavorite"])
        XCTAssertEqual(search.columns.map(\.swiftType), ["String", "String", "String", "Int64", "Int64"])
    }

    func testValidateSectionStatsQuery() throws {
        let validated = try validateMediaSQ()
        let stats = try XCTUnwrap(validated.first { $0.statement.name == "sectionStats" })
        XCTAssertTrue(stats.isQuery)
        XCTAssertTrue(stats.parameters.isEmpty)
        XCTAssertEqual(
            stats.columns.map(\.name),
            ["section", "itemCount: Int64", "totalDurationMs: Int64?"])
        XCTAssertEqual(stats.columns.map(\.swiftName), ["section", "itemCount", "totalDurationMs"])
        XCTAssertEqual(stats.columns.map(\.swiftType), ["String", "Int64", "Int64?"])
    }

    func testValidateWriteStatement() throws {
        let validated = try validateMediaSQ()
        let toggle = try XCTUnwrap(validated.first { $0.statement.name == "toggleFavorite" })
        XCTAssertFalse(toggle.isQuery)
        XCTAssertTrue(toggle.columns.isEmpty)
        XCTAssertEqual(toggle.parameters.map(\.name), ["id"])
        XCTAssertEqual(toggle.parameters.first?.swiftType, "String")
    }

    func testParameterTypeAnnotation() throws {
        let sql = """
        CREATE TABLE t (
            id TEXT PRIMARY KEY NOT NULL,
            count INTEGER NOT NULL
        );
        lookup:
        -- :limit: Int64
        SELECT id FROM t WHERE id = :id LIMIT :limit;
        """
        let file = try SQParser().parseSQ(content: sql, file: "T.sq")
        let validated = try SQLiteValidator().validate(
            schema: file.schemaStatements,
            named: file.namedStatements,
            migrations: [])
        let lookup = try XCTUnwrap(validated.first)
        XCTAssertEqual(lookup.parameters.first { $0.name == "limit" }?.swiftType, "Int64")
        // Inferred from `id = :id` against the TEXT column.
        XCTAssertEqual(lookup.parameters.first { $0.name == "id" }?.swiftType, "String")
    }

    // MARK: - Rows that may be missing

    func testColumnsOfARowThatMayBeMissingAreOptional() throws {
        let sql = """
        CREATE TABLE a (id INTEGER PRIMARY KEY, title TEXT NOT NULL);
        CREATE TABLE b (aId INTEGER NOT NULL, name TEXT NOT NULL);
        leftJoin:
        SELECT a.title, b.name FROM a LEFT JOIN b ON b.aId = a.id;
        innerJoin:
        SELECT a.title, b.name FROM a JOIN b ON b.aId = a.id;
        quoted:
        SELECT a.title, b.name FROM a LEFT OUTER JOIN "b" ON b.aId = a.id;
        subquery:
        SELECT title, (SELECT name FROM b WHERE aId = a.id) AS n FROM a;
        filtered:
        SELECT title FROM a WHERE id IN (SELECT aId FROM b);
        both:
        SELECT title FROM a UNION SELECT NULL;
        """
        let file = try SQParser().parseSQ(content: sql, file: "T.sq")
        let validated = try SQLiteValidator().validate(schema: file.schemaStatements, named: file.namedStatements, migrations: [])
        XCTAssertEqual(validated.map { $0.columns.map(\.swiftType) }, [
            ["String", "String?"], ["String", "String"], ["String?", "String?"], ["String?", "String?"], ["String"], ["String?"],
        ])
    }

    private func validated(_ sql: String) throws -> [SQLiteValidator.ValidatedStatement] {
        let file = try SQParser().parseSQ(content: sql, file: "T.sq")
        return try SQLiteValidator().validate(schema: file.schemaStatements, named: file.namedStatements, migrations: [])
    }

    func testATriggerIsOneStatement() throws {
        let sql = """
        CREATE TABLE t (id INTEGER PRIMARY KEY NOT NULL, n INTEGER NOT NULL);
        CREATE TRIGGER two AFTER INSERT ON t BEGIN
          UPDATE t SET n = n + 1 WHERE id = new.id;
          DELETE FROM t WHERE n > 100;
        END;
        all:
        SELECT id FROM t;
        """
        let file = try SQParser().parseSQ(content: sql, file: "T.sq")
        XCTAssertEqual(file.schemaStatements.count, 2)
        XCTAssertEqual(file.namedStatements.map(\.name), ["all"])
        XCTAssertEqual(try validated(sql).count, 1)
    }

    func testInsertedValuesHaveTheTypesOfTheirOwnColumns() throws {
        let table = "CREATE TABLE t (id INTEGER PRIMARY KEY, title TEXT NOT NULL, note TEXT, \"order\" INTEGER NOT NULL);\n"
        let statements = try validated(table + """
        a:
        INSERT INTO t (id, title, "order") VALUES (NULL, :title, 0);
        b:
        INSERT OR REPLACE INTO t (id, "order", title, note) VALUES (:id, :place, 'x', :note);
        c:
        REPLACE INTO main.t (title, note, "order") VALUES (upper(:raw), :note, 1), (:title, NULL, :place);
        """)
        let any = "any DatabaseValueConvertible & Sendable"
        XCTAssertEqual(statements.map { $0.parameters.map { "\($0.name): \($0.swiftType)" } }, [
            ["title: String"], ["id: Int64?", "place: Int64", "note: String?"],
            ["raw: \(any)", "note: String?", "title: String", "place: Int64"],
        ])
    }

    func testWindowsLineEndingsAndAssignedValues() throws {
        let sql = "CREATE TABLE t (id TEXT PRIMARY KEY NOT NULL, note TEXT);\r\n-- a comment\r\nput:\r\nUPDATE t SET note = :note WHERE id = :id;\r\n"
        XCTAssertEqual(try validated(sql).map { $0.parameters.map { "\($0.name): \($0.swiftType)" } }, [["note: String?", "id: String"]])
    }

    func testAnAliasNamesTheProperty() throws {
        let tables = "CREATE TABLE a (id TEXT NOT NULL);\nCREATE TABLE b (id TEXT NOT NULL);\n"
        let columns = try XCTUnwrap(try validated(tables + "both:\nSELECT a.id, b.id AS other_id FROM a, b;").first).columns
        XCTAssertEqual(columns.map(\.swiftName), ["id", "otherId"])
        XCTAssertEqual(columns.map(\.swiftType), ["String", "String"])
        XCTAssertThrowsError(try validated(tables + "both:\nSELECT a.id, b.id FROM a, b;")) {
            XCTAssertTrue("\($0)".contains("two result columns"), "\($0)")
        }
    }

    // MARK: - Error reporting

    func testMissingColumnErrorPointsAtExactFileAndLine() throws {
        let fixture = Self.mediaSQ + "\nbrokenQuery:\nSELECT missing_column FROM media_item;\n"
        let file = try SQParser().parseSQ(content: fixture, file: "Media.sq")
        let broken = try XCTUnwrap(file.namedStatements.first { $0.name == "brokenQuery" })
        let expectedLine = fixture
            .components(separatedBy: "\n")
            .firstIndex(where: { $0.hasPrefix("brokenQuery:") })! + 1
        XCTAssertEqual(broken.line, expectedLine)

        do {
            _ = try SQLiteValidator().validate(
                schema: file.schemaStatements, named: file.namedStatements, migrations: [])
            XCTFail("expected sqlError")
        } catch let error as SQLCodegenError {
            guard case let .sqlError(errorFile, errorLine, statement, message) = error else {
                return XCTFail("expected .sqlError, got \(error)")
            }
            XCTAssertEqual(errorFile, "Media.sq")
            XCTAssertEqual(errorLine, broken.line)
            XCTAssertEqual(statement, "SELECT missing_column FROM media_item")
            XCTAssertTrue(message.lowercased().contains("missing_column"))
        }
    }

    func testMissingTableError() throws {
        let fixture = Self.mediaSQ + "\nbrokenTable:\nSELECT id FROM missing_table;\n"
        let file = try SQParser().parseSQ(content: fixture, file: "Media.sq")
        let broken = try XCTUnwrap(file.namedStatements.first { $0.name == "brokenTable" })
        XCTAssertThrowsError(
            try SQLiteValidator().validate(
                schema: file.schemaStatements, named: file.namedStatements, migrations: [])
        ) { error in
            guard case let SQLCodegenError.sqlError(_, line, _, message) = error else {
                return XCTFail("expected .sqlError, got \(error)")
            }
            XCTAssertEqual(line, broken.line)
            XCTAssertTrue(message.lowercased().contains("no such table"))
        }
    }

    func testSyntaxError() throws {
        let fixture = Self.mediaSQ + "\nbrokenSyntax:\nSELECT id FROM media_item WHERE;\n"
        let file = try SQParser().parseSQ(content: fixture, file: "Media.sq")
        let broken = try XCTUnwrap(file.namedStatements.first { $0.name == "brokenSyntax" })
        XCTAssertThrowsError(
            try SQLiteValidator().validate(
                schema: file.schemaStatements, named: file.namedStatements, migrations: [])
        ) { error in
            guard case let SQLCodegenError.sqlError(_, line, _, message) = error else {
                return XCTFail("expected .sqlError, got \(error)")
            }
            XCTAssertEqual(line, broken.line)
            XCTAssertTrue(message.lowercased().contains("syntax error") || message.lowercased().contains("incomplete input"))
        }
    }

    func testUnnamedParameterIsRejected() throws {
        let sql = """
        CREATE TABLE t (id TEXT PRIMARY KEY NOT NULL);
        fetch:
        SELECT id FROM t WHERE id = ?;
        """
        let file = try SQParser().parseSQ(content: sql, file: "T.sq")
        let expectedLine = try XCTUnwrap(file.namedStatements.first).line
        XCTAssertThrowsError(
            try SQLiteValidator().validate(
                schema: file.schemaStatements, named: file.namedStatements, migrations: [])
        ) { error in
            guard case let SQLCodegenError.sqlError(_, line, _, message) = error else {
                return XCTFail("expected .sqlError, got \(error)")
            }
            XCTAssertEqual(line, expectedLine)
            XCTAssertTrue(message.contains("unnamed parameter"))
        }
    }

    func testNoSchemaError() throws {
        let sql = "fetch:\nSELECT 1 AS one;\n"
        let file = try SQParser().parseSQ(content: sql, file: "T.sq")
        XCTAssertThrowsError(
            try SQLiteValidator().validate(
                schema: file.schemaStatements, named: file.namedStatements, migrations: [])
        ) { error in
            guard case SQLCodegenError.noSchema = error else {
                return XCTFail("expected .noSchema, got \(error)")
            }
        }
    }

    // MARK: - Emission

    func testEmitSwiftCode() throws {
        let file = try parseMediaSQ()
        let validated = try validateMediaSQ()
        let output = SwiftEmitter().emit(files: [file], validated: validated, migrations: [])

        XCTAssertTrue(output.contains("import GRDB"))
        XCTAssertTrue(output.contains("import GRDBSq"))
        XCTAssertTrue(output.contains("public enum MediaQueries"))
        XCTAssertTrue(output.contains("public static let schemaStatements: [String] = ["))
        XCTAssertTrue(output.contains("\"CREATE TABLE media_item (\\n"))

        XCTAssertTrue(output.contains("public struct SearchRow: Equatable, Hashable, Sendable, FetchableRecord"))
        XCTAssertTrue(output.contains("public struct SectionStatsRow"))
        XCTAssertTrue(output.contains("public let durationMs: Int64"))
        XCTAssertTrue(output.contains("public let isFavorite: Int64"))
        XCTAssertTrue(output.contains("durationMs = row[\"duration_ms\"]"))
        XCTAssertTrue(output.contains("isFavorite = row[\"is_favorite\"]"))
        XCTAssertTrue(output.contains("public let itemCount: Int64"))
        XCTAssertTrue(output.contains("itemCount = row[\"itemCount: Int64\"]"))
        XCTAssertTrue(output.contains("public let totalDurationMs: Int64?"))
        XCTAssertTrue(output.contains("totalDurationMs = row[\"totalDurationMs: Int64?\"]"))

        XCTAssertTrue(output.contains("public static func search(section: String, text: any DatabaseValueConvertible & Sendable) -> SQLQuery<SearchRow>"))
        XCTAssertTrue(output.contains("\"section\": section, \"text\": text"))
        XCTAssertTrue(output.contains("public static func toggleFavorite(id: String) -> SQLStatement"))
        XCTAssertTrue(output.contains("public static func toggleFavorite(_ _db: Database, id: String) throws"))
        XCTAssertTrue(output.contains("try _db.execute(sql: \"UPDATE media_item"))
    }

    func testEmitGeneratedMigrations() throws {
        let file = try parseMediaSQ()
        let migration = try SQParser().parseSQM(content: Self.migrationOneSQM, file: "1.sqm")
        let validated = try SQLiteValidator().validate(
            schema: file.schemaStatements,
            named: file.namedStatements,
            migrations: [migration])
        let output = SwiftEmitter().emit(files: [file], validated: validated, migrations: [migration])
        XCTAssertTrue(output.contains("public enum GeneratedMigrations"))
        XCTAssertTrue(output.contains("public static let all: [SQLMigration] = ["))
        XCTAssertTrue(output.contains("SQLMigration(identifier: \"1.sqm\", version: 1"))
        XCTAssertTrue(output.contains("sql: \"-- create media tables\\nCREATE TABLE media_item"))
    }
}

final class ParserAndTypeTests: XCTestCase {
    func testAStringLiteralAtTheEndOfAFileIsAnUnterminatedStatementNotACrash() {
        XCTAssertThrowsError(try SQParser().parseSQ(content: "q:\nSELECT 'x'", file: "A.sq"))
    }

    func testDeclaredTypesWithoutAnAffinityOfTheirOwn() {
        XCTAssertEqual(SQLiteValidator.swiftType(forDeclaredType: "INTEGER AS Boolean"), "Bool")
        XCTAssertEqual(SQLiteValidator.swiftType(forDeclaredType: "DATETIME"), "Date")
        XCTAssertEqual(SQLiteValidator.swiftType(forDeclaredType: "NUMERIC"), "Double")
        XCTAssertEqual(SQLiteValidator.swiftType(forDeclaredType: "INTEGER"), "Int64")
    }
}

