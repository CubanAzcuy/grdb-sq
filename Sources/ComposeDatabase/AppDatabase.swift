import Foundation
import GRDB

/// Tuning options applied to every GRDB connection created by this module.
public struct DatabaseOptions: Sendable {
    public var busyTimeout: TimeInterval = 5.0
    public var maximumReaderCount: Int = 5
    public var mmapSizeBytes: Int64 = 67_108_864
    public var synchronousMode: String = "NORMAL"
    public var tempStoreMemory: Bool = true
    public var slowQueryThresholdMs: Double? = 16.0
    public var onSlowQuery: (@Sendable (String, Double) -> Void)? = nil
    public var eraseDatabaseOnSchemaChange: Bool = false

    public init() {}
}

/// Builds a `Configuration` with the WAL/PRAGMA tuning used across the app:
/// foreign keys ON, busy timeout, bounded reader pool, `synchronous = NORMAL`,
/// in-memory temp store, memory-mapped page cache, and optional slow-query tracing.
public func makeGRDBConfiguration(_ options: DatabaseOptions = DatabaseOptions()) -> Configuration {
    var configuration = Configuration()
    configuration.foreignKeysEnabled = true
    configuration.busyMode = .timeout(options.busyTimeout)
    configuration.maximumReaderCount = options.maximumReaderCount

    let synchronousMode = options.synchronousMode
    let tempStoreMemory = options.tempStoreMemory
    let mmapSizeBytes = options.mmapSizeBytes
    let thresholdMs = options.slowQueryThresholdMs
    let onSlowQuery = options.onSlowQuery
    configuration.prepareDatabase { db in
        try db.execute(sql: "PRAGMA synchronous = \(synchronousMode)")
        if tempStoreMemory {
            try db.execute(sql: "PRAGMA temp_store = MEMORY")
        }
        try db.execute(sql: "PRAGMA mmap_size = \(mmapSizeBytes)")
        if let thresholdMs, let onSlowQuery {
            db.trace(options: .profile) { event in
                if case let .profile(statement, duration) = event {
                    let durationMs = duration * 1000
                    if durationMs >= thresholdMs {
                        onSlowQuery(statement.sql, durationMs)
                    }
                }
            }
        }
    }

    return configuration
}

/// Creates a durable WAL-mode `DatabasePool` at `path`, creating the parent
/// directory when needed.
public func makeDatabasePool(at path: String, options: DatabaseOptions = DatabaseOptions()) throws -> DatabasePool {
    let fileURL = URL(fileURLWithPath: path, isDirectory: false)
    let directory = fileURL.deletingLastPathComponent()
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return try DatabasePool(path: fileURL.path, configuration: makeGRDBConfiguration(options))
}

/// Creates a fast in-memory `DatabaseQueue` for unit tests and previews.
public func makeInMemoryDatabaseQueue(options: DatabaseOptions = DatabaseOptions()) throws -> DatabaseQueue {
    try DatabaseQueue(configuration: makeGRDBConfiguration(options))
}

/// The durable + rebuildable database pair: `user.sqlite` holds durable user
/// data, `cache.sqlite` can be deleted and rebuilt at any time.
public final class AppDatabase: Sendable {
    /// Durable user data (`user.sqlite`). Never deleted by the framework.
    public let userWriter: any DatabaseWriter
    /// Rebuildable cache data (`cache.sqlite`). Safe to erase and repopulate.
    public let cacheWriter: any DatabaseWriter

    public init(userWriter: any DatabaseWriter, cacheWriter: any DatabaseWriter) {
        self.userWriter = userWriter
        self.cacheWriter = cacheWriter
    }

    /// Creates `user.sqlite` and `cache.sqlite` side by side in `directory`.
    public convenience init(
        at directory: URL,
        options: DatabaseOptions = DatabaseOptions(),
        userMigrator: DatabaseMigrator? = nil,
        cacheMigrator: DatabaseMigrator? = nil
    ) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let userWriter = try makeDatabasePool(
            at: directory.appendingPathComponent("user.sqlite", isDirectory: false).path,
            options: options
        )
        try (userMigrator ?? DatabaseMigrator()).migrate(userWriter)

        let cacheWriter = try makeDatabasePool(
            at: directory.appendingPathComponent("cache.sqlite", isDirectory: false).path,
            options: options
        )
        try (cacheMigrator ?? DatabaseMigrator()).migrate(cacheWriter)

        self.init(userWriter: userWriter, cacheWriter: cacheWriter)
    }

    /// In-memory variant for unit tests and previews.
    public static func inMemory(
        userMigrator: DatabaseMigrator? = nil,
        cacheMigrator: DatabaseMigrator? = nil
    ) throws -> AppDatabase {
        let userWriter = try makeInMemoryDatabaseQueue()
        try (userMigrator ?? DatabaseMigrator()).migrate(userWriter)

        let cacheWriter = try makeInMemoryDatabaseQueue()
        try (cacheMigrator ?? DatabaseMigrator()).migrate(cacheWriter)

        return AppDatabase(userWriter: userWriter, cacheWriter: cacheWriter)
    }

    /// Responds to memory pressure by shrinking both writers (`PRAGMA shrink_memory`).
    public func releaseMemory() {
        try? userWriter.write { db in
            try db.execute(sql: "PRAGMA shrink_memory")
        }
        try? cacheWriter.write { db in
            try db.execute(sql: "PRAGMA shrink_memory")
        }
    }
}
