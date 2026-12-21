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
        expectInlineRecords(app, month: 10, direction: "支出", count: 3)
        XCTAssertTrue(inlineRow(app, "009").waitForExistence(timeout: 5), "年月を切り替えた後も現在月の凡例を展開できる")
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
    @MainActor private func expectInlineRecords(_ app: XCUIApplication, month: Int, direction: String, count: Int) {
        let summary = app.descendants(matching: .any)["home.category.inline.count"]
        XCTAssertTrue(summary.waitForExistence(timeout: 10), "その場にカテゴリの記録を読み込める")
        XCTAssertEqual(summary.label, "\(month)月の\(direction) · \(count)件")
        XCTAssertTrue(app.buttons["home-tab"].isSelected, "カテゴリの選択だけではホームから移らない")
        XCTAssertFalse(app.buttons["records.searchBack"].exists, "カテゴリの選択で検索を開かない")
        XCTAssertFalse(app.buttons["records.detailBack"].exists, "個別の記録を選ぶまでは詳細を開かない")
    }

    @MainActor private func tapInView(_ element: XCUIElement, app: XCUIApplication) {
        bringIntoView(element, app: app)
        element.tap()
    }

    @MainActor private func tapCategory(_ button: XCUIElement, app: XCUIApplication) {
        bringIntoView(button, app: app)
        XCTAssertTrue(button.isHittable)
        // 空白を含む行の中心でも、ラベルや金額へのピンポイントタップと同じ動作になる。
        button.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
    }

    @MainActor private func openCategory(_ id: String, app: XCUIApplication) {
        tapCategory(app.buttons["home.category.slice.fixture-category-\(id)"], app: app)
    }

    @MainActor private func inlineRow(_ app: XCUIApplication, _ transaction: String) -> XCUIElement {
        app.descendants(matching: .any)["home.category.inline.row.fixture-transaction-\(transaction)"]
    }

    @MainActor
    func testCategoryRowOpensItsRecordsInPlaceAndOnlyOneStaysOpen() throws {
        continueAfterFailure = false
        let app = launchFixture("home-category-history")
        XCTAssertFalse(app.buttons["home.categories.all"].exists, "別の全カテゴリ画面は経由しない")
        openCategory("0", app: app)
        expectInlineRecords(app, month: 10, direction: "支出", count: 3)
        let rows = ["009", "008", "004"].map { inlineRow(app, $0) }
        for row in rows { XCTAssertTrue(row.waitForExistence(timeout: 5), row.identifier) }
        XCTAssertLessThan(rows[0].frame.minY, rows[1].frame.minY)
        XCTAssertLessThan(rows[1].frame.minY, rows[2].frame.minY)
        XCTAssertFalse(inlineRow(app, "010").exists, "同じ月の別カテゴリは混ざらない")
        XCTAssertFalse(inlineRow(app, "006").exists, "同じ月の収入は混ざらない")
        XCTAssertFalse(inlineRow(app, "previous-food").exists, "同じカテゴリでも先月の記録は混ざらない")
        openCategory("9", app: app)
        expectInlineRecords(app, month: 10, direction: "支出", count: 1)
        XCTAssertTrue(inlineRow(app, "010").waitForExistence(timeout: 5))
        XCTAssertFalse(inlineRow(app, "009").exists, "前のカテゴリ条件は残らない")
        XCTAssertEqual(app.buttons["home.category.slice.fixture-category-0"].value as? String, "折りたたみ")
        openCategory("9", app: app)
        XCTAssertTrue(inlineRow(app, "010").waitForNonExistence(timeout: 5), "再度タップすると一覧を閉じる")
        XCTAssertTrue(app.buttons["home-tab"].isSelected)
        app.terminate()
    }

    @MainActor
    func testLegendOpensAllCategoriesAndTheCategoryRow() throws {
        continueAfterFailure = false
        let app = launchPopulated()
        XCTAssertFalse(app.buttons["home.category.row.fixture-category-9"].exists)
        openCategory("9", app: app)
        expectInlineRecords(app, month: 10, direction: "支出", count: 1)
        let transaction = inlineRow(app, "010")
        bringIntoView(transaction, app: app)
        XCTAssertTrue(transaction.isHittable)
        XCTAssertEqual(app.buttons["home.category.slice.fixture-category-9"].value as? String, "展開中")
        app.terminate()
    }

    @MainActor
    func testCategoryLinkAndRecordRowOpenTheRecordsSearch() throws {
        continueAfterFailure = false
        // Historical CI identifier: categories now expand here; only the record opens a detail.
        let app = launchFixture("home-category-overflow")
        openCategory("0", app: app)
        expectInlineRecords(app, month: 10, direction: "支出", count: 11)
        let oldest = inlineRow(app, "food-extra-01")
        XCTAssertFalse(oldest.exists, "初期表示だけを10行に抑える")
        let more = app.buttons["home.category.inline.more"]
        // The button follows the lazy rows and can start below the visible viewport.
        for _ in 0..<4 where !more.isHittable { app.swipeUp() }
        tapInView(more, app: app)
        XCTAssertTrue(oldest.waitForExistence(timeout: 5), "11件目もホームに追加表示する")
        XCTAssertFalse(app.buttons["home.category.inline.more"].exists)
        XCTAssertTrue(app.buttons["home-tab"].isSelected)
        app.terminate()

        let again = launchPopulated()
        openCategory("13", app: again)
        expectInlineRecords(again, month: 10, direction: "支出", count: 1)
        let electricity = inlineRow(again, "001")
        XCTAssertTrue(electricity.waitForExistence(timeout: 5))
        XCTAssertFalse(inlineRow(again, "009").exists)
        tapInView(electricity, app: again)
        let details = again.buttons["records.detailBack"]
        XCTAssertTrue(details.waitForExistence(timeout: 10), "個別IDの既存詳細を開く")
        XCTAssertTrue(again.buttons["receipt-tab"].isSelected)
        XCTAssertFalse(again.buttons["records.searchBack"].exists, "検索を経由しない")
        let payee = again.buttons["records.detail.payee"]
        XCTAssertTrue(payee.waitForExistence(timeout: 5))
        XCTAssertTrue(payee.label.contains("電気料金"))

        let memo = again.buttons["records.detail.memo"]
        tapInView(memo, app: again)
        let input = again.textFields["records.editor.memo"]
        let editor = input.waitForExistence(timeout: 5) ? input : again.textViews["records.editor.memo"]
        XCTAssertTrue(editor.waitForExistence(timeout: 5))
        editor.tap()
        editor.typeText("home-inline-draft")
        tapInView(again.descendants(matching: .any)["records.detail.heading"], app: again)
        again.buttons["home-tab"].tap()
        let leave = again.alerts["変更が保存されていません"]
        XCTAssertTrue(leave.waitForExistence(timeout: 10), "ホーム起点の詳細でも未保存の変更を守る")
        leave.buttons["編集を続ける"].tap()
        XCTAssertTrue(leave.waitForNonExistence(timeout: 5))
        XCTAssertTrue(details.waitForExistence(timeout: 5))
        XCTAssertTrue(again.buttons["receipt-tab"].isSelected)
        XCTAssertTrue(memo.label.contains("home-inline-draft"))
        again.buttons["home-tab"].tap()
        XCTAssertTrue(leave.waitForExistence(timeout: 10))
        leave.buttons["保存せずに戻る"].tap()
        XCTAssertTrue(again.buttons["home.monthly.income"].waitForExistence(timeout: 10))
        XCTAssertTrue(again.buttons["home-tab"].isSelected)
        again.terminate()
    }

    @MainActor
    func testMonthSwitchClosesTheOpenCategory() throws {
        continueAfterFailure = false
        let app = launchFixture("home-category-history")
        openCategory("0", app: app)
        expectInlineRecords(app, month: 10, direction: "支出", count: 3)
        tapInView(app.buttons["home.month.previous"], app: app)
        XCTAssertTrue(inlineRow(app, "009").waitForNonExistence(timeout: 5), "月変更時に旧月の展開を閉じる")
        XCTAssertFalse(app.descendants(matching: .any)["home.category.inline.count"].exists)
        openCategory("0", app: app)
        expectInlineRecords(app, month: 9, direction: "支出", count: 1)
        XCTAssertTrue(inlineRow(app, "previous-food").waitForExistence(timeout: 5))
        XCTAssertFalse(inlineRow(app, "009").exists, "前月のカテゴリに10月の記録を出さない")
        tapInView(app.buttons["home.month.previous"], app: app)
        XCTAssertTrue(app.staticTexts["この月の支出はありません。"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["home.category.slice.fixture-category-0"].exists)
        tapInView(app.buttons["home.month.current"], app: app)
        XCTAssertTrue(app.staticTexts["この月の支出はありません。"].waitForNonExistence(timeout: 5))
        XCTAssertFalse(app.descendants(matching: .any)["home.category.inline.count"].exists)
        openCategory("0", app: app)
        expectInlineRecords(app, month: 10, direction: "支出", count: 3)
        XCTAssertFalse(inlineRow(app, "previous-food").exists)
        app.terminate()
    }

    @MainActor
    func testIncomeDetailsUsesSelectedMonthAndIncomeOnlyRecordSearch() {
        continueAfterFailure = false
        // Historical CI identifier: opening an income category now keeps the selected month inline.
        let app = launchFixture("home-category-history")
        tapInView(app.buttons["home.monthly.income"], app: app)
        XCTAssertTrue(app.staticTexts["home.income.total"].waitForExistence(timeout: 5))
        let salary = app.buttons["home.income.category.fixture-category-15"]
        tapCategory(salary, app: app)
        expectInlineRecords(app, month: 10, direction: "収入", count: 1)
        XCTAssertTrue(inlineRow(app, "006").waitForExistence(timeout: 5))
        XCTAssertFalse(inlineRow(app, "010").exists, "同じ月の支出は混ざらない")
        XCTAssertFalse(inlineRow(app, "other-income").exists, "同じ月の別カテゴリの収入は混ざらない")
        XCTAssertFalse(inlineRow(app, "previous-salary").exists, "別月の同じカテゴリを出さない")
        tapCategory(salary, app: app)
        XCTAssertTrue(inlineRow(app, "006").waitForNonExistence(timeout: 5))
        tapInView(app.buttons["home.income.back"], app: app)
        tapInView(app.buttons["home.month.previous"], app: app)
        tapInView(app.buttons["home.monthly.income"], app: app)
        tapCategory(salary, app: app)
        expectInlineRecords(app, month: 9, direction: "収入", count: 1)
        XCTAssertFalse(inlineRow(app, "006").exists, "10月の給与が9月に混ざらない")
        let previous = inlineRow(app, "previous-salary")
        tapInView(previous, app: app)
        XCTAssertTrue(app.buttons["records.detailBack"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["receipt-tab"].isSelected)
        XCTAssertFalse(app.buttons["records.searchBack"].exists)
        let date = app.buttons["records.detail.date"]
        XCTAssertTrue(date.waitForExistence(timeout: 5))
        XCTAssertTrue(date.label.contains("2026-09-17"))
        let payee = app.buttons["records.detail.payee"]
        XCTAssertTrue(payee.waitForExistence(timeout: 5))
        XCTAssertTrue(payee.label.contains("前月の給与サンプル"))
        app.terminate()

        let emptyMonth = launchPopulated()
        tapInView(emptyMonth.buttons["home.month.previous"], app: emptyMonth)
        tapInView(emptyMonth.buttons["home.monthly.income"], app: emptyMonth)
        XCTAssertTrue(emptyMonth.staticTexts["この月の収入はありません。"].waitForExistence(timeout: 5))
        XCTAssertFalse(emptyMonth.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "home.income.category.")).firstMatch.exists)
        XCTAssertTrue(emptyMonth.buttons["home-tab"].isSelected)
        emptyMonth.terminate()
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
