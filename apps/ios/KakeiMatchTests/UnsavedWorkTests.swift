import Foundation
import Testing
@testable import KakeiMatch

/// 入力画面・記録詳細の「離れると消える作業」の検出（P0: 確認なしにデータが消える経路）。
/// 画面側の確認ダイアログは UI テスト（UnsavedWorkFlowTests）で見る。ここでは確認を出すかどうかの根拠になる判定を固定する。
@MainActor struct UnsavedWorkTests {
    // MARK: 支出・収入・振替の入力フォーム

    @Test func entryFormIsCleanUntilSomethingIsTyped() async throws {
        let repo = try KMFixtureLoader.load(named: "migration")
        let form = KMEntryFormModel(kind: .expense)
        await form.load(repo)
        #expect(form.error == nil)
        #expect(!form.hasUnsavedInput)

        form.amount = "1250"
        #expect(form.hasUnsavedInput)
        form.amount = ""
        #expect(!form.hasUnsavedInput, "打ち直して空に戻したなら失うものはない")

        form.payee = "合成ストア"
        #expect(form.hasUnsavedInput)
        form.payee = ""
        form.memo = "メモ"
        #expect(form.hasUnsavedInput)
    }

    @Test func entryFormIgnoresWhitespaceOnlyInputAndTapOnlySelections() async throws {
        let repo = try KMFixtureLoader.load(named: "migration")
        let form = KMEntryFormModel(kind: .expense)
        await form.load(repo)

        form.amount = "  "; form.payee = "\n"
        #expect(!form.hasUnsavedInput)

        // カテゴリ・口座・日付・「支出の計算に含めない」は選んだだけでは確認の対象にしない（打ち込んだ値がない）。
        form.categoryId = form.eligibleCategories.last?.id ?? ""
        form.accountId = form.accounts.last?.id ?? ""
        form.excludedFromSpending = true
        #expect(!form.hasUnsavedInput)
    }

    @Test func entryFormTreatsPrefilledStatementValuesAsUntouched() async throws {
        let repo = try KMFixtureLoader.load(named: "migration")
        let initial = KMEntryInitialValues(amountYen: 3280, payee: "合成明細", date: KMDate(rawValue: "2026-10-12"), accountId: nil)
        let form = KMEntryFormModel(kind: .expense, initialValues: initial)
        await form.load(repo)
        #expect(form.amount == "3280" && form.payee == "合成明細")
        #expect(!form.hasUnsavedInput, "照合の明細から開いて何も触らず閉じる操作に確認は要らない")

        form.amount = "3300"
        #expect(form.hasUnsavedInput)
        form.amount = "3280"
        #expect(!form.hasUnsavedInput)
    }

    @Test func entryFormHasNothingToLoseOnceSaved() async throws {
        let repo = try KMFixtureLoader.load(named: "migration")
        let form = KMEntryFormModel(kind: .income)
        await form.load(repo)
        form.amount = "45000"
        #expect(form.hasUnsavedInput)
        form.didSave = true
        #expect(!form.hasUnsavedInput)
    }

    // MARK: 給与

    private func payrollRepositories() -> KMRepositories {
        let category = KMCategory(id: "salary", name: "給与", isIncome: true, groupName: "収入")
        let account = KMAccount(id: "bank", name: "給与口座", accountType: .bank)
        let store = KMInMemoryStore(accounts: [account], categories: [category])
        return KMRepositories(
            transactions: store, accounts: store, categories: store, payees: store,
            receipts: store, statements: store, reconciliation: store, budgets: store,
            recurring: store, payroll: store, categoryLearning: store, settings: store)
    }

    @Test func payrollIsCleanAfterLoadAndDirtyOnlyWhenChanged() async {
        let model = KMPayrollModel()
        await model.load(payrollRepositories())
        #expect(model.error == nil)
        #expect(!model.hasUnsavedInput, "読み込みで入る既定のカテゴリ・支給日は入力に数えない")

        model.employerName = "架空商事"
        #expect(model.hasUnsavedInput)
        model.employerName = ""
        #expect(!model.hasUnsavedInput)

        model.netPay = "260000"
        #expect(model.hasUnsavedInput)
        model.saved = true
        #expect(!model.hasUnsavedInput, "登録済みなら失うものはない")
    }

    @Test func payrollWithASelectedPhotoCountsAsUnsaved() async {
        let model = KMPayrollModel()
        await model.load(payrollRepositories())
        model.selectImage(Data([0xFF, 0xD8, 0xFF]), contentType: "image/jpeg")
        #expect(model.hasUnsavedInput, "選んだ写真とマスクの設定は離れると消える")
    }

    // MARK: 記録詳細の編集

    @Test func recordEditIsUnsavedOnlyWhileTheDetailIsOpen() async throws {
        let repo = try KMFixtureLoader.load(named: "migration")
        let model = KMRecordsModel(); await model.configure(repo)
        #expect(!model.hasUnsavedEdit)
        let row = try #require(model.days.first?.records.first)
        await model.open(row)
        #expect(model.page == .detail && !model.hasUnsavedEdit)

        model.draft?.memo = "合成の編集メモ"
        #expect(model.hasUnsavedEdit)

        await model.backFromDetail()
        #expect(model.page == .list)
        #expect(!model.hasUnsavedEdit, "詳細を閉じたあとは originalDraft が残っていても未保存の編集ではない")
    }

    @Test func saveEditsReturnsTrueAndPersistsWhenTheEditIsValid() async throws {
        let repo = try KMFixtureLoader.load(named: "migration")
        let model = KMRecordsModel(); await model.configure(repo)
        let row = try #require(model.days.first?.records.first)
        await model.open(row)
        model.draft?.memo = "保存して戻る"

        #expect(await model.saveEdits())
        #expect(!model.hasUnsavedEdit && model.error == nil)
        #expect(try await repo.transactions.transaction(id: row.id)?.memo == "保存して戻る")
    }

    @Test func saveEditsKeepsTheScreenWhenSavingFails() async throws {
        let repo = try KMFixtureLoader.load(named: "migration")
        let model = KMRecordsModel(); await model.configure(repo)
        let row = try #require(model.days.first?.records.first)
        let before = try #require(try await repo.transactions.transaction(id: row.id))
        await model.open(row)
        model.draft?.amount = "1.5"; model.draft?.memo = "保存に失敗する編集"

        #expect(await model.saveEdits() == false)
        #expect(model.page == .detail && model.hasUnsavedEdit && model.error != nil)
        #expect(model.draft?.memo == "保存に失敗する編集", "失敗しても編集内容は画面に残る")
        #expect(try await repo.transactions.transaction(id: row.id)?.memo == before.memo)
    }

    // MARK: 離れる操作の判定

    @Test func blockerPrefersTheOpenEntryAndOnlyCountsVisibleRecords() {
        let work = KMUnsavedWork()
        #expect(work.blocker(entry: nil, recordsVisible: true) == nil, "何も登録されていなければ止めない")

        work.registerEntry(.expense) { true }
        work.registerRecordEdit(isDirty: { true }, save: { true })
        #expect(work.blocker(entry: .expense, recordsVisible: false) == .entryDraft)
        #expect(work.blocker(entry: nil, recordsVisible: true) == .recordEdit)
        #expect(work.blocker(entry: nil, recordsVisible: false) == nil,
                "記録タブの詳細が画面にないなら、古い判定が残っていても確認は出さない")
        #expect(work.blocker(entry: .receipt, recordsVisible: false) == nil,
                "判定を登録しない画面（レシートは下書きを自動保存する）は止めない")
    }

    @Test func registeringAgainReplacesTheStaleCheck() {
        let work = KMUnsavedWork()
        work.registerEntry(.expense) { true }
        #expect(work.hasUnsavedEntry(.expense))
        work.registerEntry(.expense) { false }
        #expect(!work.hasUnsavedEntry(.expense), "開き直した入力画面の判定が、破棄した前の画面の判定を置き換える")
    }

    @Test func saveRecordEditReportsTheHookResult() async {
        let work = KMUnsavedWork()
        #expect(await work.saveRecordEdit() == false, "保存の窓口がなければ成功扱いにしない")
        work.registerRecordEdit(isDirty: { true }, save: { false })
        #expect(await work.saveRecordEdit() == false)
        work.registerRecordEdit(isDirty: { true }, save: { true })
        #expect(await work.saveRecordEdit())
    }

    @Test func confirmationWordingMatchesTheAgreedCopy() {
        #expect(KMLeaveBlocker.entryDraft.title == "入力した内容は消えます。破棄しますか？")
        #expect(KMLeaveBlocker.recordEdit.title == "変更が保存されていません")
    }
}
