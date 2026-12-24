import XCTest
@testable import GRDBSqState
final class GRDBSqStateScaffoldTests: XCTestCase {
    func testVersion() { XCTAssertEqual(GRDBSqStateVersion.current, "0.1.0") }
}
