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
    /// Not read: `makeMigrator(eraseOnSchemaChange:)` is the switch that works.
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
    let pool = try DatabasePool(path: fileURL.path, configuration: makeGRDBConfiguration(options))
    // GRDB sets NORMAL on the writer as it turns WAL on, after the connection was prepared: the chosen mode again.
    try pool.writeWithoutTransaction { try $0.execute(sql: "PRAGMA synchronous = \(options.synchronousMode)") }
    return pool
}

/// Creates a fast in-memory `DatabaseQueue` for unit tests and previews.
public func makeInMemoryDatabaseQueue(options: DatabaseOptions = DatabaseOptions()) throws -> DatabaseQueue {
    try DatabaseQueue(configuration: makeGRDBConfiguration(options))
}
