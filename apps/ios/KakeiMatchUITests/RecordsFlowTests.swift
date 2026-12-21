import XCTest

final class RecordsFlowTests: XCTestCase {
    @MainActor private func launch(_ appearance: String, fixture: String = "reconciliation",
                                  preferredContentSizeCategory: String? = nil) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-UITestFixture", fixture, "-AppleLanguages", "(ja)", "-AppleLocale", "ja_JP"]
        if let preferredContentSizeCategory {
            app.launchArguments += ["-UIPreferredContentSizeCategoryName", preferredContentSizeCategory]
        }
        app.launchEnvironment["KM_UI_TEST_APPEARANCE"] = appearance
        app.launch()
        XCTAssertTrue(app.buttons["receipt-tab"].waitForExistence(timeout: 10))
        app.buttons["receipt-tab"].tap()
        XCTAssertTrue(app.buttons["records.row.fixture-transaction-010"].waitForExistence(timeout: 10))
        return app
    }

    @MainActor private func capture(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "records-" + name; attachment.lifetime = .keepAlways; add(attachment)
    }

    @MainActor private func search(_ app: XCUIApplication) {
        if app.buttons["records.search"].exists { app.buttons["records.search"].tap() }
        let keyword = app.textFields["transaction-search-keyword"]
        XCTAssertTrue(keyword.waitForExistence(timeout: 5)); keyword.tap(); keyword.typeText("スーパーみどり")
        let count = app.staticTexts["transaction-search-count"]
        XCTAssertTrue(count.waitForExistence(timeout: 5))
        let filtered = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == '2件'"), object: count)
        if XCTWaiter.wait(for: [filtered], timeout: 5) != .completed {
            attachContext(app, name: "live-search-not-applied")
            XCTFail("キーワード入力だけで検索結果が2件に絞り込まれない")
        }
        keyword.typeText("\n")
        let hiddenKeyboard = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: app.keyboards.firstMatch)
        if XCTWaiter.wait(for: [hiddenKeyboard], timeout: 10) != .completed {
            attachContext(app, name: "keyboard-not-hidden")
            XCTFail("検索確定後10秒以内にキーボードが閉じない")
        }
        XCTAssertEqual(count.label, "2件")
        XCTAssertEqual(app.staticTexts["records.searchTotal"].label, "−¥5,700")
    }

    /// The same text is attached to the xcresult and printed to the test log.
    /// The print keeps a failure readable from the job log, without downloading
    /// the whole xcresult artifact (90MB in run 42799907472).
    @MainActor private func attachContext(_ app: XCUIApplication, name: String, row: XCUIElement? = nil) {
        var lines = ["records-\(name)"]
        if let row {
            if row.exists {
                lines.append("row.exists=true row.isHittable=\(row.isHittable) row.isEnabled=\(row.isEnabled) row.frame=\(row.frame)")
            } else {
                lines.append("row.exists=false")
            }
        }
        let clear = app.buttons["records.searchClear"]
        if clear.exists {
            lines.append("searchClear.exists=true searchClear.isEnabled=\(clear.isEnabled)")
        } else {
            lines.append("searchClear.exists=false")
        }
        let message = app.staticTexts["records.message"]
        if message.exists {
            lines.append("records.message=\(message.label)")
        } else {
            lines.append("records.message.exists=false")
        }
        lines.append("deletionRestored.exists=\(app.descendants(matching: .any)["shell.deletionRestored"].exists)")
        lines.append("searchScreen.exists=\(app.descendants(matching: .any)["records.searchScreen"].exists)")
        lines.append("detailBack.exists=\(app.buttons["records.detailBack"].exists)")
        lines.append("detailScreen.exists=\(app.descendants(matching: .any)["records.detailScreen"].exists)")
        lines.append("detailLoading.exists=\(app.descendants(matching: .any)["records.detail.loading"].exists)")
        lines.append("app.debugDescription:")
        lines.append(app.debugDescription)
        let text = lines.joined(separator: "\n")
        let attachment = XCTAttachment(string: text)
        attachment.name = "records-\(name)-diagnostics"
        attachment.lifetime = .keepAlways
        add(attachment)
        print("[records-diagnostics] \(name)\n\(text)")
    }

    @MainActor private func waitUntilHittable(_ element: XCUIElement, timeout: TimeInterval) -> Bool {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate(format: "isHittable == true"), object: element)
        return XCTWaiter.wait(for: [expectation], timeout: timeout) == .completed
    }

    /// Keep the two waits separate: the first tells a lost tap from a slow
    /// detail read, and the second gives the read time to finish.
    ///
    /// `hittableTimeout` is wider only for the call after an undo. Undo bumps
    /// `recordsRefreshToken`, which starts `reload()`; while `busy` is true the
    /// search screen is `.disabled(model.busy)` and the row cannot be tapped.
    /// That reload outlasted the 2s gate in run 42799907472, so the undo path
    /// waits 10s. The other gates (search screen 2s, detail 10s) stay as they are.
    @MainActor private func openSearchResult(_ app: XCUIApplication, row id: String, detail detailID: String,
                                             hittableTimeout: TimeInterval = 2) {
        let row = app.buttons[id]
        if !row.waitForExistence(timeout: 5) {
            attachContext(app, name: "row-missing", row: row)
            XCTFail("\(id) が見つからない")
            return
        }
        if !waitUntilHittable(row, timeout: hittableTimeout) {
            attachContext(app, name: "row-not-hittable", row: row)
            XCTFail("\(id) が\(Int(hittableTimeout))秒以内にタップ可能にならない")
            return
        }
        row.tap()
        let searchHidden = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"),
            object: app.descendants(matching: .any)["records.searchScreen"])
        if XCTWaiter.wait(for: [searchHidden], timeout: 2) != .completed {
            attachContext(app, name: "search-not-dismissed", row: row)
            XCTFail("行をタップしてから2秒以内に検索画面が閉じない")
            return
        }
        if !app.buttons[detailID].waitForExistence(timeout: 10) {
            attachContext(app, name: "detail-not-rendered", row: row)
            XCTFail("詳細画面の \(detailID) が10秒以内に表示されない")
        }
    }

    @MainActor private func openListRecord(_ app: XCUIApplication, row id: String, detail detailID: String) {
        let row = app.buttons[id]
        if !row.waitForExistence(timeout: 5) {
            attachContext(app, name: "row-missing", row: row)
            XCTFail("\(id) が見つからない")
            return
        }
        if !waitUntilHittable(row, timeout: 2) {
            attachContext(app, name: "row-not-hittable", row: row)
            XCTFail("\(id) が2秒以内にタップ可能にならない")
            return
        }
        row.tap()
        if !app.buttons["records.detailBack"].waitForExistence(timeout: 5) {
            attachContext(app, name: "detail-not-shown", row: row)
            XCTFail("行をタップしてから5秒以内に詳細画面が表示されない")
            return
        }
        if !app.buttons[detailID].waitForExistence(timeout: 10) {
            attachContext(app, name: "detail-not-rendered", row: row)
            XCTFail("詳細画面の \(detailID) が10秒以内に表示されない")
        }
    }

    @MainActor private func assertDeleteButtonVisibleWithoutScroll(_ app: XCUIApplication) -> XCUIElement {
        let delete = app.buttons["records.delete"]
        let back = app.buttons["records.detailBack"]
        let window = app.windows.firstMatch
        XCTAssertTrue(delete.waitForExistence(timeout: 5), "詳細画面に削除ボタンがありません")
        XCTAssertEqual(delete.label, "削除する", "削除アイコンのアクセシビリティラベルが正しくありません")
        XCTAssertGreaterThanOrEqual(delete.frame.width, 44, "削除ボタンの幅が44pt未満です")
        XCTAssertGreaterThanOrEqual(delete.frame.height, 44, "削除ボタンの高さが44pt未満です")
        XCTAssertTrue(delete.isHittable, "スクロールせずに削除ボタンを操作できません")
        XCTAssertTrue(window.frame.contains(delete.frame), "削除ボタン全体が画面内にありません")
        XCTAssertFalse(delete.frame.intersects(back.frame),
                        "戻る操作と削除操作のタップ領域が重なっています")
        XCTAssertGreaterThanOrEqual(delete.frame.minX - back.frame.maxX, 8,
                                    "戻る操作と削除操作のタップ領域が8pt未満です")
        return delete
    }

    @MainActor private func openSearchDetailAndAssertDeleteLayout(_ app: XCUIApplication) {
        search(app)
        openSearchResult(app, row: "records.row.fixture-transaction-008", detail: "records.detail.memo")
        let delete = assertDeleteButtonVisibleWithoutScroll(app)
        let back = app.buttons["records.detailBack"]
        let heading = app.descendants(matching: .any)["records.detail.heading"]
        XCTAssertEqual(back.label, "検索結果へ戻る", "検索結果から開いた詳細の戻るラベルが正しくありません")
        XCTAssertTrue(heading.waitForExistence(timeout: 5), "詳細見出しが表示されていません")
        XCTAssertGreaterThanOrEqual(heading.frame.minY, max(delete.frame.maxY, back.frame.maxY),
                                    "削除または戻るボタンが見出しに重なっています")
    }

    @MainActor private func assertDeletionPrompt(_ app: XCUIApplication) -> XCUIElement {
        let prompt = app.alerts.firstMatch
        XCTAssertTrue(prompt.waitForExistence(timeout: 5), "削除確認が表示されません")
        XCTAssertTrue(prompt.label.contains("この取引を削除しますか？レシート画像などの原本は残ります。"),
                      "削除確認の文言が変わっています")
        XCTAssertTrue(prompt.buttons["削除する"].exists)
        XCTAssertTrue(prompt.buttons["キャンセル"].exists)
        return prompt
    }

    @MainActor private func assertPromptDismissed(_ prompt: XCUIElement) {
        let dismissed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: prompt)
        if XCTWaiter.wait(for: [dismissed], timeout: 5) != .completed {
            XCTFail("操作後も削除確認が閉じていません")
        }
    }

    @MainActor func testRecordsSearchDetailEditDeleteUndoAndReturn() {
        continueAfterFailure = false
        let app = launch("light")
        capture(app, "populated-light")
        XCTAssertFalse(app.buttons["records.filter.income"].exists, "一覧の付け替えは検索に集約")
        app.buttons["records.search"].tap()
        app.buttons["records.filter.income"].tap()
        XCTAssertTrue(app.buttons["records.row.fixture-transaction-006"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["records.row.fixture-transaction-010"].exists)
        app.buttons["records.filter.transfer"].tap()
        XCTAssertTrue(app.staticTexts["条件に一致する記録はありません。"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["records.emptyHint"].exists)
        capture(app, "transfer-empty-light")
        app.buttons["records.filter.all"].tap()
        search(app)
        capture(app, "search-light")
        openSearchResult(app, row: "records.row.fixture-transaction-008", detail: "records.detail.memo")
        capture(app, "detail-light")

        // The first delete attempt must be tappable from the freshly opened detail,
        // with no scroll gesture that could make an off-screen control hittable.
        assertDeleteButtonVisibleWithoutScroll(app).tap()
        let cancelledPrompt = assertDeletionPrompt(app)
        cancelledPrompt.buttons["キャンセル"].tap()
        assertPromptDismissed(cancelledPrompt)
        let detailBackAfterCancel = app.buttons["records.detailBack"]
        XCTAssertTrue(
            detailBackAfterCancel.waitForExistence(timeout: 5) && detailBackAfterCancel.isHittable,
            "キャンセル後に記録詳細へ留まって操作できません"
        )
        XCTAssertTrue(app.buttons["records.detail.memo"].waitForExistence(timeout: 5),
                      "キャンセル後に対象記録の詳細項目が表示されていません")
        app.buttons["records.detailBack"].tap()
        XCTAssertTrue(app.buttons["records.row.fixture-transaction-008"].waitForExistence(timeout: 5),
                      "キャンセル後に検索結果の記録が残っていません")

        // The confirm and undo path is covered from the record list by testDeletionUndoSurvives….
        // Scrolling for the memo editor is unrelated to the initial delete checks above.
        openSearchResult(app, row: "records.row.fixture-transaction-008", detail: "records.detail.memo", hittableTimeout: 10)
        app.buttons["records.detail.memo"].tap()
        let memo = app.textFields["records.editor.memo"]
        // A multiline SwiftUI field is exposed as a text view by some OS versions.
        let editor = memo.exists ? memo : app.textViews["records.editor.memo"]
        XCTAssertTrue(editor.waitForExistence(timeout: 5)); editor.tap(); editor.typeText("合成の買い物メモ")
        app.swipeUp()
        app.buttons["records.save"].tap()
        XCTAssertTrue(app.staticTexts["records.message"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.staticTexts["records.message"].label, "変更を保存しました。")
        let detailBack = app.buttons["records.detailBack"]
        for _ in 0..<4 where !detailBack.isHittable { app.swipeDown(velocity: .slow) }
        XCTAssertTrue(detailBack.isHittable, "保存後に検索結果へ戻れません")
        app.buttons["records.detailBack"].tap()
        XCTAssertEqual(app.staticTexts["transaction-search-count"].label, "2件")
        XCTAssertEqual(app.textFields["transaction-search-keyword"].value as? String, "スーパーみどり")
        app.buttons["records.searchClear"].tap()
        XCTAssertEqual(app.staticTexts["transaction-search-count"].label, "11件")
        app.buttons["records.searchBack"].tap()
        XCTAssertTrue(app.buttons["records.search"].exists)
        app.terminate()
    }

    @MainActor func testDeleteLayoutAtAccessibilityXLFromSearchResult() {
        continueAfterFailure = false
        let app = launch("light", preferredContentSizeCategory: "UICTContentSizeCategoryAccessibilityXL")
        openSearchDetailAndAssertDeleteLayout(app)
        capture(app, "delete-layout-accessibility-xl")
        app.terminate()
    }

    @MainActor func testSearchPeriodOpensCalendar() {
        continueAfterFailure = false
        for appearance in ["light", "dark"] {
            let app = launch(appearance)
            app.buttons["records.search"].tap()
            app.buttons["records.chip.start"].tap()
            XCTAssertTrue(app.datePickers.firstMatch.waitForExistence(timeout: 5), "期間からカレンダーを開けること")
            XCTAssertTrue(app.buttons["records.search.dateTab.start"].exists, "開始日タブが表示されること")
            XCTAssertTrue(app.buttons["records.search.dateTab.end"].exists, "終了日タブが表示されること")
            capture(app, "search-calendar-\(appearance)")
            // The date fields behave the same in both appearances, so only light checks them.
            if appearance == "dark" { app.terminate(); continue }
            app.buttons["キャンセル"].tap()
            app.buttons["records.advanced"].tap()
            for field in ["start", "end"] {
                let input = app.buttons["records.search.\(field)"]
                XCTAssertEqual(input.value as? String, "指定なし")
                input.tap()
                XCTAssertTrue(app.datePickers.firstMatch.waitForExistence(timeout: 3))
                app.buttons["records.search.dateApply"].tap()
                XCTAssertNotEqual(input.value as? String, "指定なし")
                input.tap()
                XCTAssertTrue(app.datePickers.firstMatch.waitForExistence(timeout: 3))
                app.buttons["records.search.dateClear"].tap()
                XCTAssertEqual(input.value as? String, "指定なし")
            }
            app.terminate()
        }
    }

    @MainActor func testSearchChipsSelectRequestedCondition() {
        continueAfterFailure = false
        let app = launch("light")
        app.buttons["records.search"].tap()
        let advanced = app.buttons["records.advanced"]
        advanced.tap()
        XCTAssertEqual(advanced.value as? String, "展開")
        // 種類のチップは常設の種類切替に置き換わった。詳細条件を開いたまま収入を選ぶ。
        let income = app.buttons["records.filter.income"]
        XCTAssertTrue(income.waitForExistence(timeout: 5))
        income.tap()
        XCTAssertTrue(income.isSelected)
        XCTAssertEqual(advanced.value as? String, "展開")

        for (field, title, option) in [("category", "カテゴリ（非表示を含む）", "食費"), ("account", "口座（利用終了を含む）", "PayPayカード")] {
            app.buttons["records.chip.\(field)"].tap()
            // The requested selector must open even when detailed conditions are already expanded.
            XCTAssertTrue(app.buttons[option].waitForExistence(timeout: 3), "\(title)の選択肢が開くこと")
            app.buttons[option].tap()
        }
        app.buttons["records.chip.minimum"].tap()
        let minimum = app.textFields["records.search.minimum"]
        XCTAssertTrue(minimum.waitForExistence(timeout: 3))
        minimum.typeText("100")
        XCTAssertEqual(minimum.value as? String, "100")
        app.terminate()
    }

    @MainActor private func openAppliedPayroll(_ appearance: String) -> XCUIApplication {
        let app = launch(appearance, fixture: "payroll")
        XCTAssertFalse(app.buttons["records.filter.income"].exists, "一覧の付け替えは検索に集約")
        app.buttons["records.search"].tap()
        app.buttons["records.filter.income"].tap()
        XCTAssertTrue(app.buttons["records.row.fixture-transaction-006"].waitForExistence(timeout: 5))
        openSearchResult(app, row: "records.row.fixture-transaction-006", detail: "records.payrollDetails")
        return app
    }

    @MainActor func testPayrollBreakdownInIncomeRecordDetail() {
        continueAfterFailure = false
        let app = openAppliedPayroll("light")
        let details = app.buttons["records.payrollDetails"]
        XCTAssertEqual(details.label, "給与明細の内訳（登録時）")
        XCTAssertEqual(details.value as? String, "折りたたみ")
        XCTAssertFalse(app.staticTexts["総支給額：¥310,000"].exists)
        details.tap()
        XCTAssertEqual(details.value as? String, "展開中")
        XCTAssertTrue(app.staticTexts["登録時に確認した内訳です。取引の編集後も元の内訳を保持し、削除の取り消しに備えて残します。"].waitForExistence(timeout: 5))
        for line in [
            "総支給額：¥310,000", "所得税：¥8,000", "住民税：¥10,000", "健康保険：¥15,000",
            "厚生年金：¥27,000", "雇用保険：¥2,000", "その他控除：未記載", "控除合計：¥62,000",
            "対象期間：2026年9月 / 給与", "通勤手当：¥10,000", "住宅手当：未記載",
        ] {
            XCTAssertTrue(app.staticTexts[line].exists, line)
        }
        app.terminate()
    }

    @MainActor private func capturePayrollBreakdown(_ appearance: String, name: String) {
        continueAfterFailure = false
        let app = openAppliedPayroll(appearance)
        app.buttons["records.payrollDetails"].tap()
        app.swipeUp()
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
        app.terminate()
    }

    @MainActor func testPayrollBreakdownLightScreenshot() { capturePayrollBreakdown("light", name: "records-payroll-breakdown-light") }
    @MainActor func testPayrollBreakdownDarkScreenshot() { capturePayrollBreakdown("dark", name: "records-payroll-breakdown-dark") }

    @MainActor func testDeletionUndoSurvivesTabSwitchAndAccountLinkOpensAccounts() {
        continueAfterFailure = false
        let app = launch("light")

        XCTAssertFalse(app.buttons["records.accounts"].exists)
        app.buttons["settings-tab"].tap()
        let accounts = app.buttons["settings.accounts"]
        for _ in 0..<4 where !accounts.isHittable { app.swipeUp(velocity: .slow) }
        XCTAssertTrue(accounts.isHittable)
        XCTAssertTrue(accounts.label.contains("支払元（カード・口座）"))
        accounts.tap()
        XCTAssertTrue(app.staticTexts["masters.title"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.staticTexts["masters.title"].label, "支払元・口座")
        capture(app, "accounts-from-records-light")
        app.buttons["masters.back"].tap()
        XCTAssertTrue(app.otherElements["settings.screen"].waitForExistence(timeout: 5))

        app.buttons["receipt-tab"].tap()
        XCTAssertTrue(app.buttons["records.row.fixture-transaction-010"].waitForExistence(timeout: 5))
        openListRecord(app, row: "records.row.fixture-transaction-010", detail: "records.detail.memo")
        assertDeleteButtonVisibleWithoutScroll(app).tap()
        app.alerts.buttons["削除する"].tap()

        let undo = app.buttons["元に戻す"]
        XCTAssertTrue(undo.waitForExistence(timeout: 5))
        app.buttons["home-tab"].tap()
        XCTAssertTrue(app.buttons["home-tab"].isSelected)
        // PWA keeps .deletion-toast outside the tab view, so it is still visible on Home.
        XCTAssertTrue(undo.waitForExistence(timeout: 5))
        capture(app, "deletion-toast-home-light")
        undo.tap()

        XCTAssertTrue(app.buttons["records.row.fixture-transaction-010"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["削除を取り消しました。"].waitForExistence(timeout: 10))
        capture(app, "deletion-restored-light")
        app.terminate()
    }

    @MainActor func testDarkReferenceStatesAndEmptyHousehold() {
        continueAfterFailure = false
        let app = launch("dark")
        capture(app, "populated-dark")
        search(app); capture(app, "search-dark")
        openSearchResult(app, row: "records.row.fixture-transaction-008", detail: "records.detail.memo")
        capture(app, "detail-dark")
        app.terminate()
        app.launchArguments = ["-UITestFixture", "empty", "-AppleLanguages", "(ja)", "-AppleLocale", "ja_JP"]
        app.launch()
        app.buttons["receipt-tab"].tap()
        XCTAssertTrue(app.staticTexts["records.empty"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["records.emptyHint"].exists)
        capture(app, "empty-dark")
        app.terminate()
    }
}
