import XCTest
@testable import SQLCodegenCore
final class SQLCodegenScaffoldTests: XCTestCase {
    func testVersion() { XCTAssertEqual(SQLCodegenCoreVersion.current, "0.1.0") }
}
