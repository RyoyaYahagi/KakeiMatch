import XCTest

final class HomeBottomInsetTests: XCTestCase {
    @MainActor
    func testHomeLastRecordClearsBottomNavigationInBothAppearances() {
        continueAfterFailure = false
        for appearance in ["light", "dark"] {
            let app = XCUIApplication()
            app.launchArguments = ["-UITestFixture", "migration", "-AppleLanguages", "(ja)", "-AppleLocale", "ja_JP"]
            app.launchEnvironment["KM_UI_TEST_APPEARANCE"] = appearance
            app.launch()

            let home = app.otherElements["home.screen"]
            XCTAssertTrue(home.waitForExistence(timeout: 10))
            // 「すべて見る」は見出しに移った。migrationの日時降順3件目を、本文末尾の測定点にする。
            XCTAssertTrue(app.buttons["home.monthRecords.all"].waitForExistence(timeout: 5))
            for _ in 0..<4 {
                app.scrollViews.firstMatch.swipeUp()
            }
            let previewRows = app.descendants(matching: .any).matching(
                NSPredicate(format: "identifier BEGINSWITH %@", "home.monthRecords.row."))
            XCTAssertEqual(previewRows.count, 3, "合成fixtureの最新3件が本文末尾に並ぶ")
            let lastElement = app.descendants(matching: .any)["home.monthRecords.row.fixture-transaction-008"]
            XCTAssertTrue(lastElement.waitForExistence(timeout: 5))
            XCTAssertTrue(lastElement.isHittable)
            let bottomGap = app.buttons["home-tab"].frame.minY - lastElement.frame.maxY
            XCTAssertGreaterThanOrEqual(bottomGap, 0)
            XCTAssertLessThanOrEqual(bottomGap, 48, "本文末尾に余分な安全領域が二重加算されないこと")
            capture(app, "home-bottom-\(appearance)")
            app.terminate()
        }
    }

    @MainActor
    private func capture(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
