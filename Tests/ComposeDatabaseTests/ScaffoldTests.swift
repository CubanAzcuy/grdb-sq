import XCTest
@testable import ComposeDatabase
final class ComposeDatabaseScaffoldTests: XCTestCase {
    func testVersion() { XCTAssertEqual(ComposeDatabaseVersion.current, "0.1.0") }
}
