import Foundation
import GRDB

/// A raw-SQL migration loaded from a numbered `.sqm` file.
public struct SQLMigration: Sendable, Equatable {
    public let identifier: String
    public let version: Int
    public let sql: String

    public init(identifier: String, version: Int, sql: String) {
        self.identifier = identifier
        self.version = version
        self.sql = sql
    }
}

/// Loads numbered `.sqm` files, builds `DatabaseMigrator`s, and verifies
/// database integrity and foreign keys after migration.
public enum MigrationRunner {
    /// Scans `directory` for `*.sqm` files and returns them sorted numerically
    /// by their leading integer (`1.sqm`, `2.sqm`, `10.sqm`). Files whose name
    /// does not start with an integer are ignored.
    public static func loadMigrations(from directory: URL) throws -> [SQLMigration] {
        let urls = try FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil
        )

        var migrations: [SQLMigration] = []
        for url in urls where url.pathExtension.lowercased() == "sqm" {
            let stem = url.deletingPathExtension().lastPathComponent
            let leadingDigits = stem.prefix(while: \.isNumber)
            guard !leadingDigits.isEmpty, let version = Int(leadingDigits) else { continue }
            let sql = try String(contentsOf: url, encoding: .utf8)
            migrations.append(SQLMigration(identifier: url.lastPathComponent, version: version, sql: sql))
        }

        return migrations.sorted { ($0.version, $0.identifier) < ($1.version, $1.identifier) }
    }

    /// Builds a `DatabaseMigrator` executing each migration's raw SQL, in order.
    public static func makeMigrator(
        migrations: [SQLMigration],
        eraseOnSchemaChange: Bool = false
    ) -> DatabaseMigrator {
        var migrator = DatabaseMigrator()
        migrator.eraseDatabaseOnSchemaChange = eraseOnSchemaChange
        for migration in migrations {
            migrator.registerMigration(migration.identifier) { db in
                try db.execute(sql: migration.sql)
            }
        }
        return migrator
    }

    /// Runs `PRAGMA integrity_check`; returns `["ok"]` when healthy, throws
    /// with the reported problems otherwise.
    public static func verifyIntegrity(_ db: Database) throws -> [String] {
        let results = try String.fetchAll(db, sql: "PRAGMA integrity_check")
        guard results == ["ok"] else {
            throw IntegrityCheckError(messages: results)
        }
        return results
    }

    /// Runs `PRAGMA foreign_key_check`; an empty array means all foreign keys
    /// are valid.
    public static func verifyForeignKeys(_ db: Database) throws -> [Row] {
        try Row.fetchAll(db, sql: "PRAGMA foreign_key_check")
    }
}

/// Thrown when `PRAGMA integrity_check` reports problems.
public struct IntegrityCheckError: Error, Sendable {
    public let messages: [String]
}
