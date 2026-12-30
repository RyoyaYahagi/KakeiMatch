import XCTest

final class UXRevisionFlowTests: XCTestCase {
    @MainActor func testReceiptQuickAccountCanCancelWithoutLeavingDraft() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-UITestFixture", "receipt", "-ReceiptScenario", "result", "-AppleLanguages", "(ja)", "-AppleLocale", "ja_JP"]
        app.launch()
        XCTAssertTrue(app.buttons["add-record"].waitForExistence(timeout: 10))
        app.buttons["add-record"].tap()
        app.buttons["chooser.photo"].tap()
        let add = app.buttons["receipt.addAccount"]
        XCTAssertTrue(add.waitForExistence(timeout: 10))
        if !add.isHittable { app.swipeUp() }
        add.tap()
        XCTAssertTrue(app.textFields["quickAccount.name"].waitForExistence(timeout: 5))
        app.buttons["quickAccount.cancel"].tap()
        XCTAssertTrue(app.buttons["receipt.saveButton"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["receipt.itemsTab"].exists)
    }
}
