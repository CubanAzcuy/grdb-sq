import GRDB
import GRDBSq
import XCTest

/// The generated code of `Media.sq`, built by the plugin and run.
final class SQLCodegenPluginTests: XCTestCase {
    func testGeneratedStatementsAndQueriesRun() throws {
        let queue = try makeInMemoryDatabaseQueue()
        try queue.write { db in
            for sql in MediaQueries.schemaStatements { try db.execute(sql: sql) }
            try MediaQueries.insertItem(db, id: "1", title: "a", seen: true, added: nil)
        }
        let rows = try queue.read { try MediaQueries.titled(title: "a").fetchAll($0) }
        XCTAssertEqual(rows.map(\.id), ["1"])
        XCTAssertEqual(rows.first?.seen, true)
    }
}
