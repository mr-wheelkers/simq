import XCTest

/// Never finishes: for simq's timeout handling. Skipped by default (see .simq.toml).
final class HangTests: XCTestCase {
    func testHangs() {
        Thread.sleep(forTimeInterval: 100_000)
    }
}
