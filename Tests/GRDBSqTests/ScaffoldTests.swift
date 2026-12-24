import XCTest
@testable import GRDBSq
final class GRDBSqScaffoldTests: XCTestCase {
    func testVersion() { XCTAssertEqual(GRDBSqVersion.current, "0.1.0") }
}
