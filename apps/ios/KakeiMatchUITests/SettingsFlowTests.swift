import XCTest

final class SettingsFlowTests: XCTestCase {
    @MainActor private func launch(_ appearance: String, fixture: String = "migration") -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-UITestFixture", fixture, "-AppleLanguages", "(ja)", "-AppleLocale", "ja_JP"]
        app.launchEnvironment["KM_UI_TEST_APPEARANCE"] = appearance
        app.launch()
        XCTAssertTrue(app.buttons["settings-tab"].waitForExistence(timeout: 10))
        app.buttons["settings-tab"].tap()
        XCTAssertTrue(app.buttons["settings.theme"].waitForExistence(timeout: 5))
        return app
    }

    @MainActor private func openAdvanced(_ app: XCUIApplication) {
        let advanced = app.buttons["settings.advanced"]
        for _ in 0..<5 where !advanced.isHittable { app.swipeUp(velocity: .slow) }
        XCTAssertTrue(advanced.isHittable)
        advanced.tap()
        XCTAssertTrue(app.staticTexts["settings.advanced.title"].waitForExistence(timeout: 5))
    }

    @MainActor func testFamilySettingsKeepsBackupSeparateFromPhotoAndMigration() {
        continueAfterFailure = false
        let app = launch("light")
        XCTAssertTrue(app.buttons["settings.backup"].exists)
        XCTAssertTrue(app.buttons["settings.accounts"].exists)
        XCTAssertFalse(app.buttons["settings.aiUsage"].exists)
        XCTAssertFalse(app.buttons["settings.moneyforward"].exists)
        XCTAssertFalse(app.buttons["settings.relay"].exists)
        openAdvanced(app)
        XCTAssertTrue(app.buttons["settings.moneyforward"].exists)
        XCTAssertTrue(app.buttons["settings.categoryRules"].exists)
        XCTAssertTrue(app.buttons["settings.reconciliationAutoMatch"].exists)
#if KM_PERSONAL
        XCTAssertTrue(app.buttons["settings.relay"].exists)
#else
        XCTAssertFalse(app.buttons["settings.relay"].exists)
#endif
        let photo = app.buttons["settings.photoPrivacy"]
        for _ in 0..<4 where !photo.isHittable { app.swipeDown(velocity: .slow) }
        XCTAssertTrue(photo.isHittable)
        photo.tap()
        XCTAssertTrue(app.buttons["settings.aiUsage"].waitForExistence(timeout: 5))
        let masking = app.switches["settings.receiptMasking"]
        XCTAssertTrue(masking.exists)
        XCTAssertEqual(masking.value as? String, "1")
        for _ in 0..<4 where !masking.isHittable { app.swipeUp(velocity: .slow) }
        masking.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        let confirmation = app.alerts["レシートのマスキングをオフにしますか？"]
        XCTAssertTrue(confirmation.waitForExistence(timeout: 5))
        confirmation.buttons["キャンセル"].tap()
        XCTAssertEqual(masking.value as? String, "1", "キャンセルだけでは保存済みの設定を変更しない")
        app.terminate()
    }

    @MainActor private func capture(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "settings-" + name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor func testThemeSelectionUpdatesRowAndSettingsNavigation() {
        continueAfterFailure = false
        let app = launch("light")
        capture(app, "initial-light")

        let theme = app.buttons["settings.theme"]
        for _ in 0..<3 where !theme.isHittable { app.swipeUp() }
        theme.tap()
        XCTAssertTrue(app.staticTexts["settings-page-theme-title"].waitForExistence(timeout: 5))
        let preferencePicker = app.descendants(matching: .any)["theme-preference"]
        XCTAssertTrue(preferencePicker.waitForExistence(timeout: 5))
        preferencePicker.tap()
        let lightOption = app.buttons["ライト"]
        XCTAssertTrue(lightOption.waitForExistence(timeout: 5))
        lightOption.tap()
        XCTAssertTrue(app.buttons["settings.back"].waitForExistence(timeout: 5))
        capture(app, "theme-light")
        app.buttons["settings.back"].tap()
        XCTAssertTrue(app.staticTexts["theme-row-value"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.buttons["settings.theme"].label.contains("ライト"), true)
        app.terminate()
    }

    @MainActor func testAppInformationOpensAndReturnsToSettings() {
        continueAfterFailure = false
        for appearance in ["light", "dark"] {
            let app = launch(appearance)
            let about = app.buttons["settings.appInfo"]
            for _ in 0..<4 where !about.isHittable { app.swipeUp() }
            XCTAssertTrue(about.waitForExistence(timeout: 5))
            about.tap()
            XCTAssertTrue(app.staticTexts["settings-page-app-title"].waitForExistence(timeout: 5))
            XCTAssertTrue(app.staticTexts["app-info-version"].exists)
            XCTAssertTrue(app.descendants(matching: .any)["settings.privacyPolicy"].exists)
            XCTAssertTrue(app.descendants(matching: .any)["settings.supportEmail"].exists)
            XCTAssertTrue(app.staticTexts["端末内の診断"].exists)
            XCTAssertTrue(app.staticTexts["オープンソースライセンス"].exists)
            XCTAssertTrue(app.descendants(matching: .any)["Actual Budget"].firstMatch.exists)
            XCTAssertFalse(app.staticTexts["ライセンスを読み込めませんでした。"].exists)
            capture(app, "about-" + appearance)
            app.buttons["settings.back"].tap()
            XCTAssertTrue(app.buttons["settings.theme"].waitForExistence(timeout: 5))
            app.terminate()
        }
    }

    @MainActor func testGuestCanReachPolicyAndSupportFromSettings() {
        continueAfterFailure = false
        let app = launch("light")
        XCTAssertFalse(app.buttons["settings.contact"].exists)
        let about = app.buttons["settings.appInfo"]
        for _ in 0..<4 where !about.isHittable { app.swipeUp() }
        about.tap()
        let policy = app.descendants(matching: .any)["settings.privacyPolicy"]
        let support = app.descendants(matching: .any)["settings.supportEmail"]
        XCTAssertTrue(policy.waitForExistence(timeout: 5))
        XCTAssertTrue(support.exists)
        XCTAssertTrue(policy.isHittable)
        XCTAssertTrue(support.isHittable)
        XCTAssertEqual(policy.label, "プライバシーポリシー")
        XCTAssertEqual(support.label, "サポートへメールする")
        capture(app, "guest-policy-support")
        app.terminate()
    }

    @MainActor func testDarkSettingsRootScreenshot() {
        continueAfterFailure = false
        let app = launch("dark")
        capture(app, "initial-dark")
        XCTAssertTrue(app.staticTexts["設定"].exists)
        XCTAssertTrue(app.buttons["settings.theme"].exists)
        app.terminate()
    }

#if KM_PERSONAL
    @MainActor func testReconciliationAnalyticsRecordingToggleUpdatesRowValue() {
        continueAfterFailure = false
        let app = launch("light", fixture: "reconciliation")
        openAdvanced(app)

        let toggle = app.switches["settings.reconciliationAnalytics.recording"]
        let row = app.buttons["settings.reconciliationAnalytics"]
        for _ in 0..<4 where !toggle.isHittable || !row.isHittable { app.swipeUp() }
        XCTAssertTrue(app.staticTexts["分析用データ"].exists)
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        XCTAssertEqual(toggle.value as? String, "1")
        XCTAssertTrue(row.label.contains("記録中"))

        toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        XCTAssertEqual(toggle.value as? String, "0")
        XCTAssertTrue(row.label.contains("停止中"))

        toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        XCTAssertEqual(toggle.value as? String, "1")
        XCTAssertTrue(row.label.contains("記録中"))

        app.terminate()
    }

    @MainActor func testReconciliationAnalyticsSectionAndPageShowSummaryExportsAndTestReplay() {
        continueAfterFailure = false
        let app = launch("light", fixture: "reconciliation")
        openAdvanced(app)

        let row = app.buttons["settings.reconciliationAnalytics"]
        for _ in 0..<4 where !row.isHittable { app.swipeUp() }
        XCTAssertTrue(app.staticTexts["分析用データ"].exists)
        XCTAssertTrue(app.staticTexts["端末内だけに保存します。自動では送りません。"].exists)
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        row.tap()

        XCTAssertTrue(app.staticTexts["reconciliationAnalytics.title"].waitForExistence(timeout: 5))
        let prefixes = [
            "保存した照合：",
            "分析対象の明細：",
            "1位の採用率：",
            "候補なし率：",
            "候補の却下：",
            "反映の失敗率：",
        ]
        for prefix in prefixes {
            let predicate = NSPredicate(format: "label BEGINSWITH %@", prefix)
            XCTAssertTrue(app.staticTexts.matching(predicate).firstMatch.waitForExistence(timeout: 5), prefix)
        }
        XCTAssertTrue(app.buttons["reconciliation.analysis.exportAnonymous"].exists)
        XCTAssertTrue(app.buttons["reconciliation.analysis.exportDetailed"].exists)
        XCTAssertTrue(app.staticTexts["テスト再照合"].exists)

        let testReplay = app.buttons["reconciliation.analysis.testReplay"]
        for _ in 0..<4 where !testReplay.isHittable { app.swipeUp() }
        XCTAssertTrue(testReplay.waitForExistence(timeout: 5))
        testReplay.tap()

        XCTAssertTrue(app.staticTexts["reconciliation.analysis.testStatus"].waitForExistence(timeout: 10))
        let testAnonymous = app.buttons["reconciliation.analysis.exportTestAnonymous"]
        let testDetailed = app.buttons["reconciliation.analysis.exportTestDetailed"]
        for _ in 0..<4 where !testDetailed.isHittable { app.swipeUp() }
        XCTAssertTrue(testAnonymous.waitForExistence(timeout: 5))
        XCTAssertTrue(testDetailed.waitForExistence(timeout: 5))

        for _ in 0..<4 where !app.buttons["settings.back"].isHittable { app.swipeDown() }
        app.buttons["settings.back"].tap()
        XCTAssertTrue(app.staticTexts["settings.advanced.title"].waitForExistence(timeout: 5))
        app.buttons["settings.back"].tap()
        XCTAssertTrue(app.buttons["settings.theme"].waitForExistence(timeout: 5))
        app.terminate()
    }
#endif
}
