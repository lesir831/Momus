import XCTest
@testable import MomusShared

final class SharedScaffoldTests: XCTestCase {
    func testBundleId() {
        XCTAssertEqual(MomusConstants.bundleIdentifier, "net.lesir.momus")
    }
}
