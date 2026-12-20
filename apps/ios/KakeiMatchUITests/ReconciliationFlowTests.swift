import XCTest

final class ReconciliationFlowTests: XCTestCase {
    @MainActor private func launch(_ appearance: String, fixture: String = "reconciliation", extraArguments: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-UITestFixture", fixture, "-AppleLanguages", "(ja)", "-AppleLocale", "ja_JP"] + extraArguments
        app.launchEnvironment["KM_UI_TEST_APPEARANCE"] = appearance
        app.launch()
        XCTAssertTrue(app.buttons["reconciliation-tab"].waitForExistence(timeout: 10))
        app.buttons["reconciliation-tab"].tap()
        return app
    }
    @MainActor private func capture(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "reconciliation-" + name; attachment.lifetime = .keepAlways; add(attachment)
    }
    @MainActor private func tap(_ id: String, app: XCUIApplication) {
        let button = app.buttons[id]
        XCTAssertTrue(button.waitForExistence(timeout: 5), id)
        for _ in 0..<6 {
            if button.isHittable { break }
            app.swipeUp()
        }
        button.tap()
    }
    @MainActor private func openOperations(_ app: XCUIApplication) {
        tap("reconciliation.operations", app: app)
        XCTAssertTrue(app.descendants(matching: .any)["reconciliation.operations.screen"].waitForExistence(timeout: 5))
    }
    @MainActor private func returnFromOperations(_ app: XCUIApplication) {
        bringIntoView(app.buttons["reconciliation.subpageBack"], app: app)
        tap("reconciliation.subpageBack", app: app)
    }
    @MainActor func testManualMatchHistoryAndConfirmedUndo() {
        continueAfterFailure = false
        let app = launch("light")
        XCTAssertTrue(app.buttons["review-statement-fixture-statement-0"].waitForExistence(timeout: 10))
        openOperations(app)
        XCTAssertTrue(app.buttons["reconciliation.count.要確認"].label.contains("1件"))
        XCTAssertTrue(app.buttons["reconciliation.count.記録なし"].label.contains("2件"))
        XCTAssertTrue(app.buttons["reconciliation.count.一致"].label.contains("4件"))
        returnFromOperations(app)
        capture(app, "needs-review-light")
        tap("review-statement-fixture-statement-0", app: app)
        XCTAssertTrue(app.staticTexts["金額が¥20違います"].exists || app.staticTexts["△ 金額が¥20違います"].exists)
        capture(app, "comparison-light")
        tap("reconciliation.confirmMatch.fixture-statement-0.actual:fixture-transaction-000", app: app)
        openOperations(app)
        XCTAssertTrue(app.buttons["reconciliation.count.一致"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.buttons["reconciliation.count.一致"].label, "一致 5件")
        tap("reconciliation-matched", app: app)
        tap("reconciliation.matchedItem.fixture-statement-0", app: app)
        tap("reconciliation.undo.fixture-statement-0", app: app)
        XCTAssertTrue(app.alerts["一致を取り消す"].waitForExistence(timeout: 5))
        app.alerts.buttons["キャンセル"].tap()
        tap("reconciliation.undo.fixture-statement-0", app: app)
        app.alerts.buttons["一致を取り消す"].tap()
        // Return to the top without depending on the scroll position retained by the shell.
        app.buttons["home-tab"].tap(); app.buttons["reconciliation-tab"].tap()
        openOperations(app)
        XCTAssertTrue(app.buttons["reconciliation.count.要確認"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.buttons["reconciliation.count.要確認"].label, "要確認 1件")
        XCTAssertEqual(app.buttons["reconciliation.count.一致"].label, "一致 4件")
        app.terminate()
    }
    @MainActor func testReferenceStatesAndEmptyImporterInLight() {
        continueAfterFailure = false
        checkReferenceStatesAndEmptyImporter(appearance: "light")
    }

    // Main pushes run the dark pass too; pull requests skip it as a screenshot-only method.
    @MainActor func testReferenceStatesAndEmptyImporterInDark() {
        continueAfterFailure = false
        checkReferenceStatesAndEmptyImporter(appearance: "dark")
    }

    @MainActor private func checkReferenceStatesAndEmptyImporter(appearance: String) {
        let app = launch(appearance)
        if appearance == "dark" { capture(app, "needs-review-dark") }
        openOperations(app)
        XCTAssertTrue(app.buttons["reconciliation.runAgain"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["reconciliation-matched"].waitForExistence(timeout: 10))
        tap("reconciliation-matched", app: app)
        capture(app, "matched-" + appearance)
        app.terminate()
        let empty = launch(appearance, fixture: "empty")
        XCTAssertTrue(empty.staticTexts["reconciliation.empty"].waitForExistence(timeout: 5))
        XCTAssertFalse(empty.buttons["reconciliation.runAgain"].exists)
        XCTAssertTrue(empty.buttons["reconciliation.importCsvButton"].isHittable)
        capture(empty, "empty-" + appearance)
        tap("reconciliation.importCsvButton", app: empty)
        XCTAssertTrue(empty.buttons["statement-file"].waitForExistence(timeout: 10))
        tap("reconciliation.importButton", app: empty)
        XCTAssertTrue(empty.staticTexts["CSVファイルを選択してください。"].waitForExistence(timeout: 5))
        tap("statement-provider", app: empty)
        empty.buttons["イオンカード"].tap()
        XCTAssertFalse(empty.staticTexts["statement-import-availability"].exists)
        XCTAssertTrue(empty.buttons["statement-file"].isEnabled)
        XCTAssertTrue(empty.buttons["reconciliation.importButton"].isEnabled)
        empty.terminate()
    }
    @MainActor func testCountsNavigateToHistoryAndPending() {
        continueAfterFailure = false
        let app = launch("light")
        openOperations(app)
        XCTAssertTrue(app.buttons["reconciliation.count.一致"].waitForExistence(timeout: 10))
        let history = app.buttons["reconciliation-matched"]
        let initialHistoryY = history.frame.minY
        app.buttons["reconciliation.count.一致"].tap()
        XCTAssertEqual(history.value as? String, "展開中")
        // 「一致」を押したとき、既に見えているか、見えていない場合は実際にそこへ送られる。
        XCTAssertTrue(history.isHittable)
        if initialHistoryY > app.windows.firstMatch.frame.maxY {
            XCTAssertLessThan(history.frame.minY, initialHistoryY - 100)
        }
        for _ in 0..<3 { app.swipeDown() }
        let pending = app.buttons["review-statement-fixture-statement-0"]
        XCTAssertFalse(pending.exists, "明細のサブページへ受け箱の行を重複表示しない")
        tap("reconciliation.count.要確認", app: app)
        XCTAssertTrue(pending.waitForExistence(timeout: 5))
        XCTAssertTrue(pending.isHittable, "要確認の件数から受け箱の該当行に戻る")
        XCTAssertFalse(app.descendants(matching: .any)["reconciliation.operations.screen"].exists)
        app.terminate()
    }
    @MainActor func testSuspectedRequiresConfirmationAndCanBeCleared() {
        continueAfterFailure = false
        let app = launch("light")
        tap("review-statement-fixture-statement-2", app: app)
        tap("reconciliation.unmatched.no.fixture-statement-2", app: app)
        XCTAssertTrue(app.alerts["不正利用？"].waitForExistence(timeout: 5))
        app.alerts.buttons["不正利用？"].tap()
        openOperations(app)
        tap("reconciliation-suspected", app: app)
        tap("review-statement-fixture-statement-2", app: app)
        tap("自分の利用だった", app: app)
        app.buttons["home-tab"].tap(); app.buttons["reconciliation-tab"].tap()
        openOperations(app)
        XCTAssertTrue(app.buttons["reconciliation.count.不正利用？"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.buttons["reconciliation.count.不正利用？"].label, "不正利用？ 0件")
        XCTAssertEqual(app.buttons["reconciliation.count.記録なし"].label, "記録なし 2件")
        app.terminate()
    }

    @MainActor func testUnmatchedWithKnownUseCreatesPrefilledRecordAndRerunsReconciliation() {
        continueAfterFailure = false
        let app = launch("light")
        tap("review-statement-fixture-statement-2", app: app)
        XCTAssertTrue(app.staticTexts["この利用に心当たりはありますか？"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["reconciliation.ignore.fixture-statement-2"].exists, "登録しない操作を詳細から残す")
        tap("reconciliation.unmatched.yes.fixture-statement-2", app: app)

        let amount = app.textFields["manual-transaction-amount"]
        let payee = app.textFields["manual-transaction-payee"]
        XCTAssertTrue(amount.waitForExistence(timeout: 10))
        XCTAssertEqual(amount.value as? String, "3960")
        XCTAssertEqual(payee.value as? String, "オンラインストア ほしぞら")
        let date = app.datePickers["manual-transaction-date"]
        XCTAssertTrue(date.waitForExistence(timeout: 5))
        XCTAssertEqual(date.value as? String, "2026年10月4日", "明細の日付を初期値にする")
        XCTAssertEqual(app.buttons["manual-transaction-account"].value as? String, "PayPayカード")
        XCTAssertTrue(app.staticTexts["未選択"].exists, "心当たりから開いた記録ではカテゴリを本人が選ぶ")

        tap("entry.categorySheet", app: app)
        tap("entry.category.fixture-category-0", app: app)
        tap("entry.saveButton", app: app)
        openOperations(app)
        XCTAssertTrue(app.buttons["reconciliation.count.一致"].waitForExistence(timeout: 10))
        XCTAssertEqual(app.buttons["reconciliation.count.一致"].label, "一致 5件")
        XCTAssertEqual(app.buttons["reconciliation.count.記録なし"].label, "記録なし 1件")
        app.terminate()
    }
    // MARK: 履歴のグループ分け
    // fixture reconciliation-history：一致4件が 2026年10月（明細3・1）と9月（明細4・6）、PayPayカード（明細1・4）と楽天カード（明細3・6）に分かれる。

    /// 保存済みの選択を打ち消し、既定（月ごと）で起動する。値が不正なときは月ごとに戻る。
    private let defaultGrouping = ["-km.reconciliation.historyGrouping", ""]

    @MainActor private func groupHeader(_ app: XCUIApplication, _ history: String, _ group: String) -> XCUIElement {
        app.buttons["reconciliation.history.\(history).group.\(group)"]
    }
    /// 画面の下にあれば上へ、上にあれば下へスクロールして、タップできる位置に出す。
    @MainActor private func bringIntoView(_ element: XCUIElement, app: XCUIApplication) {
        XCTAssertTrue(element.waitForExistence(timeout: 10), element.identifier)
        for _ in 0..<8 {
            if element.isHittable { return }
            app.swipeUp()
        }
        for _ in 0..<16 {
            if element.isHittable { return }
            app.swipeDown()
        }
    }
    @MainActor private func toggleGroup(_ app: XCUIApplication, _ history: String, _ group: String) {
        let header = groupHeader(app, history, group)
        bringIntoView(header, app: app)
        header.tap()
    }
    @MainActor private func chooseGrouping(_ label: String, app: XCUIApplication) {
        let segment = app.segmentedControls["reconciliation.history.grouping"].buttons[label]
        bringIntoView(segment, app: app)
        segment.tap()
    }

    @MainActor func testHistoryDefaultsToMonthAndOpensOnlyTheFirstGroup() {
        continueAfterFailure = false
        let app = launch("light", fixture: "reconciliation-history", extraArguments: defaultGrouping)
        openOperations(app)
        let control = app.segmentedControls["reconciliation.history.grouping"]
        XCTAssertTrue(control.waitForExistence(timeout: 10))
        XCTAssertTrue(control.buttons["月ごと"].isSelected, "既定は月ごと")
        XCTAssertFalse(control.buttons["カードごと"].isSelected)
        XCTAssertFalse(groupHeader(app, "matched", "month.2026-10").exists, "履歴を開くまでグループ見出しは出ない")
        tap("reconciliation-matched", app: app)
        let october = groupHeader(app, "matched", "month.2026-10"), september = groupHeader(app, "matched", "month.2026-09")
        XCTAssertTrue(october.waitForExistence(timeout: 5))
        XCTAssertEqual(october.label, "2026年10月、2件")
        XCTAssertEqual(october.value as? String, "展開中")
        XCTAssertEqual(september.value as? String, "折りたたみ")
        XCTAssertTrue(app.buttons["reconciliation.matchedItem.fixture-statement-3"].exists)
        XCTAssertTrue(app.buttons["reconciliation.matchedItem.fixture-statement-1"].exists)
        XCTAssertFalse(app.buttons["reconciliation.matchedItem.fixture-statement-4"].exists, "先頭以外のグループの行は出ない")
        capture(app, "history-month-light")
        toggleGroup(app, "matched", "month.2026-09")
        XCTAssertEqual(september.value as? String, "展開中")
        XCTAssertEqual(october.value as? String, "展開中", "ほかのグループは閉じない")
        XCTAssertTrue(app.buttons["reconciliation.matchedItem.fixture-statement-4"].waitForExistence(timeout: 5))
        app.terminate()
    }

    @MainActor func testHistoryGroupingSwitchResetsTheOpenGroups() {
        continueAfterFailure = false
        let app = launch("light", fixture: "reconciliation-history")
        openOperations(app)
        chooseGrouping("月ごと", app: app)  // 前の実行で保存された選択に左右されない
        tap("reconciliation-matched", app: app)
        XCTAssertEqual(groupHeader(app, "matched", "month.2026-10").value as? String, "展開中")
        chooseGrouping("カードごと", app: app)
        let paypay = groupHeader(app, "matched", "provider.paypay_card"), rakuten = groupHeader(app, "matched", "provider.rakuten_card")
        XCTAssertTrue(paypay.waitForExistence(timeout: 5))
        XCTAssertEqual(paypay.label, "PayPayカード、2件")
        XCTAssertEqual(paypay.value as? String, "展開中", "先頭はPayPayカード")
        XCTAssertEqual(rakuten.value as? String, "折りたたみ")
        XCTAssertTrue(app.buttons["reconciliation.matchedItem.fixture-statement-1"].exists)
        XCTAssertTrue(app.buttons["reconciliation.matchedItem.fixture-statement-4"].exists)
        XCTAssertFalse(app.buttons["reconciliation.matchedItem.fixture-statement-3"].exists)
        capture(app, "history-provider-light")
        toggleGroup(app, "matched", "provider.rakuten_card")
        XCTAssertTrue(app.buttons["reconciliation.matchedItem.fixture-statement-3"].waitForExistence(timeout: 5))
        chooseGrouping("月ごと", app: app)
        XCTAssertEqual(groupHeader(app, "matched", "month.2026-10").value as? String, "展開中")
        XCTAssertEqual(groupHeader(app, "matched", "month.2026-09").value as? String, "折りたたみ", "切り替えると開閉を初期化する")
        XCTAssertEqual(app.buttons["reconciliation-matched"].value as? String, "展開中", "履歴の開閉は変えない")
        app.terminate()
    }

    /// 「取り込みごとの状況」と「取り込み済み N件」は画面に出さない。件数は上部の枠と履歴の見出しだけで見る。
    @MainActor func testImportSummaryIsGoneFromTheReconciliationScreen() {
        continueAfterFailure = false
        let app = launch("light")
        XCTAssertTrue(app.buttons["reconciliation.operations"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["reconciliation.importCsvButton"].exists, "件数ありの受け箱に取り込みフォームを重ねない")
        openOperations(app)
        // The screen has loaded: the fixture has seven statements from one import, which used to produce the block.
        XCTAssertTrue(app.buttons["reconciliation.count.一致"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["reconciliation.importCsvButton"].exists)
        XCTAssertFalse(app.descendants(matching: .any)["reconciliation.importSummaries"].exists)
        XCTAssertFalse(app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'reconciliation.importSummary'")).firstMatch.exists)
        XCTAssertFalse(app.staticTexts["取り込みごとの状況"].exists)
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label CONTAINS '取り込みごと'")).firstMatch.exists)
        // Opening the importer shows no "取り込み済み N件" total either.
        tap("reconciliation.importCsvButton", app: app)
        XCTAssertTrue(app.buttons["reconciliation.importButton"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH '取り込み済み'")).firstMatch.exists)
        app.terminate()
    }
    @MainActor func testMatchedCountTileOpensTheFirstGroup() {
        continueAfterFailure = false
        let app = launch("light", fixture: "reconciliation-history", extraArguments: defaultGrouping)
        openOperations(app)
        XCTAssertTrue(app.buttons["reconciliation.count.一致"].waitForExistence(timeout: 10))
        app.buttons["reconciliation.count.一致"].tap()
        XCTAssertEqual(app.buttons["reconciliation-matched"].value as? String, "展開中")
        XCTAssertEqual(groupHeader(app, "matched", "month.2026-10").value as? String, "展開中")
        XCTAssertEqual(groupHeader(app, "matched", "month.2026-09").value as? String, "折りたたみ")
        app.terminate()
    }

    @MainActor func testAnalyticsSectionIsAbsentFromReconciliationTab() {
        continueAfterFailure = false
        let app = launch("light")
        XCTAssertFalse(app.descendants(matching: .any)["reconciliation.analytics"].exists)
        openOperations(app)
        XCTAssertTrue(app.buttons["reconciliation.runAgain"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.descendants(matching: .any)["reconciliation.analytics"].exists)
        app.terminate()
    }
}
