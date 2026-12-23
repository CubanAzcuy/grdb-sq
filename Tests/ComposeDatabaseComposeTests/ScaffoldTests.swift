import XCTest
@testable import ComposeDatabaseCompose
final class ComposeDatabaseComposeScaffoldTests: XCTestCase {
    func testVersion() { XCTAssertEqual(ComposeDatabaseComposeVersion.current, "0.1.0") }
}
