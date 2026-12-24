import Foundation
import GRDB

/// A pending offline mutation, durably queued in the outbox table until the
/// server acknowledges it.
public struct SyncOutboxRecord: Codable, FetchableRecord, PersistableRecord, Equatable, Sendable {
    public static let databaseTableName = "sync_outbox"

    public var id: Int64?
    public var entityType: String
    public var entityId: String
    public var operation: String
    public var payload: Data
    public var attempts: Int
    public var createdAt: Int64
    public var nextRetryAt: Int64

    public init(
        id: Int64? = nil,
        entityType: String,
        entityId: String,
        operation: String,
        payload: Data,
        attempts: Int = 0,
        createdAt: Int64,
        nextRetryAt: Int64
    ) {
        self.id = id
        self.entityType = entityType
        self.entityId = entityId
        self.operation = operation
        self.payload = payload
        self.attempts = attempts
        self.createdAt = createdAt
        self.nextRetryAt = nextRetryAt
    }
}

/// Sync Outbox: transactional enqueue, ready-fetch, retry backoff, acknowledge.
public enum SyncOutbox {
    public static func registerMigrations(in migrator: inout DatabaseMigrator) {
        migrator.registerMigration("SwiftMultiplatformDatabase.SyncOutbox.v1") { db in
            try db.create(table: "sync_outbox") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("entityType", .text).notNull()
                t.column("entityId", .text).notNull()
                t.column("operation", .text).notNull()
                t.column("payload", .blob).notNull()
                t.column("attempts", .integer).notNull().defaults(to: 0)
                t.column("createdAt", .integer).notNull()
                t.column("nextRetryAt", .integer).notNull()
            }
        }
    }

    /// Transactionally inserts `record` into the outbox.
    public static func enqueue(_ record: SyncOutboxRecord, in writer: any DatabaseWriter) throws {
        try writer.write { db in
            try record.insert(db)
        }
    }

    /// Records whose `nextRetryAt` has arrived, oldest first.
    public static func fetchReady(
        _ reader: any DatabaseReader,
        now: Int64,
        limit: Int = 50
    ) throws -> [SyncOutboxRecord] {
        try reader.read { db in
            try SyncOutboxRecord
                .filter(Column("nextRetryAt") <= now)
                .order(Column("nextRetryAt"), Column("id"))
                .limit(limit)
                .fetchAll(db)
        }
    }

    /// Bumps `attempts` and schedules the next retry.
    public static func markAttemptFailed(
        _ writer: any DatabaseWriter,
        id: Int64,
        nextRetryAt: Int64
    ) throws {
        try writer.write { db in
            try db.execute(
                sql: "UPDATE sync_outbox SET attempts = attempts + 1, nextRetryAt = ? WHERE id = ?",
                arguments: [nextRetryAt, id]
            )
        }
    }

    /// Removes an acknowledged record from the outbox.
    public static func acknowledge(_ writer: any DatabaseWriter, id: Int64) throws {
        try writer.write { db in
            _ = try SyncOutboxRecord.deleteOne(db, key: id)
        }
    }
}

/// A normalized cached entity, keyed by `(typeName, id)`.
public struct EntityCacheRecord: Codable, FetchableRecord, Equatable, Sendable {
    public static let databaseTableName = "entity_cache"

    public var typeName: String
    public var id: String
    public var payload: Data
    public var etag: String?
    public var expiresAt: Int64?
    public var updatedAt: Int64

    public init(
        typeName: String,
        id: String,
        payload: Data,
        etag: String? = nil,
        expiresAt: Int64? = nil,
        updatedAt: Int64
    ) {
        self.typeName = typeName
        self.id = id
        self.payload = payload
        self.etag = etag
        self.expiresAt = expiresAt
        self.updatedAt = updatedAt
    }
}

/// Normalized Entity Cache: upsert by `(typeName, id)`, fetch, expiry purge.
public enum EntityCache {
    public static func registerMigrations(in migrator: inout DatabaseMigrator) {
        migrator.registerMigration("SwiftMultiplatformDatabase.EntityCache.v1") { db in
            try db.create(table: "entity_cache") { t in
                t.column("typeName", .text).notNull()
                t.column("id", .text).notNull()
                t.column("payload", .blob).notNull()
                t.column("etag", .text)
                t.column("expiresAt", .integer)
                t.column("updatedAt", .integer).notNull()
                t.primaryKey(["typeName", "id"])
            }
        }
    }

    /// Inserts or replaces the record's payload/etag/expiry by `(typeName, id)`.
    public static func upsert(_ record: EntityCacheRecord, in writer: any DatabaseWriter) throws {
        try writer.write { db in
            try db.execute(
                sql: """
                INSERT INTO entity_cache (typeName, id, payload, etag, expiresAt, updatedAt)
                VALUES (?, ?, ?, ?, ?, ?)
                ON CONFLICT(typeName, id) DO UPDATE SET
                  payload = excluded.payload,
                  etag = excluded.etag,
                  expiresAt = excluded.expiresAt,
                  updatedAt = excluded.updatedAt
                """,
                arguments: [
                    record.typeName,
                    record.id,
                    record.payload,
                    record.etag,
                    record.expiresAt,
                    record.updatedAt,
                ]
            )
        }
    }

    /// Fetches one cached entity by `(typeName, id)`.
    public static func fetch(
        _ typeName: String,
        id: String,
        in reader: any DatabaseReader
    ) throws -> EntityCacheRecord? {
        try reader.read { db in
            try EntityCacheRecord.fetchOne(
                db,
                sql: "SELECT * FROM entity_cache WHERE typeName = ? AND id = ?",
                arguments: [typeName, id]
            )
        }
    }

    /// Deletes records whose `expiresAt` has passed.
    public static func purgeExpired(_ writer: any DatabaseWriter, now: Int64) throws {
        try writer.write { db in
            try db.execute(
                sql: "DELETE FROM entity_cache WHERE expiresAt IS NOT NULL AND expiresAt <= ?",
                arguments: [now]
            )
        }
    }
}
