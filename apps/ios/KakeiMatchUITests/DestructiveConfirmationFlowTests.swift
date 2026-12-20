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

        let totalField = app.textFields["budget-overall-amount"]
        XCTAssertTrue(totalField.waitForExistence(timeout: 10))
        totalField.tap()
        totalField.typeText("90000")
        app.buttons["budget.save.default"].tap()
        XCTAssertTrue(app.staticTexts["予算を保存しました。"].waitForExistence(timeout: 5))

        let reset = app.buttons["budget.reset.default"]
        XCTAssertTrue(reset.waitForExistence(timeout: 5))
        reset.tap()
        XCTAssertTrue(app.alerts["予算を未設定に戻しますか？"].waitForExistence(timeout: 5), "確認なしに実行してはいけない")
        app.alerts.buttons["キャンセル"].tap()
        XCTAssertFalse(app.alerts.firstMatch.exists)
        XCTAssertEqual(totalField.value as? String, "90,000", "キャンセルでは予算を消さない")
        XCTAssertTrue(reset.exists)

        reset.tap()
        XCTAssertTrue(app.alerts["予算を未設定に戻しますか？"].waitForExistence(timeout: 5))
        app.alerts.buttons["未設定に戻す"].tap()
        let gone = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: reset)
        XCTAssertEqual(XCTWaiter.wait(for: [gone], timeout: 8), .completed, "確認後は未設定に戻り、戻すボタンも消える")
        app.terminate()
    }
}
