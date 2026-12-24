import XCTest
@testable import SwiftMultiplatformDatabaseUI
final class SwiftMultiplatformDatabaseUIScaffoldTests: XCTestCase {
    func testVersion() { XCTAssertEqual(SwiftMultiplatformDatabaseUIVersion.current, "0.1.0") }
}
