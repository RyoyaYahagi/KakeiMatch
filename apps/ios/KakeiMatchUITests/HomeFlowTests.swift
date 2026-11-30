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
                    XCTAssertTrue(app.staticTexts["確認すること"].waitForExistence(timeout: 5))
                }
                let attachment = XCTAttachment(screenshot: app.screenshot())
                attachment.name = "home-\(state.name)-\(appearance)"
                attachment.lifetime = .keepAlways
                add(attachment)
                if state.fixture == "reconciliation" {
                    app.swipeUp()
                    let categories = app.buttons["home.categories.all"]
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
        let categories = app.buttons["home.categories.all"]
        XCTAssertTrue(categories.waitForExistence(timeout: 5))
        // 下部に「その月の記録」が並ぶ分ページが長く、1回の swipeUp では「すべてのカテゴリ」が画面の上へ出てしまう。
        // ナビの上に見える位置まで送ってから、タップできることと、ナビに隠れないことを確かめる。
        bringIntoView(categories, app: app)
        XCTAssertTrue(categories.isHittable)
        XCTAssertLessThan(categories.frame.maxY, app.buttons["home-tab"].frame.minY)
        categories.tap()
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "·")).firstMatch.exists)
    }

    @MainActor
    func testAttentionOpensReconciliation() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(ja)", "-AppleLocale", "ja_JP", "-UITestFixture", "reconciliation"]
        app.launchEnvironment["KM_UI_TEST_APPEARANCE"] = "light"
        app.launch()
        XCTAssertTrue(app.buttons["home.attention.open"].waitForExistence(timeout: 10))
        // ホームには照合の件数を出さない（箱の件数バッジも「N件 は一致しています」も無い）。箱と行は残る。
        XCTAssertTrue(app.staticTexts["確認すること"].exists)
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH %@", "home.attention.row.")).firstMatch.exists)
        XCTAssertEqual(app.staticTexts.matching(NSPredicate(format: "label MATCHES %@", "[0-9]+件")).count, 0)
        XCTAssertEqual(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "は一致しています")).count, 0)
        XCTAssertFalse(app.descendants(matching: .any)["home.matched"].exists)
        app.buttons["home.attention.open"].tap()
        XCTAssertTrue(app.otherElements["reconciliation.screen"].waitForExistence(timeout: 5))
    }
    // MARK: カテゴリの記録をその場で開く
    // fixture populated（2026年10月）：食費 fixture-category-0 は3件（transaction 009・008・004の順）、
    // 水道・光熱 fixture-category-13 は1件（001）、通信 fixture-category-9 は1件（010）。

    @MainActor private func launchFixture(_ fixture: String = "populated") -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(ja)", "-AppleLocale", "ja_JP", "-UITestFixture", fixture]
        app.launchEnvironment["KM_UI_TEST_APPEARANCE"] = "light"
        app.launch()
        XCTAssertTrue(app.buttons["home.categories.all"].waitForExistence(timeout: 10))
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
    @MainActor private func openAllCategories(_ app: XCUIApplication) {
        let all = app.buttons["home.categories.all"]
        tapInView(all, app: app)
        XCTAssertTrue(app.buttons["home.category.row.fixture-category-0"].waitForExistence(timeout: 5))
    }
    @MainActor private func records(_ app: XCUIApplication, _ categoryId: String) -> XCUIElement {
        app.descendants(matching: .any)["home.category.records.\(categoryId)"]
    }
    /// 展開の中の記録の行。識別子は行（`KMRecordRow`）の外側の要素に付き、Button ではないので、要素の種類を問わずに探す。
    @MainActor private func recordRow(_ app: XCUIApplication, _ categoryId: String, _ transaction: String) -> XCUIElement {
        app.descendants(matching: .any)["home.category.records.\(categoryId).row.fixture-transaction-\(transaction)"]
    }

    @MainActor
    func testCategoryRowOpensItsRecordsInPlaceAndOnlyOneStaysOpen() throws {
        continueAfterFailure = false
        let app = launchPopulated()
        openAllCategories(app)
        let food = app.buttons["home.category.row.fixture-category-0"]
        let utilities = app.buttons["home.category.row.fixture-category-13"]
        XCTAssertEqual(food.value as? String, "折りたたみ")
        XCTAssertFalse(records(app, "fixture-category-0").exists)

        tapInView(food, app: app)
        XCTAssertEqual(food.value as? String, "展開中")
        XCTAssertTrue(records(app, "fixture-category-0").waitForExistence(timeout: 5))
        // 日付の新しい順に3件。照合の件数は出さない。
        let rows = ["009", "008", "004"].map { recordRow(app, "fixture-category-0", $0) }
        for row in rows { XCTAssertTrue(row.waitForExistence(timeout: 5), row.identifier) }
        XCTAssertLessThan(rows[0].frame.minY, rows[1].frame.minY)
        XCTAssertLessThan(rows[1].frame.minY, rows[2].frame.minY)
        // 10件以下で全件出ているときは末尾の「記録で見る」ボタンを出さない。
        XCTAssertFalse(app.buttons["home.category.records.fixture-category-0.open"].exists)
        XCTAssertEqual(records(app, "fixture-category-0").staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "照合")).count, 0)

        // 別の行を開くと、前の行は閉じる。
        tapInView(utilities, app: app)
        XCTAssertEqual(utilities.value as? String, "展開中")
        XCTAssertTrue(records(app, "fixture-category-13").waitForExistence(timeout: 5))
        XCTAssertTrue(recordRow(app, "fixture-category-13", "001").waitForExistence(timeout: 5))
        XCTAssertEqual(food.value as? String, "折りたたみ")
        XCTAssertFalse(records(app, "fixture-category-0").exists)

        // もう一度押すと閉じる。
        tapInView(utilities, app: app)
        XCTAssertEqual(utilities.value as? String, "折りたたみ")
        XCTAssertFalse(records(app, "fixture-category-13").exists)
        app.terminate()
    }

    @MainActor
    func testLegendOpensAllCategoriesAndTheCategoryRow() throws {
        continueAfterFailure = false
        let app = launchPopulated()
        XCTAssertFalse(app.buttons["home.category.row.fixture-category-9"].exists, "すべてのカテゴリは閉じている")
        tapInView(app.buttons["home.category.slice.fixture-category-9"], app: app)
        let row = app.buttons["home.category.row.fixture-category-9"]
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        XCTAssertEqual(row.value as? String, "展開中")
        XCTAssertTrue(records(app, "fixture-category-9").waitForExistence(timeout: 5))
        XCTAssertTrue(recordRow(app, "fixture-category-9", "010").waitForExistence(timeout: 5))
        XCTAssertTrue(row.isHittable, "行まで送られて、画面に見えている")
        app.terminate()
    }

    @MainActor
    func testCategoryLinkAndRecordRowOpenTheRecordsSearch() throws {
        continueAfterFailure = false
        let app = launchFixture("home-category-overflow")
        openAllCategories(app)
        tapInView(app.buttons["home.category.row.fixture-category-0"], app: app)
        XCTAssertTrue(records(app, "fixture-category-0").waitForExistence(timeout: 5))
        let link = app.buttons["home.category.records.fixture-category-0.open"]
        bringIntoView(link, app: app)
        XCTAssertEqual(link.label, "このカテゴリの記録をすべて見る（全11件）")
        link.tap()
        expectRecordsSearch(app, category: "食費", "10件超のすべて見るリンク")
        app.terminate()

        let again = launchPopulated()
        openAllCategories(again)
        tapInView(again.buttons["home.category.row.fixture-category-13"], app: again)
        let row = recordRow(again, "fixture-category-13", "001")
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        XCTAssertFalse(again.buttons["home.category.records.fixture-category-13.open"].exists)
        tapInView(row, app: again)
        expectRecordsSearch(again, category: "水道・光熱", "記録の行")
        again.terminate()
    }

    @MainActor
    func testMonthSwitchClosesTheOpenCategory() throws {
        continueAfterFailure = false
        let app = launchPopulated()
        openAllCategories(app)
        let food = app.buttons["home.category.row.fixture-category-0"]
        tapInView(food, app: app)
        XCTAssertTrue(records(app, "fixture-category-0").waitForExistence(timeout: 5))

        let previous = app.buttons["home.month.previous"]
        tapInView(previous, app: app)
        XCTAssertTrue(app.staticTexts["この月の支出はありません。"].waitForExistence(timeout: 5))
        tapInView(app.buttons["home.month.current"], app: app)
        XCTAssertTrue(app.staticTexts["この月の支出はありません。"].waitForNonExistence(timeout: 5))
        if !food.waitForExistence(timeout: 3) { openAllCategories(app) }
        XCTAssertTrue(food.waitForExistence(timeout: 5))
        XCTAssertEqual(food.value as? String, "折りたたみ", "月を切り替えたら閉じる")
        XCTAssertFalse(records(app, "fixture-category-0").exists)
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
        let allButton = app.buttons["home.monthRecords.all"]
        bringIntoView(allButton, app: app)
        XCTAssertEqual(allButton.label, "この月の記録をすべて見る（全11件）")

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
