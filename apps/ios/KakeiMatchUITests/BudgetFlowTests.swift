import XCTest

final class BudgetFlowTests: XCTestCase {
    @MainActor private func launchBudget(_ appearance: String) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-UITestFixture", "migration", "-AppleLanguages", "(ja)", "-AppleLocale", "ja_JP"]
        app.launchEnvironment["KM_UI_TEST_APPEARANCE"] = appearance
        app.launch()
        app.buttons["settings-tab"].tap()
        app.buttons["settings.budget"].tap()
        XCTAssertTrue(app.staticTexts["budget.overview.title"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.textFields["budget-overall-amount"].exists, "予算の閲覧と編集を分ける")
        return app
    }

    @MainActor private func openEditor(_ mode: String, app: XCUIApplication) {
        let button = app.buttons["budget.mode." + mode]
        XCTAssertTrue(button.waitForExistence(timeout: 10))
        for _ in 0..<3 where !button.isHittable { app.swipeUp() }
        button.tap()
        XCTAssertTrue(app.staticTexts["budget-edit-month"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.textFields["budget-overall-amount"].waitForExistence(timeout: 10))
    }

    @MainActor private func capture(_ app: XCUIApplication, name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor func testBudgetInitialLightScreenshot() {
        continueAfterFailure = false
        let app = launchBudget("light")
        capture(app, name: "budget-initial-light")
        openEditor("default", app: app)
        capture(app, name: "budget-basic-editor-light")
        app.terminate()
    }

    @MainActor func testBudgetInitialDarkScreenshot() {
        continueAfterFailure = false
        let app = launchBudget("dark")
        capture(app, name: "budget-initial-dark")
        openEditor("default", app: app)
        capture(app, name: "budget-basic-editor-dark")
        app.terminate()
    }

    @MainActor func testHomeOpensBudgetSavesAndReflectsUpdatedTotal() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-UITestFixture", "empty", "-AppleLanguages", "(ja)", "-AppleLocale", "ja_JP"]
        app.launchEnvironment["KM_UI_TEST_APPEARANCE"] = "light"
        app.launch()

        let homeBudget = app.buttons["home.budget.setup"]
        XCTAssertTrue(homeBudget.waitForExistence(timeout: 10))
        homeBudget.tap()
        XCTAssertTrue(app.staticTexts["budget.overview.title"].waitForExistence(timeout: 8))
        XCTAssertFalse(app.textFields["budget-overall-amount"].exists)
        openEditor("monthly", app: app)
        let totalField = app.textFields["budget-overall-amount"]
        XCTAssertTrue(totalField.waitForExistence(timeout: 5))
        totalField.tap()
        totalField.typeText("90000")
        app.buttons["budget.save.monthly"].tap()
        XCTAssertTrue(app.staticTexts["予算を保存しました。"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["budget.overview.title"].exists)
        // Opening the editor again reads the saved amount, not the previous unsaved input.
        openEditor("monthly", app: app)
        XCTAssertEqual(totalField.value as? String, "90,000", "確定した予算欄は桁区切りで表示する")
        app.buttons["budget.editor.back"].tap()
        app.buttons["settings.back"].tap()
        app.buttons["home-tab"].tap()
        let updatedBudget = app.buttons.matching(NSPredicate(format: "label CONTAINS '90,000'")).firstMatch
        XCTAssertTrue(updatedBudget.waitForExistence(timeout: 8))
        app.terminate()
    }

    @MainActor func testBudgetValidationErrorKeepsFormAndAllowsRetry() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-UITestFixture", "empty", "-AppleLanguages", "(ja)", "-AppleLocale", "ja_JP"]
        app.launchEnvironment["KM_UI_TEST_APPEARANCE"] = "light"
        app.launch()

        let homeBudget = app.buttons["home.budget.setup"]
        XCTAssertTrue(homeBudget.waitForExistence(timeout: 10))
        homeBudget.tap()
        XCTAssertTrue(app.staticTexts["budget.overview.title"].waitForExistence(timeout: 8))
        XCTAssertFalse(app.textFields["budget-overall-amount"].exists)
        openEditor("monthly", app: app)

        let totalField = app.textFields["budget-overall-amount"]
        let saveButton = app.buttons["budget.save.monthly"]
        XCTAssertTrue(totalField.waitForExistence(timeout: 5))
        XCTAssertTrue(saveButton.waitForExistence(timeout: 5))

        // Saving with an empty total triggers a validation error while keeping the form visible.
        saveButton.tap()
        XCTAssertTrue(app.descendants(matching: .any)["budget.error"].waitForExistence(timeout: 5))
        XCTAssertTrue(totalField.exists)
        XCTAssertTrue(saveButton.exists)

        totalField.tap()
        totalField.typeText("90000")
        saveButton.tap()
        XCTAssertTrue(app.staticTexts["予算を保存しました。"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.descendants(matching: .any)["budget.error"].exists)
        app.terminate()
    }

    @MainActor func testUnsavedBudgetDraftSurvivesCancelAndDoesNotOverwriteSavedBudget() {
        continueAfterFailure = false
        let app = launchBudget("light")
        openEditor("monthly", app: app)
        let amount = app.textFields["budget-overall-amount"]
        let original = (amount.value as? String ?? "").filter(\.isNumber)
        amount.tap()
        amount.typeText("1")
        let edited = (amount.value as? String ?? "").filter(\.isNumber)
        XCTAssertNotEqual(edited, original)
        app.buttons["budget.editor.back"].tap()
        let confirmation = app.alerts["予算の入力を破棄しますか？"]
        XCTAssertTrue(confirmation.waitForExistence(timeout: 5))
        let keep = confirmation.buttons["入力に戻る"]
        XCTAssertTrue(keep.waitForExistence(timeout: 5))
        XCTAssertTrue(keep.isHittable, "キャンセルを外側タップで代用しない")
        XCTAssertTrue(confirmation.buttons["破棄する"].isHittable, "破棄は確認のボタンから実行する")
        keep.tap()
        XCTAssertTrue(confirmation.waitForNonExistence(timeout: 5))
        XCTAssertEqual((amount.value as? String ?? "").filter(\.isNumber), edited)
        app.buttons["home-tab"].tap()
        let discard = app.alerts.buttons["破棄する"]
        XCTAssertTrue(discard.waitForExistence(timeout: 5))
        discard.tap()
        app.buttons["settings-tab"].tap()
        app.buttons["settings.budget"].tap()
        openEditor("monthly", app: app)
        XCTAssertEqual((app.textFields["budget-overall-amount"].value as? String ?? "").filter(\.isNumber), original)
        app.terminate()
    }
}
