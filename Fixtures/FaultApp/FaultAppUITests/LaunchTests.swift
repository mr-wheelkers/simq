import XCTest

final class LaunchTests: XCTestCase {
    func testLaunchShowsTitle() {
        let app = XCUIApplication()
        app.launch()
        XCTAssertTrue(app.staticTexts["title"].waitForExistence(timeout: 20))
    }
}

/// Always fails, on purpose: XCTest attaches a screenshot to a failing UI test, and simq must export it.
final class FailingUITests: XCTestCase {
    func testDeliberateUIFailure() {
        let app = XCUIApplication()
        app.launch()
        XCTAssertTrue(app.staticTexts["no-such-element"].waitForExistence(timeout: 2), "deliberate UI failure for simq")
    }
}
