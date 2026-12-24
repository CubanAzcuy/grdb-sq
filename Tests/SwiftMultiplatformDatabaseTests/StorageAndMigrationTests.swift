import XCTest
import GRDB
@testable import SwiftMultiplatformDatabase

final class StorageFolderTests: XCTestCase {
    func testAndroidTakesTheSuppliedFolderThenTheHosts() throws {
        let host = ["COMPOSE_DATABASE_DIR": "/data/app/databases", "COMPOSE_NOBACKUP_DIR": "/data/app/no_backup"]
        func folder(_ supplied: String?, _ environment: [String: String], _ role: DatabaseRole) throws -> String {
            try PlatformStoragePaths.androidDirectory(supplied: supplied, environment: environment, role: role)
        }
        XCTAssertEqual(try folder("/mine", host, .user), "/mine")
        XCTAssertEqual(try folder(nil, host, .user), "/data/app/databases")
        XCTAssertEqual(try folder(nil, host, .index), "/data/app/databases")
        XCTAssertEqual(try folder(nil, host, .cache), "/data/app/no_backup")
    }

    func testAndroidWithoutAFolderIsAnErrorNotATemporaryFolder() {
        for environment in [[:], ["COMPOSE_DATABASE_DIR": ""]] as [[String: String]] {
            XCTAssertThrowsError(try PlatformStoragePaths.androidDirectory(supplied: nil, environment: environment, role: .user)) {
                XCTAssertEqual($0 as? StoragePathError, .noAndroidDatabaseDirectory)
            }
        }
    }

    func testXDGFolders() {
        func folder(_ environment: [String: String], state: Bool = false) -> String {
            PlatformStoragePaths.xdgDirectory(appName: "App", environment: environment, home: "/home/a", state: state)
        }
        XCTAssertEqual(folder([:]), "/home/a/.local/share/App")
        XCTAssertEqual(folder(["XDG_DATA_HOME": "/data"]), "/data/App")
        XCTAssertEqual(folder(["XDG_DATA_HOME": ""]), "/home/a/.local/share/App")
        XCTAssertEqual(folder(["XDG_DATA_HOME": "relative"]), "/home/a/.local/share/App")
        XCTAssertEqual(folder([:], state: true), "/home/a/.local/state/App")
        XCTAssertEqual(folder(["XDG_STATE_HOME": "/state"], state: true), "/state/App")
    }
}

final class MigrationOnDiskTests: XCTestCase {
    /// As the test app's page does it: version 1, rows, close, open again, version 2; rows and the search index stay.
    func testRowsSurviveReopeningAndTheNextMigration() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appendingPathComponent("notes.sqlite").path
        let steps = [
            SQLMigration(identifier: "1.sqm", version: 1, sql: """
                CREATE TABLE note (id INTEGER PRIMARY KEY AUTOINCREMENT NOT NULL, title TEXT NOT NULL);
                CREATE VIRTUAL TABLE note_fts USING fts5(title, content='note', content_rowid='id');
                CREATE TRIGGER note_added AFTER INSERT ON note BEGIN
                    INSERT INTO note_fts(rowid, title) VALUES (new.id, new.title);
                END;
                """),
            SQLMigration(identifier: "2.sqm", version: 2, sql: "ALTER TABLE note ADD COLUMN starred INTEGER NOT NULL DEFAULT 0;"),
        ]
        do {
            let pool = try makeDatabasePool(at: path)
            try MigrationRunner.makeMigrator(migrations: [steps[0]]).migrate(pool)
            try pool.write { db in
                for i in 0..<100 { try db.execute(sql: "INSERT INTO note (title) VALUES (?)", arguments: ["apple \(i)"]) }
            }
            try pool.close()
        }
        let pool = try makeDatabasePool(at: path)
        try MigrationRunner.makeMigrator(migrations: steps).migrate(pool)
        try pool.read { db in
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM note WHERE starred = 0"), 100)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM note_fts WHERE note_fts MATCH ?",
                                            arguments: [FTS5Pattern(matchingAllPrefixesIn: "app 7")]), 11)
            XCTAssertEqual(try MigrationRunner.verifyIntegrity(db), ["ok"])
        }
    }
}
