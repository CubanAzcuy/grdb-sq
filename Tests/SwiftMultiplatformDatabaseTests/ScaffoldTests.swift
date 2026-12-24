import XCTest
@testable import SwiftMultiplatformDatabase
final class SwiftMultiplatformDatabaseScaffoldTests: XCTestCase {
    func testVersion() { XCTAssertEqual(SwiftMultiplatformDatabaseVersion.current, "0.1.0") }
}
