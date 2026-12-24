import XCTest
@testable import GRDBSqUI
final class GRDBSqUIScaffoldTests: XCTestCase {
    func testVersion() { XCTAssertEqual(GRDBSqUIVersion.current, "0.1.0") }
}
