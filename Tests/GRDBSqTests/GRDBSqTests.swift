import XCTest
import GRDB
@testable import GRDBSq

struct TestRow: Codable, FetchableRecord, PersistableRecord, Equatable, Sendable {
    static let databaseTableName = "person"
    var id: Int64?
    var name: String
}

final class RuntimeCoreTests: XCTestCase {

    // MARK: - Helpers

    final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [[TestRow]] = []

        func record(_ value: [TestRow]) {
            lock.lock()
            defer { lock.unlock() }
            values.append(value)
        }

        var count: Int {
            lock.lock()
            defer { lock.unlock() }
            return values.count
        }

        func value(_ index: Int) -> [TestRow] {
            lock.lock()
            defer { lock.unlock() }
            return values[index]
        }
    }

    func waitUntil(
        timeout: TimeInterval = 5,
        _ condition: @escaping @Sendable () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline {
                XCTFail("Timed out waiting for condition")
                return
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    private func freshTempDirectory(_ prefix: String) -> URL {
        URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
    }

    // MARK: - SQLQuery

    /// Audit finding 042-7: a dictionary holds its keys in another order each time.
    func testTheCacheKeyIsTheSameForTheSameArguments() {
        let kept = (0..<300).map { _ in SQLQuery<TestRow>(sql: "SELECT :a, :b, :c", arguments: ["a": 1, "b": "x, y", "c": nil]) }
        XCTAssertEqual(Set(kept.map(\.cacheKey)).count, 1)
        XCTAssertNotEqual(SQLQuery<TestRow>(sql: "SELECT ?, ?", arguments: ["a", "b"]).cacheKey,
                          SQLQuery<TestRow>(sql: "SELECT ?, ?", arguments: ["b", "a"]).cacheKey)
        XCTAssertNotEqual(SQLQuery<TestRow>(sql: "SELECT ?", arguments: [1]).cacheKey, SQLQuery<TestRow>(sql: "SELECT ?", arguments: ["1"]).cacheKey)
        XCTAssertNotEqual(SQLQuery<TestRow>(sql: "SELECT ?", arguments: [Data([1])]).cacheKey, SQLQuery<TestRow>(sql: "SELECT ?", arguments: [Data([2])]).cacheKey)
    }

    func testSQLQueryFetchAllFetchOneFetchCount() throws {
        let queue = try makeInMemoryDatabaseQueue()
        try queue.write { db in
            try db.create(table: "person") { t in
                t.primaryKey("id", .integer)
                t.column("name", .text).notNull()
            }
        }

        let query = SQLQuery<TestRow>(sql: "SELECT * FROM person WHERE name = ?", arguments: ["a"])
        XCTAssertTrue(query.cacheKey.contains("SELECT"))
        XCTAssertNotEqual(query.cacheKey, SQLQuery<TestRow>(sql: query.sql).cacheKey)

        let empty = try queue.read { db in try query.fetchAll(db) }
        XCTAssertTrue(empty.isEmpty)
        let count = try queue.read { db in try query.fetchCount(db) }
        XCTAssertEqual(count, 0)
        let none = try queue.read { db in try query.fetchOne(db) }
        XCTAssertNil(none)

        try queue.write { db in
            try TestRow(name: "a").insert(db)
            try TestRow(name: "a").insert(db)
            try TestRow(name: "b").insert(db)
        }

        let matching = try queue.read { db in try query.fetchAll(db) }
        XCTAssertEqual(matching.map(\.name), ["a", "a"])
        let first = try queue.read { db in try query.fetchOne(db) }
        XCTAssertEqual(first?.name, "a")
        let counted = try queue.read { db in try query.fetchCount(db) }
        XCTAssertEqual(counted, 2)
    }

    func testSQLQueryObserveAllReactsToInsertAndUpdate() async throws {
        let queue = try makeInMemoryDatabaseQueue()
        try await queue.write { db in
            try db.create(table: "person") { t in
                t.primaryKey("id", .integer)
                t.column("name", .text).notNull()
            }
        }

        let query = SQLQuery<TestRow>(sql: "SELECT * FROM person ORDER BY id")
        let recorder = Recorder()
        let task = Task {
            for try await rows in query.observeAll(in: queue) {
                recorder.record(rows)
            }
        }

        try await waitUntil { recorder.count >= 1 && recorder.value(0).isEmpty }

        try await queue.write { db in try TestRow(name: "a").insert(db) }
        try await waitUntil {
            recorder.count >= 2
                && recorder.value(1).map(\.name) == ["a"]
        }

        try await queue.write { db in
            try db.execute(sql: "UPDATE person SET name = 'b'")
        }
        try await waitUntil {
            recorder.count >= 3
                && recorder.value(2).map(\.name) == ["b"]
        }

        task.cancel()
    }

    func testQueryPlanInspectorSearchVersusScan() throws {
        let queue = try makeInMemoryDatabaseQueue()
        try queue.write { db in
            try db.execute(sql: "CREATE TABLE item (id INTEGER PRIMARY KEY, name TEXT NOT NULL)")
            try db.execute(sql: "CREATE INDEX item_name ON item(name)")
        }

        let indexed = try queue.read { db in
            try QueryPlanInspector.usesIndex(db, sql: "SELECT * FROM item WHERE name = 'x'")
        }
        XCTAssertTrue(indexed)

        let plan = try queue.read { db in
            try QueryPlanInspector.explainQueryPlan(db, sql: "SELECT * FROM item WHERE name = 'x'")
        }
        XCTAssertTrue(plan.contains { $0.detail.contains("INDEX") })
        XCTAssertTrue(plan.allSatisfy { $0.parent == 0 })

        let scan = try queue.read { db in
            try QueryPlanInspector.usesIndex(db, sql: "SELECT * FROM item")
        }
        XCTAssertFalse(scan)
    }

    func testSQLStatementExecute() throws {
        let queue = try makeInMemoryDatabaseQueue()
        let create = SQLStatement(sql: "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)")
        let insert = SQLStatement(sql: "INSERT INTO t (v) VALUES (?)", arguments: ["hello"])
        try queue.write { db in
            try create.execute(db)
            try insert.execute(db)
        }
        let values = try queue.read { db in try String.fetchAll(db, sql: "SELECT v FROM t") }
        XCTAssertEqual(values, ["hello"])
    }

    // MARK: - MigrationRunner

    func testMigrationRunnerLoadsNumberedFilesInNumericOrder() throws {
        let directory = freshTempDirectory("sqm")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        try "CREATE TABLE note (id INTEGER PRIMARY KEY, title TEXT NOT NULL);"
            .write(to: directory.appendingPathComponent("1.sqm"), atomically: true, encoding: .utf8)
        try "INSERT INTO note (title) VALUES ('hello');"
            .write(to: directory.appendingPathComponent("2.sqm"), atomically: true, encoding: .utf8)
        try "ALTER TABLE note ADD COLUMN done INTEGER NOT NULL DEFAULT 0;"
            .write(to: directory.appendingPathComponent("10.sqm"), atomically: true, encoding: .utf8)
        try "-- not a migration"
            .write(to: directory.appendingPathComponent("readme.sqm"), atomically: true, encoding: .utf8)

        let migrations = try MigrationRunner.loadMigrations(from: directory)
        XCTAssertEqual(migrations.map(\.identifier), ["1.sqm", "2.sqm", "10.sqm"])
        XCTAssertEqual(migrations.map(\.version), [1, 2, 10])

        let migrator = MigrationRunner.makeMigrator(migrations: migrations)
        let queue = try makeInMemoryDatabaseQueue()
        try migrator.migrate(queue)

        let titles = try queue.read { db in try String.fetchAll(db, sql: "SELECT title FROM note") }
        XCTAssertEqual(titles, ["hello"])
        let dones = try queue.read { db in try Int.fetchAll(db, sql: "SELECT done FROM note") }
        XCTAssertEqual(dones, [0])

        let integrity = try queue.read { db in try MigrationRunner.verifyIntegrity(db) }
        XCTAssertEqual(integrity, ["ok"])
        let foreignKeyViolations = try queue.read { db in try MigrationRunner.verifyForeignKeys(db) }
        XCTAssertTrue(foreignKeyViolations.isEmpty)
    }

    func testMigrationRunnerDetectsIntegrityAndForeignKeyProblems() throws {
        var config = Configuration()
        config.foreignKeysEnabled = false
        let queue = try DatabaseQueue(configuration: config)
        try queue.write { db in
            try db.execute(sql: "CREATE TABLE parent (id INTEGER PRIMARY KEY)")
            try db.execute(sql: "CREATE TABLE child (parentId INTEGER REFERENCES parent(id))")
            try db.execute(sql: "INSERT INTO child (parentId) VALUES (99)")
        }
        let violations = try queue.read { db in try MigrationRunner.verifyForeignKeys(db) }
        XCTAssertEqual(violations.count, 1)
    }

    // MARK: - PlatformStoragePaths

    func testPlatformStoragePathRoles() throws {
        let app = "GRDBSqPathTests-\(UUID().uuidString)"
        #if os(Android)
        // What the host sets when an app starts; nothing here has started one.
        let host = freshTempDirectory("android-folders").path
        setenv("COMPOSE_DATABASE_DIR", host + "/" + app, 1)
        setenv("COMPOSE_NOBACKUP_DIR", host + "/no_backup", 1)
        defer { unsetenv("COMPOSE_DATABASE_DIR"); unsetenv("COMPOSE_NOBACKUP_DIR") }
        #endif
        let user = try PlatformStoragePaths.databaseURL(
            appName: app, fileName: "user.sqlite", role: .user
        )
        XCTAssertEqual(user.lastPathComponent, "user.sqlite")
        XCTAssertTrue(user.path.hasSuffix(app + "/user.sqlite"))

        let cache = try PlatformStoragePaths.databaseURL(
            appName: app, fileName: "cache.sqlite", role: .cache
        )
        XCTAssertEqual(cache.lastPathComponent, "cache.sqlite")
        #if os(Android)
        XCTAssertTrue(cache.path.hasSuffix("/no_backup/cache.sqlite"), "left out of backups")
        #endif

        let index = try PlatformStoragePaths.databaseURL(
            appName: app, fileName: "index.sqlite", role: .index
        )
        XCTAssertEqual(index.lastPathComponent, "index.sqlite")

        #if canImport(Darwin)
        XCTAssertTrue(user.path.contains("Application Support"))
        XCTAssertTrue(cache.path.contains("Application Support"))
        // The folder, so that SQLite's files beside the database are covered.
        let folder = cache.deletingLastPathComponent()
        XCTAssertNotEqual(folder, user.deletingLastPathComponent())
        XCTAssertEqual(try folder.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        try FileManager.default.removeItem(at: user.deletingLastPathComponent())
        #endif
    }

    func testUsesIndexLetsAConstantRowAndAFullTextSearchPass() throws {
        let queue = try DatabaseQueue()
        try queue.write { db in
            try db.execute(sql: "CREATE VIRTUAL TABLE words USING fts5(text)")
            XCTAssertTrue(try QueryPlanInspector.usesIndex(db, sql: "SELECT 1"))
            XCTAssertTrue(try QueryPlanInspector.usesIndex(db, sql: "SELECT * FROM words WHERE words MATCH 'a'"))
        }
    }

    func testAMigrationRecordedUnderItsFilesNameDoesNotRunAgain() throws {
        let directory = freshTempDirectory("sqm-names")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try "CREATE TABLE a (id INTEGER)".write(to: directory.appendingPathComponent("01.sqm"), atomically: true, encoding: .utf8)
        let migrations = try MigrationRunner.loadMigrations(from: directory)
        XCTAssertEqual(migrations.map(\.identifier), ["1.sqm"])
        let queue = try DatabaseQueue()
        var old = DatabaseMigrator()
        old.registerMigration("01.sqm") { try $0.execute(sql: "CREATE TABLE a (id INTEGER)") }
        try old.migrate(queue)
        XCTAssertNoThrow(try MigrationRunner.makeMigrator(migrations: migrations).migrate(queue))
    }

    func testAFailingMigrationLeavesNothingAndABrokenCheckIsFound() throws {
        let bad = SQLMigration(identifier: "1.sqm", version: 1, sql: "CREATE TABLE a (id INTEGER); INSERT INTO missing VALUES (1);")
        let queue = try makeInMemoryDatabaseQueue()
        XCTAssertThrowsError(try MigrationRunner.makeMigrator(migrations: [bad]).migrate(queue))
        XCTAssertFalse(try queue.read { try $0.tableExists("a") })
        try queue.write { db in
            try db.execute(sql: "CREATE TABLE c (v INTEGER CHECK (v > 0))")
            try db.execute(sql: "PRAGMA ignore_check_constraints = ON")
            try db.execute(sql: "INSERT INTO c VALUES (-1)")
            try db.execute(sql: "PRAGMA ignore_check_constraints = OFF")       // or the check is skipped too
        }
        XCTAssertThrowsError(try queue.read { try MigrationRunner.verifyIntegrity($0) }) { XCTAssertTrue($0 is IntegrityCheckError) }
    }

    func testASlowQueryIsToldWithItsMilliseconds() throws {
        final class Seen: @unchecked Sendable { var milliseconds: [Double] = [] }
        let seen = Seen()
        var options = DatabaseOptions()
        options.slowQueryThresholdMs = 0
        options.onSlowQuery = { _, ms in seen.milliseconds.append(ms) }
        let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let pool = try makeDatabasePool(at: folder.appendingPathComponent("db").path, options: options)
        // Some tens of milliseconds of work: seconds taken for milliseconds would be far below one.
        _ = try pool.read { try Int.fetchOne($0, sql: "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 500000) SELECT sum(i) FROM n") }
        XCTAssertGreaterThan(seen.milliseconds.max() ?? 0, 1)
    }
}

