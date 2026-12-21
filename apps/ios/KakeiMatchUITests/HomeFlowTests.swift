import XCTest

final class HomeFlowTests: XCTestCase {
    @MainActor
    func testHomeReferenceStatesInLightAndDark() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        let states = [
            (fixture: "populated", name: "populated"),
            (fixture: "empty", name: "empty"),
            (fixture: "reconciliation", name: "attention"),
            (fixture: "budget-warning", name: "budget-warning"),
        ]
        var launched = false
        for appearance in ["light", "dark"] {
            for state in states {
                if launched { app.terminate() }
                app.launchArguments = ["-AppleLanguages", "(ja)", "-AppleLocale", "ja_JP", "-UITestFixture", state.fixture]
                app.launchEnvironment["KM_UI_TEST_APPEARANCE"] = appearance
                app.launch()
                launched = true
                XCTAssertTrue(app.otherElements["home.screen"].waitForExistence(timeout: 10), state.fixture)
                XCTAssertTrue(app.descendants(matching: .any)["home.monthly.expense"].waitForExistence(timeout: 10))
                if state.fixture == "reconciliation" {
                    XCTAssertTrue(app.staticTexts["home.attention.count"].waitForExistence(timeout: 5))
                }
                let attachment = XCTAttachment(screenshot: app.screenshot())
                attachment.name = "home-\(state.name)-\(appearance)"
                attachment.lifetime = .keepAlways
                add(attachment)
                if state.fixture == "reconciliation" {
                    let categories = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "home.category.slice.")).firstMatch
                    bringIntoView(categories, app: app)
                    XCTAssertTrue(categories.isHittable)
                    XCTAssertLessThan(categories.frame.maxY, app.buttons["home-tab"].frame.minY)
                    let scrolled = XCTAttachment(screenshot: app.screenshot())
                    scrolled.name = "home-attention-scrolled-\(appearance)"
                    scrolled.lifetime = .keepAlways
                    add(scrolled)
                }
            }
        }
    }

    @MainActor
    func testMonthSwitchAndCategoryDisclosureStayReachableAboveNavigation() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(ja)", "-AppleLocale", "ja_JP", "-UITestFixture", "populated"]
        app.launchEnvironment["KM_UI_TEST_APPEARANCE"] = "light"
        app.launch()
        XCTAssertTrue(app.buttons["home.month.previous"].waitForExistence(timeout: 10))
        app.buttons["home.month.previous"].tap()
        XCTAssertTrue(app.buttons["home.month.current"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["この月の支出はありません。"].waitForExistence(timeout: 5))
        app.buttons["home.month.current"].tap()
        let food = app.buttons["home.category.slice.fixture-category-0"]
        bringIntoView(food, app: app)
        XCTAssertTrue(food.isHittable)
        XCTAssertLessThan(food.frame.maxY, app.buttons["home-tab"].frame.minY)
        food.tap()
        expectRecordsSearch(app, category: "食費", "年月を切り替えた後の凡例")
        XCTAssertEqual(app.buttons["records.chip.start"].label, "期間：10/01〜10/31")
    }

    @MainActor
    func testAttentionOpensReconciliation() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(ja)", "-AppleLocale", "ja_JP", "-UITestFixture", "reconciliation"]
        app.launchEnvironment["KM_UI_TEST_APPEARANCE"] = "light"
        app.launch()
        XCTAssertTrue(app.buttons["home.attention.open"].waitForExistence(timeout: 10))
        let heading = app.staticTexts["home.attention.count"]
        XCTAssertTrue(heading.waitForExistence(timeout: 5))
        XCTAssertTrue(heading.label.contains("確認することが"))
        let count = heading.label.filter(\.isNumber)
        XCTAssertFalse(count.isEmpty)
        let tab = app.buttons["reconciliation-tab"]
        // ナビはバッジをaccessibilityValueではなくラベルで通知する。
        let expectedLabel = "確認（確認が必要 \(count)件）"
        let matchesHome = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", expectedLabel), object: tab)
        XCTAssertEqual(XCTWaiter.wait(for: [matchesHome], timeout: 5), .completed,
                       "確認タブとホームの件数が一致: 期待「\(expectedLabel)」、実際「\(tab.label)」")
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH %@", "home.attention.row.")).firstMatch.exists)
        XCTAssertEqual(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "は一致しています")).count, 0)
        XCTAssertFalse(app.descendants(matching: .any)["home.matched"].exists)
        XCTAssertFalse(app.buttons["reconciliation.importCsvButton"].exists)
        app.buttons["home.attention.open"].tap()
        XCTAssertTrue(app.otherElements["reconciliation.screen"].waitForExistence(timeout: 5))
    }

    // MARK: カテゴリから絞り込んだ記録検索
    @MainActor private func launchFixture(_ fixture: String = "populated") -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(ja)", "-AppleLocale", "ja_JP", "-UITestFixture", fixture]
        app.launchEnvironment["KM_UI_TEST_APPEARANCE"] = "light"
        app.launch()
        XCTAssertTrue(app.buttons["home.monthly.income"].waitForExistence(timeout: 10))
        return app
    }
    @MainActor private func launchPopulated() -> XCUIApplication { launchFixture("populated") }
    /// 画面の下にあれば上へ、上にあれば下へスクロールして、タップできる位置に出す。
    /// 下部ナビ（浮いたバー）の下に隠れた位置ではタップがナビに当たるため、ナビの上に見えるまで送る。
    @MainActor private func bringIntoView(_ element: XCUIElement, app: XCUIApplication) {
        XCTAssertTrue(element.waitForExistence(timeout: 10), element.identifier)
        let navTop = app.buttons["home-tab"].frame.minY
        func isClearOfNavigation() -> Bool { element.isHittable && element.frame.maxY < navTop - 8 }
        for _ in 0..<8 {
            if isClearOfNavigation() { return }
            app.swipeUp()
        }
        for _ in 0..<16 {
            if isClearOfNavigation() { return }
            app.swipeDown()
        }
    }
    /// 記録の検索が、そのカテゴリの条件で開くことを確認する。
    /// 検索画面の識別子 `records.searchScreen` は、記録画面の中では階層に出ないため、「検索を閉じる」と条件のチップで確かめる。
    /// 開かないときは、そのときの画面の階層を失敗の内容に残す。
    @MainActor private func expectRecordsSearch(_ app: XCUIApplication, category: String, _ context: String) {
        guard app.buttons["records.searchBack"].waitForExistence(timeout: 10) else {
            XCTFail("\(context): 記録の検索が開かない。records.screen=\(app.otherElements["records.screen"].exists) home.screen=\(app.otherElements["home.screen"].exists)\n\(app.debugDescription)")
            return
        }
        XCTAssertEqual(app.buttons["records.chip.category"].label, "カテゴリ：\(category)", "\(context): カテゴリの条件")
    }
    @MainActor private func tapInView(_ element: XCUIElement, app: XCUIApplication) {
        bringIntoView(element, app: app)
        element.tap()
    }
    @MainActor private func openCategory(_ id: String, app: XCUIApplication) {
        tapInView(app.buttons["home.category.slice.fixture-category-\(id)"], app: app)
    }

    @MainActor private func searchRow(_ app: XCUIApplication, _ transaction: String) -> XCUIElement {
        app.buttons["records.row.fixture-transaction-\(transaction)"]
    }

    @MainActor
    func testCategoryRowOpensItsRecordsInPlaceAndOnlyOneStaysOpen() throws {
        continueAfterFailure = false
        let app = launchPopulated()
        XCTAssertFalse(app.buttons["home.categories.all"].exists, "ホームに記録一覧を展開しない")
        openCategory("0", app: app)
        expectRecordsSearch(app, category: "食費", "食費")
        XCTAssertEqual(app.buttons["records.chip.start"].label, "期間：10/01〜10/31")
        let rows = ["009", "008", "004"].map { searchRow(app, $0) }
        for row in rows { XCTAssertTrue(row.waitForExistence(timeout: 5), row.identifier) }
        XCTAssertLessThan(rows[0].frame.minY, rows[1].frame.minY)
        XCTAssertLessThan(rows[1].frame.minY, rows[2].frame.minY)
        XCTAssertFalse(searchRow(app, "010").exists, "他カテゴリは混ざらない")
        app.buttons["home-tab"].tap()
        openCategory("9", app: app)
        expectRecordsSearch(app, category: "通信", "次に通信を選択")
        XCTAssertTrue(searchRow(app, "010").waitForExistence(timeout: 5))
        XCTAssertFalse(searchRow(app, "009").exists, "前のカテゴリ条件は残らない")
        app.terminate()
    }

    @MainActor
    func testLegendOpensAllCategoriesAndTheCategoryRow() throws {
        continueAfterFailure = false
        let app = launchPopulated()
        XCTAssertFalse(app.buttons["home.category.row.fixture-category-9"].exists)
        openCategory("9", app: app)
        expectRecordsSearch(app, category: "通信", "凡例")
        XCTAssertTrue(searchRow(app, "010").waitForExistence(timeout: 5))
        XCTAssertTrue(searchRow(app, "010").isHittable)
        app.terminate()
    }

    @MainActor
    func testCategoryLinkAndRecordRowOpenTheRecordsSearch() throws {
        continueAfterFailure = false
        let app = launchFixture("home-category-overflow")
        openCategory("0", app: app)
        expectRecordsSearch(app, category: "食費", "カテゴリに11件ある場合")
        let count = app.staticTexts["transaction-search-count"]
        XCTAssertTrue(count.waitForExistence(timeout: 5))
        let result = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label CONTAINS %@", "11"), object: count)
        XCTAssertEqual(XCTWaiter.wait(for: [result], timeout: 5), .completed, "ホームのプレビュー上限で検索を切らない")
        app.terminate()

        let again = launchPopulated()
        openCategory("13", app: again)
        expectRecordsSearch(again, category: "水道・光熱", "カテゴリに1件ある場合")
        XCTAssertTrue(searchRow(again, "001").waitForExistence(timeout: 5))
        XCTAssertFalse(searchRow(again, "009").exists)
        again.terminate()
    }

    @MainActor
    func testMonthSwitchClosesTheOpenCategory() throws {
        continueAfterFailure = false
        let app = launchPopulated()
        openCategory("0", app: app)
        expectRecordsSearch(app, category: "食費", "10月")
        app.buttons["home-tab"].tap()
        tapInView(app.buttons["home.month.previous"], app: app)
        XCTAssertTrue(app.staticTexts["この月の支出はありません。"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["home.category.slice.fixture-category-0"].exists)
        tapInView(app.buttons["home.month.current"], app: app)
        XCTAssertTrue(app.staticTexts["この月の支出はありません。"].waitForNonExistence(timeout: 5))
        XCTAssertFalse(app.buttons["records.searchBack"].exists, "以前の検索はホームに表示しない")
        openCategory("0", app: app)
        XCTAssertEqual(app.buttons["records.chip.start"].label, "期間：10/01〜10/31")
        app.terminate()
    }

    @MainActor
    func testIncomeDetailsUsesSelectedMonthAndIncomeOnlyRecordSearch() {
        continueAfterFailure = false
        let app = launchPopulated()
        app.buttons["home.monthly.income"].tap()
        let total = app.staticTexts["home.income.total"]
        XCTAssertTrue(total.waitForExistence(timeout: 5))
        let category = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "home.income.category.")).firstMatch
        tapInView(category, app: app)
        XCTAssertTrue(app.buttons["records.searchBack"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.buttons["records.chip.start"].label, "期間：10/01〜10/31")
        XCTAssertTrue(app.buttons["records.filter.income"].isSelected)
        XCTAssertTrue(searchRow(app, "006").waitForExistence(timeout: 5))
        XCTAssertFalse(searchRow(app, "010").exists)
        app.buttons["home-tab"].tap()
        if app.buttons["home.income.back"].exists { app.buttons["home.income.back"].tap() }
        tapInView(app.buttons["home.month.previous"], app: app)
        app.buttons["home.monthly.income"].tap()
        XCTAssertTrue(app.staticTexts["この月の収入はありません。"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "home.income.category.")).firstMatch.exists)
        app.terminate()
    }

    // MARK: その月の記録

    @MainActor private func expectMonthRecordsSearch(_ app: XCUIApplication, period: String, _ context: String) {
        guard app.buttons["records.searchBack"].waitForExistence(timeout: 10) else {
            XCTFail("\(context): 記録の検索が開かない。records.screen=\(app.otherElements["records.screen"].exists) home.screen=\(app.otherElements["home.screen"].exists)\n\(app.debugDescription)")
            return
        }
        XCTAssertEqual(app.buttons["records.chip.start"].label, "期間：\(period)", "\(context): 期間の条件")
        XCTAssertEqual(app.buttons["records.chip.category"].label, "カテゴリ", "\(context): カテゴリ未指定")
    }

    @MainActor
    func testMonthRecordsHeadingFollowsMonthSwitchAndEmptyMonth() throws {
        continueAfterFailure = false
        let app = launchPopulated()
        let heading = app.staticTexts["home.monthRecords"]
        bringIntoView(heading, app: app)
        XCTAssertEqual(heading.label, "今月の記録")
        let preview = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH %@", "home.monthRecords.row."))
        XCTAssertEqual(preview.count, 3)
        let allButton = app.buttons["home.monthRecords.all"]
        bringIntoView(allButton, app: app)
        XCTAssertEqual(allButton.label, "この月の記録をすべて見る、全11件")

        tapInView(app.buttons["home.month.previous"], app: app)
        XCTAssertTrue(app.buttons["home.month.current"].waitForExistence(timeout: 5))
        bringIntoView(heading, app: app)
        XCTAssertEqual(heading.label, "9月の記録")
        XCTAssertTrue(app.staticTexts["この月の記録はありません。"].waitForExistence(timeout: 5))
        XCTAssertFalse(allButton.exists)

        tapInView(app.buttons["home.month.current"], app: app)
        XCTAssertTrue(app.staticTexts["この月の記録はありません。"].waitForNonExistence(timeout: 5))
        bringIntoView(heading, app: app)
        XCTAssertEqual(heading.label, "今月の記録")
        XCTAssertTrue(allButton.exists)
        app.terminate()
    }

    @MainActor
    func testMonthRecordsLinkAndRowOpenTheMonthSearch() throws {
        continueAfterFailure = false
        let app = launchPopulated()
        let allButton = app.buttons["home.monthRecords.all"]
        tapInView(allButton, app: app)
        expectMonthRecordsSearch(app, period: "10/01〜10/31", "すべて見る")
        app.terminate()

        let again = launchPopulated()
        let row = again.descendants(matching: .any)["home.monthRecords.row.fixture-transaction-010"]
        tapInView(row, app: again)
        expectMonthRecordsSearch(again, period: "10/01〜10/31", "記録の行")
        again.terminate()
    }
}
