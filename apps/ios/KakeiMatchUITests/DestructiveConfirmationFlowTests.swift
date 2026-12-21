import XCTest

/// P0-6: 予算のリセットが確認なしに即実行されないこと、キャンセルで予算が残ることを実画面で確かめる。定期登録の取り消し（P0-5）は RecurringFlowTests。
final class DestructiveConfirmationFlowTests: XCTestCase {
    @MainActor func testBudgetResetAsksBeforeClearingAndCancelKeepsBudget() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-UITestFixture", "empty", "-AppleLanguages", "(ja)", "-AppleLocale", "ja_JP"]
        app.launchEnvironment["KM_UI_TEST_APPEARANCE"] = "light"
        app.launch()
        app.buttons["settings-tab"].tap()
        app.buttons["settings.budget"].tap()
        let overview = app.staticTexts["budget.overview.title"]
        openBasicEditor(app)

        let totalField = app.textFields["budget-overall-amount"]
        XCTAssertTrue(totalField.waitForExistence(timeout: 10))
        totalField.tap()
        totalField.typeText("90000")
        tapVisible(app.buttons["budget.save.default"], in: app)
        XCTAssertTrue(app.staticTexts["予算を保存しました。"].waitForExistence(timeout: 5))
        XCTAssertTrue(overview.waitForExistence(timeout: 5), "保存後は予算概要に戻る")
        openBasicEditor(app)
        XCTAssertEqual(totalField.value as? String, "90,000", "保存した基本予算を編集画面に読み直す")

        let reset = app.buttons["budget.reset.default"]
        let confirmation = app.alerts["予算を未設定に戻しますか？"]
        tapVisible(reset, in: app)
        XCTAssertTrue(confirmation.waitForExistence(timeout: 5), "確認なしに実行してはいけない")
        confirmation.buttons["キャンセル"].tap()
        XCTAssertTrue(confirmation.waitForNonExistence(timeout: 5))
        XCTAssertEqual(totalField.value as? String, "90,000", "キャンセルでは予算を消さない")
        XCTAssertTrue(reset.exists)

        tapVisible(reset, in: app)
        XCTAssertTrue(confirmation.waitForExistence(timeout: 5))
        confirmation.buttons["未設定に戻す"].tap()
        XCTAssertTrue(overview.waitForExistence(timeout: 8), "確定すると予算概要に戻る")
        XCTAssertFalse(app.staticTexts["budget.overview.default"].exists, "確認した後にだけ基本予算が消える")
        openBasicEditor(app)
        XCTAssertFalse(reset.exists, "未設定なら編集画面に戻してもリセットが表示されない")
        app.terminate()
    }

    @MainActor private func openBasicEditor(_ app: XCUIApplication) {
        XCTAssertTrue(app.staticTexts["budget.overview.title"].waitForExistence(timeout: 10))
        tapVisible(app.buttons["budget.mode.default"], in: app)
        XCTAssertTrue(app.staticTexts["budget-edit-month"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.textFields["budget-overall-amount"].waitForExistence(timeout: 10))
    }

    @MainActor private func tapVisible(_ button: XCUIElement, in app: XCUIApplication) {
        XCTAssertTrue(button.waitForExistence(timeout: 5), button.identifier)
        for _ in 0..<4 where !button.isHittable { app.swipeUp() }
        for _ in 0..<5 where !button.isHittable { app.swipeDown() }
        XCTAssertTrue(button.isHittable, button.identifier)
        button.tap()
    }
}
