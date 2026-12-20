import XCTest

final class MoneyForwardFlowTests: XCTestCase {
    @MainActor private func capture(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor func testMoneyForwardImportScreenshotsLightAndDark() {
        for appearance in ["light", "dark"] {
            let app = XCUIApplication()
            app.launchArguments = [
                "-UITestFixture", "migration", "-MoneyForwardScenario", "sample",
                "-AppleLanguages", "(ja)", "-AppleLocale", "ja_JP",
            ]
            app.launchEnvironment["KM_UI_TEST_APPEARANCE"] = appearance
            app.launch()
            app.buttons["settings-tab"].tap()
            let advanced = app.buttons["settings.advanced"]
            for _ in 0..<6 where !advanced.isHittable { app.swipeUp(velocity: .slow) }
            XCTAssertTrue(advanced.isHittable)
            advanced.tap()
            let entry = app.buttons["settings.moneyforward"]
            for _ in 0..<6 where !entry.isHittable { app.swipeUp(velocity: .slow) }
            XCTAssertTrue(entry.isHittable)
            entry.tap()
            XCTAssertTrue(app.staticTexts["moneyforward.title"].waitForExistence(timeout: 10))
            XCTAssertTrue(app.buttons["moneyforward.preview"].waitForExistence(timeout: 10))
            capture(app, "moneyforward-mapping-\(appearance)")
            app.buttons["moneyforward.preview"].tap()
            XCTAssertTrue(app.staticTexts["取り込み前の確認"].waitForExistence(timeout: 10))
            app.scrollViews.firstMatch.swipeDown()
            capture(app, "moneyforward-preview-\(appearance)")
            app.buttons["moneyforward.back"].tap()
            XCTAssertTrue(app.buttons["settings.moneyforward"].waitForExistence(timeout: 10))
            app.terminate()
        }
    }

    @MainActor func testGuestStartDialogScreenshotsLightAndDark() {
        continueAfterFailure = false
        for appearance in ["light", "dark"] {
            let app = XCUIApplication()
            app.launchArguments = [
                "-UITestFixture", "migration", "-MoneyForwardScenario", "guestStart",
                "-AppleLanguages", "(ja)", "-AppleLocale", "ja_JP",
            ]
            app.launchEnvironment["KM_UI_TEST_APPEARANCE"] = appearance
            app.launch()
            app.buttons["settings-tab"].tap()
            let advanced = app.buttons["settings.advanced"]
            for _ in 0..<6 where !advanced.isHittable { app.swipeUp(velocity: .slow) }
            XCTAssertTrue(advanced.isHittable)
            advanced.tap()
            let entry = app.buttons["settings.moneyforward"]
            for _ in 0..<6 where !entry.isHittable { app.swipeUp(velocity: .slow) }
            XCTAssertTrue(entry.isHittable)
            entry.tap()
            XCTAssertTrue(app.descendants(matching: .any)["moneyforward.guestStart"].waitForExistence(timeout: 10))
            XCTAssertTrue(app.staticTexts["確認しています"].exists)
            XCTAssertTrue(app.buttons["moneyforward.guestStartCancel"].exists)
            capture(app, "moneyforward-guest-start-\(appearance)")
            app.terminate()
        }
    }
}
