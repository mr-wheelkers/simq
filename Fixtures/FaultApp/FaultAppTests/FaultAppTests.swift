import XCTest
@testable import FaultApp

/// Always pass.
final class PassingTests: XCTestCase {
    func testAdds() { XCTAssertEqual(Arithmetic.add(2, 2), 4) }
    func testAddsNegative() { XCTAssertEqual(Arithmetic.add(-1, 1), 0) }
}

/// Always fail, on purpose: simq must report this test and its message.
final class FailingTests: XCTestCase {
    func testDeliberateFailure() { XCTAssertEqual(Arithmetic.add(1, 1), 3, "deliberate failure for simq") }
}

/// Pass, slowly.
final class SlowTests: XCTestCase {
    func testSlow() throws {
        Thread.sleep(forTimeInterval: 5)
        XCTAssertTrue(true)
    }
}
