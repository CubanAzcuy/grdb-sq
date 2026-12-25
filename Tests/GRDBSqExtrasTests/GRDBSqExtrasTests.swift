import GRDB
import GRDBSq
import GRDBSqExtras
import XCTest

final class GRDBSqExtrasTests: XCTestCase {
    func testDatabasePoolPragmasAndMemory() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("GRDBSqExtras-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let pool = try makeDatabasePool(at: directory.appendingPathComponent("user.sqlite").path)

        let foreignKeys = try await pool.read { db in try Int.fetchOne(db, sql: "PRAGMA foreign_keys") }
        XCTAssertEqual(foreignKeys, 1)

        let journalMode = try await pool.read { db in try String.fetchOne(db, sql: "PRAGMA journal_mode") }
        XCTAssertEqual(journalMode, "wal")

        let synchronous = try await pool.read { db in try Int.fetchOne(db, sql: "PRAGMA synchronous") }
        XCTAssertEqual(synchronous, 1) // NORMAL

        let app = try AppDatabase(at: directory)
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent("user.sqlite").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent("cache.sqlite").path))
        try await app.userWriter.write { try $0.execute(sql: "CREATE TABLE only_user (id INTEGER)") }
        let shared = try await app.cacheWriter.read { try $0.tableExists("only_user") }
        XCTAssertFalse(shared, "two databases")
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

    func testAChangeWaitsForAnOlderOneOfItsEntity() throws {
        var migrator = DatabaseMigrator()
        SyncOutbox.registerMigrations(in: &migrator)
        let queue = try makeInMemoryDatabaseQueue()
        try migrator.migrate(queue)
        for operation in ["update", "delete"] {
            try SyncOutbox.enqueue(SyncOutboxRecord(entityType: "Note", entityId: "1", operation: operation, payload: Data(), createdAt: 1, nextRetryAt: 1), in: queue)
        }
        let first = try XCTUnwrap(SyncOutbox.fetchReady(queue, now: 1).first?.id)
        try SyncOutbox.markAttemptFailed(queue, id: first, nextRetryAt: 50)
        XCTAssertTrue(try SyncOutbox.fetchReady(queue, now: 2).isEmpty)
        XCTAssertEqual(try SyncOutbox.fetchReady(queue, now: 50).map(\.operation), ["update", "delete"])
    }

    func testTheChosenSynchronousModeReachesTheWriter() throws {
        var options = DatabaseOptions()
        options.synchronousMode = "FULL"
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let pool = try makeDatabasePool(at: folder.appendingPathComponent("db").path, options: options)
        XCTAssertEqual(try pool.writeWithoutTransaction { try Int.fetchOne($0, sql: "PRAGMA synchronous") }, 2)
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

    func testReadyChangesComeOldestFirstUpToTheLimit() throws {
        var migrator = DatabaseMigrator()
        SyncOutbox.registerMigrations(in: &migrator)
        EntityCache.registerMigrations(in: &migrator)
        let queue = try makeInMemoryDatabaseQueue()
        try migrator.migrate(queue)
        for (id, at) in [("1", Int64(10)), ("2", 20), ("3", 30)] {       // in the order they are made
            try SyncOutbox.enqueue(SyncOutboxRecord(entityType: "Note", entityId: id, operation: "upsert", payload: Data(), createdAt: at, nextRetryAt: at), in: queue)
        }
        XCTAssertEqual(try SyncOutbox.fetchReady(queue, now: 1_000, limit: 10).map(\.entityId), ["1", "2", "3"])
        XCTAssertEqual(try SyncOutbox.fetchReady(queue, now: 1_000, limit: 2).map(\.entityId), ["1", "2"])
        // Expiring now is expired.
        try EntityCache.upsert(EntityCacheRecord(typeName: "Note", id: "1", payload: Data(), expiresAt: 100, updatedAt: 1), in: queue)
        try EntityCache.purgeExpired(queue, now: 100)
        XCTAssertNil(try EntityCache.fetch("Note", id: "1", in: queue))
    }

    func testTheCallersMigratorsRun() throws {
        var user = DatabaseMigrator(), cache = DatabaseMigrator()
        user.registerMigration("u") { try $0.execute(sql: "CREATE TABLE u (id INTEGER)") }
        cache.registerMigration("c") { try $0.execute(sql: "CREATE TABLE c (id INTEGER)") }
        let app = try AppDatabase.inMemory(userMigrator: user, cacheMigrator: cache)
        XCTAssertTrue(try app.userWriter.read { try $0.tableExists("u") })
        XCTAssertTrue(try app.cacheWriter.read { try $0.tableExists("c") })
    }
}

