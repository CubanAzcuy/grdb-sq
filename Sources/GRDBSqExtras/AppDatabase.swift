import Foundation
import GRDB
import GRDBSq
import SwiftMultiplatformRuntime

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

        #if canImport(Darwin)
        // Out of backups. Marked with the pool open, when the `-wal` and `-shm` files exist.
        for name in ["cache.sqlite", "cache.sqlite-wal", "cache.sqlite-shm"] {
            var url = directory.appendingPathComponent(name, isDirectory: false)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? url.setResourceValues(values)
        }
        #endif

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

    /// Responds to memory pressure by giving back the connections' caches, the readers' too. Away from the calling thread,
    /// which is the main one and would wait for a running write.
    public func releaseMemory() {
        let writers: [any DatabaseWriter] = [userWriter, cacheWriter]
        DispatchQueue.global(qos: .utility).async {
            for writer in writers {
                if let pool = writer as? DatabasePool { pool.releaseMemory() }
                else if let queue = writer as? DatabaseQueue { queue.releaseMemory() }
            }
        }
    }
}

/// The app's pair of databases for composables; provide it once near the root.
public nonisolated(unsafe) let LocalAppDatabase: CompositionLocal<AppDatabase?> = staticCompositionLocalOf { nil }
