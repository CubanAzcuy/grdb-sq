import XCTest
import GRDB
@testable import SwiftMultiplatformDatabase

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

    // MARK: - AppDatabase

    func testDatabasePoolPragmasAndMemory() async throws {
        let directory = freshTempDirectory("SwiftMultiplatformDatabaseTests")
        defer { try? FileManager.default.removeItem(at: directory) }

        let pool = try makeDatabasePool(at: directory.appendingPathComponent("user.sqlite").path)

        let foreignKeys = try await pool.read { db in try Int.fetchOne(db, sql: "PRAGMA foreign_keys") }
        XCTAssertEqual(foreignKeys, 1)

        let journalMode = try await pool.read { db in try String.fetchOne(db, sql: "PRAGMA journal_mode") }
        XCTAssertEqual(journalMode, "wal")

        let synchronous = try await pool.read { db in try Int.fetchOne(db, sql: "PRAGMA synchronous") }
        XCTAssertEqual(synchronous, 1) // NORMAL

        let app = try AppDatabase(at: directory)
        app.releaseMemory()
        try await app.userWriter.read { db in
            try db.execute(sql: "SELECT 1")
        }
    }

    func testInMemoryAppDatabase() throws {
        let app = try AppDatabase.inMemory()
        try app.userWriter.write { db in
            try db.execute(sql: "CREATE TABLE t (id INTEGER PRIMARY KEY)")
        }
    }

    // MARK: - SQLQuery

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

    // MARK: - SyncOutbox

    func testSyncOutboxEnqueueRetryAcknowledge() throws {
        var migrator = DatabaseMigrator()
        SyncOutbox.registerMigrations(in: &migrator)
        let queue = try makeInMemoryDatabaseQueue()
        try migrator.migrate(queue)

        try queue.write { db in
            try SyncOutboxRecord(
                entityType: "Note",
                entityId: "1",
                operation: "upsert",
                payload: Data("one".utf8),
                createdAt: 100,
                nextRetryAt: 100
            ).insert(db)
            try SyncOutboxRecord(
                entityType: "Note",
                entityId: "2",
                operation: "upsert",
                payload: Data("two".utf8),
                createdAt: 200,
                nextRetryAt: 900
            ).insert(db)
        }

        var ready = try SyncOutbox.fetchReady(queue, now: 100, limit: 10)
        XCTAssertEqual(ready.count, 1)
        XCTAssertEqual(ready[0].entityId, "1")

        let id = try XCTUnwrap(ready[0].id)
        try SyncOutbox.markAttemptFailed(queue, id: id, nextRetryAt: 500)

        XCTAssertTrue(try SyncOutbox.fetchReady(queue, now: 150, limit: 10).isEmpty)
        ready = try SyncOutbox.fetchReady(queue, now: 500, limit: 10)
        XCTAssertEqual(ready.count, 1)
        XCTAssertEqual(ready[0].id, id)
        XCTAssertEqual(ready[0].attempts, 1)

        try SyncOutbox.acknowledge(queue, id: id)
        let remaining = try SyncOutbox.fetchReady(queue, now: 10_000, limit: 10)
        XCTAssertEqual(remaining.map(\.entityId), ["2"])
    }

    // MARK: - EntityCache

    func testEntityCacheUpsertETagAndExpiryPurge() throws {
        var migrator = DatabaseMigrator()
        EntityCache.registerMigrations(in: &migrator)
        let queue = try makeInMemoryDatabaseQueue()
        try migrator.migrate(queue)

        try EntityCache.upsert(
            EntityCacheRecord(
                typeName: "Note", id: "1",
                payload: Data("v1".utf8), etag: "e1", expiresAt: 200, updatedAt: 100
            ),
            in: queue
        )
        let fetched = try EntityCache.fetch("Note", id: "1", in: queue)
        XCTAssertEqual(fetched?.payload, Data("v1".utf8))
        XCTAssertEqual(fetched?.etag, "e1")

        try EntityCache.upsert(
            EntityCacheRecord(
                typeName: "Note", id: "1",
                payload: Data("v2".utf8), etag: "e2", expiresAt: nil, updatedAt: 150
            ),
            in: queue
        )
        let updated = try EntityCache.fetch("Note", id: "1", in: queue)
        XCTAssertEqual(updated?.payload, Data("v2".utf8))
        XCTAssertEqual(updated?.etag, "e2")
        XCTAssertNil(updated?.expiresAt)

        try EntityCache.upsert(
            EntityCacheRecord(
                typeName: "Note", id: "2",
                payload: Data("x".utf8), expiresAt: 50, updatedAt: 10
            ),
            in: queue
        )
        try EntityCache.purgeExpired(queue, now: 100)
        XCTAssertNil(try EntityCache.fetch("Note", id: "2", in: queue))
        XCTAssertNotNil(try EntityCache.fetch("Note", id: "1", in: queue))
    }

    // MARK: - PlatformStoragePaths

    func testPlatformStoragePathRoles() throws {
        let user = try PlatformStoragePaths.databaseURL(
            appName: "SwiftMultiplatformDatabasePathTests", fileName: "user.sqlite", role: .user
        )
        XCTAssertEqual(user.lastPathComponent, "user.sqlite")
        XCTAssertTrue(user.path.hasSuffix("SwiftMultiplatformDatabasePathTests/user.sqlite"))

        let cache = try PlatformStoragePaths.databaseURL(
            appName: "SwiftMultiplatformDatabasePathTests", fileName: "cache.sqlite", role: .cache
        )
        XCTAssertEqual(cache.lastPathComponent, "cache.sqlite")

        let index = try PlatformStoragePaths.databaseURL(
            appName: "SwiftMultiplatformDatabasePathTests", fileName: "index.sqlite", role: .index
        )
        XCTAssertEqual(index.lastPathComponent, "index.sqlite")

        #if canImport(Darwin)
        XCTAssertTrue(user.path.contains("Application Support"))
        XCTAssertTrue(cache.path.contains("Application Support"))
        let values = try cache.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(values.isExcludedFromBackup, true)
        #endif
    }
}
