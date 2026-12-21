import XCTest

/// P0: 入力途中の内容・記録詳細で編集した内容が、確認なしに消えない。
/// 判定そのもの（何を未保存とみなすか）は単体テスト UnsavedWorkTests で固定している。ここでは
/// 実際の画面で「確認が出る」「戻る・続けるを選ぶと内容が残る」「破棄・保存を選ぶと進む」を確かめる。
final class UnsavedWorkFlowTests: XCTestCase {
    private let entryTitle = "入力した内容は消えます。破棄しますか？"
    private let editTitle = "変更が保存されていません"
    private let row = "records.row.fixture-transaction-010"

    @MainActor private func launch(fixture: String) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-UITestFixture", fixture, "-AppleLanguages", "(ja)", "-AppleLocale", "ja_JP"]
        app.launchEnvironment["KM_UI_TEST_APPEARANCE"] = "light"
        app.launch()
        XCTAssertTrue(app.buttons["add-record"].waitForExistence(timeout: 10))
        return app
    }

    @MainActor private func openChooser(_ app: XCUIApplication, choose id: String) {
        app.buttons["add-record"].tap()
        let item = app.buttons[id]
        XCTAssertTrue(item.waitForExistence(timeout: 5), "\(id) が選択シートに出ない")
        item.tap()
    }

    /// キーボードが下部のタブや「＋」にかかっていても押せるようにする（既存の入力テストと同じ前提）。
    @MainActor private func tapWhenHittable(_ element: XCUIElement, in app: XCUIApplication) {
        XCTAssertTrue(element.waitForExistence(timeout: 5), "\(element) が見つからない")
        for _ in 0..<4 where !element.isHittable { app.swipeDown(velocity: .slow) }
        XCTAssertTrue(element.isHittable, "\(element) を操作できない")
        element.tap()
    }

    @MainActor private func typeAmount(_ app: XCUIApplication, _ text: String) {
        let amount = app.textFields["manual-transaction-amount"]
        XCTAssertTrue(amount.waitForExistence(timeout: 10))
        amount.tap()
        amount.typeText(text)
    }

    @MainActor private func expectAlert(_ app: XCUIApplication, title: String,
                                       file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        let alert = app.alerts.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 10), "確認が出ない: \(title)", file: file, line: line)
        XCTAssertTrue(alert.label.contains(title), "確認の文言が違う: \(alert.label)", file: file, line: line)
        return alert
    }

    @MainActor private func waitUntilGone(_ element: XCUIElement) {
        let gone = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: element)
        XCTAssertEqual(XCTWaiter.wait(for: [gone], timeout: 5), .completed, "確認が閉じない")
    }

    // MARK: 入力画面（P0-1）

    @MainActor func testCancelAsksBeforeDiscardingATypedAmount() {
        continueAfterFailure = false
        let app = launch(fixture: "migration")
        openChooser(app, choose: "chooser.expense")
        typeAmount(app, "1250")

        tapWhenHittable(app.buttons["entry.cancel"], in: app)
        let keep = expectAlert(app, title: entryTitle)
        XCTAssertTrue(keep.buttons["破棄する"].exists)
        keep.buttons["入力に戻る"].tap()
        waitUntilGone(keep)
        XCTAssertTrue(app.otherElements["manualEntry.screen"].exists, "入力に戻ると入力画面が消えている")
        XCTAssertTrue((app.textFields["manual-transaction-amount"].value as? String ?? "").contains("1250"),
                      "入力に戻ると入力した金額が消えている")

        tapWhenHittable(app.buttons["entry.cancel"], in: app)
        let discard = expectAlert(app, title: entryTitle)
        discard.buttons["破棄する"].tap()
        XCTAssertTrue(app.buttons["chooser.income"].waitForExistence(timeout: 5), "破棄すると選択シートへ戻る")
        app.buttons["record-sheet.close"].tap()
        XCTAssertFalse(app.otherElements["manualEntry.screen"].waitForExistence(timeout: 2), "破棄したのに入力画面が残っている")
        app.terminate()
    }

    @MainActor func testTabSwitchAsksBeforeDiscardingATypedPayee() {
        continueAfterFailure = false
        let app = launch(fixture: "migration")
        openChooser(app, choose: "chooser.expense")
        let payee = app.textFields["manual-transaction-payee"]
        XCTAssertTrue(payee.waitForExistence(timeout: 10))
        payee.tap()
        payee.typeText("UnsavedStore")

        tapWhenHittable(app.buttons["home-tab"], in: app)
        let keep = expectAlert(app, title: entryTitle)
        keep.buttons["入力に戻る"].tap()
        waitUntilGone(keep)
        XCTAssertTrue(app.otherElements["manualEntry.screen"].exists, "入力に戻るとタブが切り替わっている")
        XCTAssertEqual(app.textFields["manual-transaction-payee"].value as? String, "UnsavedStore")

        tapWhenHittable(app.buttons["home-tab"], in: app)
        let discard = expectAlert(app, title: entryTitle)
        discard.buttons["破棄する"].tap()
        XCTAssertTrue(app.otherElements["home.screen"].waitForExistence(timeout: 10), "破棄するとホームへ移る")
        app.terminate()
    }

    @MainActor func testChoosingAnotherEntryAsksBeforeReplacingTheTypedForm() {
        continueAfterFailure = false
        let app = launch(fixture: "migration")
        openChooser(app, choose: "chooser.expense")
        typeAmount(app, "1250")

        tapWhenHittable(app.buttons["add-record"], in: app)
        let income = app.buttons["chooser.income"]
        XCTAssertTrue(income.waitForExistence(timeout: 5))
        income.tap()
        let keep = expectAlert(app, title: entryTitle)
        keep.buttons["入力に戻る"].tap()
        waitUntilGone(keep)
        XCTAssertTrue(app.otherElements["manualEntry.screen"].waitForExistence(timeout: 5), "入力に戻ると支出の入力画面にいる")
        XCTAssertTrue((app.textFields["manual-transaction-amount"].value as? String ?? "").contains("1250"))

        tapWhenHittable(app.buttons["add-record"], in: app)
        XCTAssertTrue(app.buttons["chooser.income"].waitForExistence(timeout: 5))
        app.buttons["chooser.income"].tap()
        let discard = expectAlert(app, title: entryTitle)
        discard.buttons["破棄する"].tap()
        XCTAssertTrue(app.otherElements["income.screen"].waitForExistence(timeout: 10), "破棄すると選んだ収入の入力画面へ進む")
        app.terminate()
    }

    @MainActor func testUntouchedEntryLeavesWithoutAsking() {
        continueAfterFailure = false
        let app = launch(fixture: "migration")
        openChooser(app, choose: "chooser.expense")
        XCTAssertTrue(app.otherElements["manualEntry.screen"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["entry.saveButton"].waitForExistence(timeout: 10))

        app.buttons["home-tab"].tap()
        XCTAssertTrue(app.otherElements["home.screen"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.alerts.firstMatch.exists, "何も入力していないのに確認が出ている")
        app.terminate()
    }

    // MARK: 記録詳細（P0-2）

    @MainActor private func openDetailAndEditMemo(_ app: XCUIApplication, text: String) {
        let tab = app.buttons["receipt-tab"]
        XCTAssertTrue(tab.waitForExistence(timeout: 10))
        tab.tap()
        let listRow = app.buttons[row]
        XCTAssertTrue(listRow.waitForExistence(timeout: 10))
        tapWhenHittable(listRow, in: app)
        let memoRow = app.buttons["records.detail.memo"]
        XCTAssertTrue(memoRow.waitForExistence(timeout: 10), "記録詳細が開かない")
        memoRow.tap()
        let field = app.textFields["records.editor.memo"]
        // 複数行の入力欄は OS の版によってテキストビューとして見える（既存の記録テストと同じ扱い）。
        let editor = field.waitForExistence(timeout: 5) ? field : app.textViews["records.editor.memo"]
        XCTAssertTrue(editor.waitForExistence(timeout: 5))
        editor.tap()
        editor.typeText(text)
    }

    @MainActor private func dismissKeyboard(_ app: XCUIApplication) {
        // 見出しのタップは編集欄を閉じるだけで、入力した内容（下書き）は残る。
        let heading = app.descendants(matching: .any)["records.detail.heading"]
        if heading.waitForExistence(timeout: 5) { heading.tap() }
    }

    @MainActor private func assertStillEditingDetail(_ app: XCUIApplication, memo: String) {
        // After dismissing the alert, assert the visible detail and retained draft rather than the AX wrapper.
        XCTAssertTrue(app.buttons["records.detailBack"].waitForExistence(timeout: 5), "編集を続けると記録詳細に残る")
        XCTAssertTrue(app.buttons["receipt-tab"].isSelected, "編集を続けても記録タブから移動しない")
        dismissKeyboard(app)
        let memoRow = app.buttons["records.detail.memo"]
        XCTAssertTrue(memoRow.waitForExistence(timeout: 5), "記録詳細のメモを確認できる")
        XCTAssertTrue(memoRow.label.contains(memo), "編集を続けると未保存のメモが残る")
    }

    @MainActor func testDetailBackAsksBeforeDiscardingAnEdit() {
        continueAfterFailure = false
        let app = launch(fixture: "reconciliation")
        openDetailAndEditMemo(app, text: "keepMemo")

        tapWhenHittable(app.buttons["records.detailBack"], in: app)
        let keep = expectAlert(app, title: editTitle)
        XCTAssertTrue(keep.buttons["変更を保存"].exists)
        XCTAssertTrue(keep.buttons["保存せずに戻る"].exists)
        keep.buttons["編集を続ける"].tap()
        waitUntilGone(keep)
        assertStillEditingDetail(app, memo: "keepMemo")

        tapWhenHittable(app.buttons["records.detailBack"], in: app)
        let discard = expectAlert(app, title: editTitle)
        discard.buttons["保存せずに戻る"].tap()
        XCTAssertTrue(app.buttons[row].waitForExistence(timeout: 10), "保存せずに戻ると一覧に戻る")
        tapWhenHittable(app.buttons[row], in: app)
        XCTAssertTrue(app.buttons["records.detail.memo"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["records.detail.memo"].label.contains("keepMemo"), "保存していない編集が保存されている")
        app.terminate()
    }

    @MainActor func testDetailBackCanSaveTheEditAndReturn() {
        continueAfterFailure = false
        let app = launch(fixture: "reconciliation")
        openDetailAndEditMemo(app, text: "keepMemo")

        tapWhenHittable(app.buttons["records.detailBack"], in: app)
        let prompt = expectAlert(app, title: editTitle)
        prompt.buttons["変更を保存"].tap()
        XCTAssertTrue(app.buttons[row].waitForExistence(timeout: 10), "保存して戻ると一覧に戻る")
        tapWhenHittable(app.buttons[row], in: app)
        XCTAssertTrue(app.buttons["records.detail.memo"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["records.detail.memo"].label.contains("keepMemo"), "保存して戻ったのに編集が保存されていない")
        app.terminate()
    }

    @MainActor func testTabSwitchFromDetailAsksBeforeDiscardingAnEdit() {
        continueAfterFailure = false
        let app = launch(fixture: "reconciliation")
        openDetailAndEditMemo(app, text: "keepMemo")
        dismissKeyboard(app)

        tapWhenHittable(app.buttons["home-tab"], in: app)
        let keep = expectAlert(app, title: editTitle)
        keep.buttons["編集を続ける"].tap()
        waitUntilGone(keep)
        assertStillEditingDetail(app, memo: "keepMemo")

        tapWhenHittable(app.buttons["home-tab"], in: app)
        let discard = expectAlert(app, title: editTitle)
        discard.buttons["保存せずに戻る"].tap()
        XCTAssertTrue(app.otherElements["home.screen"].waitForExistence(timeout: 10), "保存せずに戻るとホームへ移る")
        app.terminate()
    }

    @MainActor func testUnchangedDetailLeavesWithoutAsking() {
        continueAfterFailure = false
        let app = launch(fixture: "reconciliation")
        app.buttons["receipt-tab"].tap()
        tapWhenHittable(app.buttons[row], in: app)
        XCTAssertTrue(app.buttons["records.detail.memo"].waitForExistence(timeout: 10))

        tapWhenHittable(app.buttons["records.detailBack"], in: app)
        XCTAssertTrue(app.buttons[row].waitForExistence(timeout: 10))
        XCTAssertFalse(app.alerts.firstMatch.exists, "編集していないのに確認が出ている")
        app.terminate()
    }
}
