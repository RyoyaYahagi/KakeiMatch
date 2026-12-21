import XCTest

/// Large-text checks for Issue #240. The fixed PWA sizes must not change at the
/// default content size; these tests only exercise accessibility sizes.
final class DynamicTypeLayoutTests: XCTestCase {
    @MainActor
    func testAccessibilityXLHomeRecordsEntryAndSettingsStayInsideScreen() throws {
        continueAfterFailure = false
        executionTimeAllowance = 180
        let app = makeApp(fixture: "migration")
        app.launch()
        let screen = app.windows.firstMatch

        XCTAssertTrue(app.otherElements["home.screen"].waitForExistence(timeout: 10))
        assertInside(app.staticTexts["home.monthly.expense"], screen: screen)
        assertTappable(app.buttons["home.month.previous"], screen: screen)
        assertTappable(app.buttons["home.month.next"], screen: screen)
        screenshot(app, named: "dynamic-type-xl-home")

        app.buttons["receipt-tab"].tap()
        XCTAssertTrue(app.otherElements["records.screen"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["records.accounts"].exists)
        assertTappable(app.buttons["records.search"], screen: screen)
        app.buttons["records.search"].tap()
        let filter = app.buttons["records.filter.all"]
        for _ in 0..<5 where !filter.isHittable { app.swipeUp(velocity: .slow) }
        assertTappable(filter, screen: screen)
        let searchBack = app.buttons["records.searchBack"]
        for _ in 0..<5 where !searchBack.isHittable { app.swipeDown(velocity: .slow) }
        assertTappable(searchBack, screen: screen)
        XCTAssertGreaterThanOrEqual(searchBack.frame.width, 43.5, "検索を閉じるタップ領域の幅が44pt未満です")
        searchBack.tap()
        XCTAssertTrue(searchBack.waitForNonExistence(timeout: 5), "検索を閉じると記録一覧へ戻る")
        app.swipeUp()
        let visibleRecords = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "records.row."))
            .allElementsBoundByIndex.prefix(6).filter {
                $0.isHittable
                    && $0.frame.minY >= screen.frame.minY
                    && $0.frame.maxY <= screen.frame.maxY
            }
        XCTAssertFalse(visibleRecords.isEmpty, "拡大時に画面内へ収まる記録行がありません")
        if let visibleRecord = visibleRecords.first { assertTappable(visibleRecord, screen: screen) }
        screenshot(app, named: "dynamic-type-xl-records")

        // The manual-entry form at this size is checked in AddButtonHitAreaTests, including
        // that its save button stays above the tab bar.
        app.buttons["settings-tab"].tap()
        XCTAssertTrue(app.otherElements["settings.screen"].waitForExistence(timeout: 10))
        assertTappable(app.buttons["settings-tab"], screen: screen)
        screenshot(app, named: "dynamic-type-xl-settings")
        let theme = app.buttons["settings.theme"]
        for _ in 0..<3 where !theme.isHittable { app.swipeUp() }
        assertTappable(theme, screen: screen)

#if KM_PERSONAL
        // (Only the personal builds have the Muse export; Release has no such row.)
        // The export page stacks each period label above its year and month pickers at
        // accessibility sizes, so the longest labels must still stay inside the screen.
        // The data section sits above 外観, which the previous step scrolled to.
        let advanced = app.buttons["settings.advanced"]
        for _ in 0..<8 where !advanced.isHittable { app.swipeUp(velocity: .slow) }
        assertHittable(advanced, screen: screen)
        advanced.tap()
        let museExport = app.buttons["settings.museExport"]
        for _ in 0..<5 where !museExport.isHittable { app.swipeDown(velocity: .slow) }
        assertTappable(museExport, screen: screen)
        museExport.tap()
        XCTAssertTrue(app.otherElements["museExport.screen"].waitForExistence(timeout: 10))
        // Settings pages share the shell's ScrollView, which keeps the offset of the list scrolled
        // above, so the page opens part-way down; scroll back to its title first.
        let title = app.staticTexts["museExport.title"]
        for _ in 0..<8 where title.frame.minY < screen.frame.minY { app.swipeDown(velocity: .slow) }
        assertInside(title, screen: screen)
        let fromYear = app.descendants(matching: .any)["museExport.fromYear"]
        let fromMonth = app.descendants(matching: .any)["museExport.fromMonth"]
        for _ in 0..<4 where !fromYear.isHittable { app.swipeUp(velocity: .slow) }
        assertTappable(fromYear, screen: screen)
        for _ in 0..<3 where !fromMonth.isHittable { app.swipeUp(velocity: .slow) }
        assertTappable(fromMonth, screen: screen)
        let exportButton = app.buttons["museExport.exportButton"]
        for _ in 0..<4 where !exportButton.isHittable { app.swipeUp(velocity: .slow) }
        assertTappable(exportButton, screen: screen)
        screenshot(app, named: "dynamic-type-xl-muse-export")
#endif

        // Keep the existing whole-screen XL journey, then check only the
        // search back target at the largest accessibility content size.
        app.terminate()
        assertSearchCloseAtAccessibilityXXXL()
    }

    @MainActor
    private func assertSearchCloseAtAccessibilityXXXL() {
        let app = makeApp(fixture: "migration", contentSizeCategory: "UICTContentSizeCategoryAccessibilityXXXL")
        app.launch()
        defer { app.terminate() }
        app.buttons["receipt-tab"].tap()
        XCTAssertTrue(app.otherElements["records.screen"].waitForExistence(timeout: 10))
        let search = app.buttons["records.search"]
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        for _ in 0..<5 where !search.isHittable { app.swipeUp(velocity: .slow) }
        XCTAssertTrue(search.isHittable)
        search.tap()
        let searchBack = app.buttons["records.searchBack"]
        XCTAssertTrue(searchBack.waitForExistence(timeout: 5))
        for _ in 0..<5 where !searchBack.isHittable { app.swipeDown(velocity: .slow) }
        assertTappable(searchBack, screen: app.windows.firstMatch)
        XCTAssertGreaterThanOrEqual(searchBack.frame.width, 43.5, "検索を閉じるタップ領域の幅が44pt未満です")
        searchBack.tap()
        XCTAssertTrue(searchBack.waitForNonExistence(timeout: 5))
    }

    @MainActor
    func testAccessibilityXLReceiptAndReconciliationStayInsideScreen() throws {
        continueAfterFailure = false
        executionTimeAllowance = 180
        let app = makeApp(fixture: "receipt", extraArguments: ["-ReceiptScenario", "result"])
        app.launch()
        let screen = app.windows.firstMatch

        XCTAssertTrue(app.otherElements["home.screen"].waitForExistence(timeout: 10))
        app.buttons["add-record"].tap()
        XCTAssertTrue(app.buttons["chooser.photo"].waitForExistence(timeout: 5))
        app.buttons["chooser.photo"].tap()
        XCTAssertTrue(app.otherElements["receipt.screen"].waitForExistence(timeout: 10))
        assertHittable(app.buttons["receipt.itemsTab"], screen: screen)
        assertTappable(app.buttons["receipt.saveButton"], screen: screen)
        assertAboveNavigation(app.buttons["receipt.saveButton"], app: app)
        app.swipeUp()
        assertTappable(app.textFields["receipt-amount"], screen: screen)
        screenshot(app, named: "dynamic-type-xl-receipt")

        app.terminate()
        let reconciliation = makeApp(fixture: "reconciliation")
        reconciliation.launch()
        XCTAssertTrue(reconciliation.otherElements["home.screen"].waitForExistence(timeout: 10))
        reconciliation.buttons["reconciliation-tab"].tap()
        XCTAssertTrue(reconciliation.otherElements["reconciliation.screen"].waitForExistence(timeout: 10))
        let reconciliationScreen = reconciliation.windows.firstMatch
        let operations = reconciliation.buttons["reconciliation.operations"]
        for _ in 0..<8 where !operations.isHittable { reconciliation.swipeUp(velocity: .slow) }
        XCTAssertFalse(reconciliation.buttons["reconciliation.runAgain"].exists)
        assertHittable(operations, screen: reconciliationScreen)
        operations.tap()
        let runAgain = reconciliation.buttons["reconciliation.runAgain"]
        for _ in 0..<8 where !runAgain.isHittable { reconciliation.swipeUp(velocity: .slow) }
        assertHittable(runAgain, screen: reconciliationScreen)
        let importer = reconciliation.buttons["reconciliation.importCsvButton"]
        for _ in 0..<8 where !importer.isHittable { reconciliation.swipeDown(velocity: .slow) }
        assertHittable(importer, screen: reconciliationScreen)
        assertTappable(reconciliation.buttons["reconciliation-tab"], screen: reconciliationScreen)
        screenshot(reconciliation, named: "dynamic-type-xl-reconciliation")
    }

    @MainActor
    private func makeApp(fixture: String, extraArguments: [String] = [],
                         contentSizeCategory: String = "UICTContentSizeCategoryAccessibilityXL") -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-UITestFixture", fixture, "-AppleLanguages", "(ja)", "-AppleLocale", "ja_JP"]
            + extraArguments + ["-UIPreferredContentSizeCategoryName", contentSizeCategory]
        app.launchEnvironment["KM_UI_TEST_APPEARANCE"] = "light"
        return app
    }

    @MainActor
    private func assertInside(_ element: XCUIElement, screen: XCUIElement,
                              file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(element.waitForExistence(timeout: 10), "要素がありません", file: file, line: line)
        XCTAssertGreaterThanOrEqual(element.frame.minX, screen.frame.minX - 1, "左にはみ出しています: \(element)", file: file, line: line)
        XCTAssertLessThanOrEqual(element.frame.maxX, screen.frame.maxX + 1, "右にはみ出しています: \(element)", file: file, line: line)
        XCTAssertGreaterThanOrEqual(element.frame.minY, screen.frame.minY - 1, "上にはみ出しています: \(element)", file: file, line: line)
        XCTAssertLessThanOrEqual(element.frame.maxY, screen.frame.maxY + 1, "下にはみ出しています: \(element)", file: file, line: line)
    }

    @MainActor
    private func assertTappable(_ element: XCUIElement, screen: XCUIElement,
                                file: StaticString = #filePath, line: UInt = #line) {
        assertInside(element, screen: screen, file: file, line: line)
        XCTAssertTrue(element.isHittable, "タップできません: \(element)", file: file, line: line)
        XCTAssertGreaterThanOrEqual(element.frame.height, 43.5, "タップ領域が44pt未満です: \(element)", file: file, line: line)
    }

    @MainActor
    private func assertHittable(_ element: XCUIElement, screen: XCUIElement,
                                file: StaticString = #filePath, line: UInt = #line) {
        assertInside(element, screen: screen, file: file, line: line)
        XCTAssertTrue(element.isHittable, "タップできません: \(element)", file: file, line: line)
    }

    @MainActor
    private func assertAboveNavigation(_ element: XCUIElement, app: XCUIApplication,
                                       file: StaticString = #filePath, line: UInt = #line) {
        let navigation = app.buttons["home-tab"]
        XCTAssertTrue(navigation.waitForExistence(timeout: 5), file: file, line: line)
        XCTAssertLessThanOrEqual(element.frame.maxY, navigation.frame.minY + 1,
                                 "下部ナビと重なっています", file: file, line: line)
    }

    @MainActor
    private func screenshot(_ app: XCUIApplication, named name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
    // MARK: 診断テキスト（アプリ情報）

    /// 診断テキスト（`.system(.caption, design: .monospaced)`）は、固定サイズではなく、文字サイズの設定に追従する。
    /// 標準（L）と最大（AX5）で開いて、AX5 では横に切れず、高さが大きくなる（固定サイズのままなら同じ高さのまま）ことを確かめる。
    @MainActor
    func testAccessibilityXXXLDiagnosticTextScalesAndStaysInsideScreen() throws {
        continueAfterFailure = false
        executionTimeAllowance = 240
        let regular = diagnosticPreviewMetrics(sizeCategory: "UICTContentSizeCategoryL")
        let largest = diagnosticPreviewMetrics(sizeCategory: "UICTContentSizeCategoryAccessibilityXXXL")
        XCTAssertTrue(regular.insideWidth, "標準の文字サイズで診断テキストが横にはみ出しています")
        XCTAssertTrue(largest.insideWidth, "AX5 で診断テキストが横に切れています")
        XCTAssertGreaterThan(largest.height, regular.height * 1.5,
                             "AX5 で診断テキストが拡大されていません（標準 \(regular.height)pt、AX5 \(largest.height)pt）")
    }

    /// 設定のアプリ情報で「診断内容を確認する」を開き、診断テキストの高さと、横に画面へ収まっているかを返す。
    @MainActor
    private func diagnosticPreviewMetrics(sizeCategory: String) -> (height: CGFloat, insideWidth: Bool) {
        let app = XCUIApplication()
        app.launchArguments = ["-UITestFixture", "migration", "-AppleLanguages", "(ja)", "-AppleLocale", "ja_JP",
                               "-UIPreferredContentSizeCategoryName", sizeCategory]
        app.launchEnvironment["KM_UI_TEST_APPEARANCE"] = "light"
        app.launch()
        defer { app.terminate() }
        let screen = app.windows.firstMatch
        XCTAssertTrue(app.otherElements["home.screen"].waitForExistence(timeout: 10))
        app.buttons["settings-tab"].tap()
        XCTAssertTrue(app.otherElements["settings.screen"].waitForExistence(timeout: 10))
        let about = app.buttons["settings.appInfo"]
        for _ in 0..<10 where !about.isHittable { app.swipeUp(velocity: .slow) }
        XCTAssertTrue(about.isHittable, "アプリ情報へ進めません")
        about.tap()
        XCTAssertTrue(app.staticTexts["settings-page-app-title"].waitForExistence(timeout: 10))
        // 開閉の見出しは、要素の種類（ボタン・文字）に依存せず、ラベルで探す。
        let disclosure = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "診断内容を確認する")).firstMatch
        for _ in 0..<10 where !(disclosure.exists && disclosure.isHittable) { app.swipeUp(velocity: .slow) }
        XCTAssertTrue(disclosure.isHittable, "診断内容の開閉に届きません")
        disclosure.tap()
        // 診断テキストの識別子 `diagnostics-preview` は、開閉の `DisclosureGroup` の識別子（`diagnostics-disclosure`）に
        // 上書きされて階層に出ない（中のボタンも同じ）。そのため、診断テキストの中身（JSON の `appVersion`）で探す。
        let preview = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "\"appVersion\"")).firstMatch
        guard preview.waitForExistence(timeout: 10) else {
            XCTFail("診断テキストが開きません（\(sizeCategory)）\n\(app.debugDescription)")
            return (0, false)
        }
        let frame = preview.frame
        return (frame.height, frame.minX >= screen.frame.minX - 1 && frame.maxX <= screen.frame.maxX + 1)
    }
}
