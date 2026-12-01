import Foundation
import Testing
@testable import KakeiMatch

@MainActor struct ReconciliationModelTests {
    @Test func fixtureSummaryMatchesPWAGoldenAndManualMatchUndo() async throws {
        let repositories = try KMFixtureLoader.load(named: "reconciliation")
        let model = KMReconciliationModel(); await model.load(repositories)
        #expect(model.errorMessage == nil)
        #expect(model.presentation.needsReview == 1 && model.presentation.unmatched == 2 && model.presentation.matched.count == 4 && model.presentation.waiting == 2)
        let row = try #require(model.presentation.pending.first)
        #expect(row.statement.merchant == "青空食堂" && row.reason == "金額が¥20違います")
        let candidate = try #require(row.candidates.first)
        await model.perform(.confirm(statement: row.id, receipt: candidate.receiptId), repositories: repositories)
        #expect(model.errorMessage == nil)
        #expect(model.presentation.needsReview == 0 && model.presentation.matched.count == 5)
        let manual = try #require(model.presentation.matched.first { $0.source == .user })
        #expect(try await repositories.transactions.transaction(id: candidate.transaction.id)?.amountYen == -880)
        await model.perform(.undo(manual.id), repositories: repositories)
        #expect(model.errorMessage == nil)
        #expect(model.presentation.needsReview == 1 && model.presentation.matched.count == 4)
        #expect(try await repositories.transactions.transaction(id: candidate.transaction.id)?.amountYen == -860)
    }
    @Test func historyFixtureSpreadsTheFourMatchesAcrossTwoMonthsAndTwoCards() async throws {
        let repositories = try KMFixtureLoader.load(named: "reconciliation-history")
        let model = KMReconciliationModel(); await model.load(repositories)
        #expect(model.errorMessage == nil)
        // 置き直しても、照合の結果（件数）は「reconciliation」と同じ。
        #expect(model.presentation.needsReview == 1 && model.presentation.unmatched == 2 && model.presentation.matched.count == 4)
        let statements = Dictionary(uniqueKeysWithValues: model.statements.map { ($0.id, $0) })
        let byMonth = KMReconciliationHistoryGroups.make(model.presentation.matched, statement: { statements[$0.statementId] }, by: .month)
        #expect(byMonth.map(\.id) == ["month.2026-10", "month.2026-09"])
        #expect(byMonth.map { $0.items.map(\.statementId) } == [["fixture-statement-3", "fixture-statement-1"],
                                                                 ["fixture-statement-4", "fixture-statement-6"]])
        let byProvider = KMReconciliationHistoryGroups.make(model.presentation.matched, statement: { statements[$0.statementId] }, by: .provider)
        #expect(byProvider.map(\.id) == ["provider.paypay_card", "provider.rakuten_card"])
        #expect(byProvider.map { $0.items.map(\.statementId) } == [["fixture-statement-1", "fixture-statement-4"],
                                                                    ["fixture-statement-3", "fixture-statement-6"]])
        // 通常の fixture は1か月・1枚のままで、グループは1つ（見出しなし）。
        let plain = try KMFixtureLoader.load(named: "reconciliation")
        let plainModel = KMReconciliationModel(); await plainModel.load(plain)
        let plainStatements = Dictionary(uniqueKeysWithValues: plainModel.statements.map { ($0.id, $0) })
        for grouping in KMReconciliationHistoryGrouping.allCases {
            #expect(KMReconciliationHistoryGroups.make(plainModel.presentation.matched, statement: { plainStatements[$0.statementId] }, by: grouping).count == 1)
        }
    }
    @Test func rejectRerunsBeforeIgnoreAndNeverMutatesCandidate() async throws {
        let repositories = try KMFixtureLoader.load(named: "reconciliation")
        let model = KMReconciliationModel(); await model.load(repositories)
        let row = try #require(model.presentation.pending.first), candidate = try #require(row.candidates.first)
        await model.perform(.reject(statement: row.id, receipt: candidate.receiptId), repositories: repositories)
        #expect(model.errorMessage == nil)
        #expect(model.presentation.pending.first { $0.id == row.id }?.hasCandidates == false)
        await model.perform(.ignore(row.id), repositories: repositories)
        #expect(model.errorMessage == nil && model.presentation.ignored.count == 1)
        #expect(try await repositories.transactions.transaction(id: candidate.transaction.id)?.amountYen == -860)
    }
    @Test func markAndClearReturnsToPendingWithoutAutomaticRegistration() async throws {
        let repositories = try KMFixtureLoader.load(named: "reconciliation")
        let model = KMReconciliationModel(); await model.load(repositories)
        let row = try #require(model.presentation.pending.first { $0.status == .unmatchedStatement })
        await model.perform(.suspect(row.id), repositories: repositories)
        #expect(model.errorMessage == nil && model.presentation.suspected.count == 1 && model.presentation.unmatched == 1)
        await model.perform(.clearSuspected(row.id), repositories: repositories)
        #expect(model.errorMessage == nil && model.presentation.suspected.isEmpty && model.presentation.unmatched == 2)
        #expect(try await repositories.reconciliation.resolutions().count == 4)
    }
    @Test func registerNoReceiptAndMissingCategoryDoesNotWrite() async throws {
        let repositories = try KMFixtureLoader.load(named: "reconciliation")
        let model = KMReconciliationModel(); await model.load(repositories)
        let row = try #require(model.presentation.pending.first { $0.status == .unmatchedStatement })
        await model.perform(.register(statement: row.id, category: "", destination: nil, excluded: false, account: nil), repositories: repositories)
        #expect(model.errorMessage == "カテゴリを選択してください。")
        #expect(try await repositories.reconciliation.resolutions().count == 4)
        let category = try #require(model.categories.first)
        await model.perform(.register(statement: row.id, category: category.id, destination: nil, excluded: true, account: nil), repositories: repositories)
        #expect(model.errorMessage == nil && model.presentation.unmatched == 1)
        let resolution = try #require(try await repositories.reconciliation.resolutions().first { $0.statementId == row.id })
        let id = try #require(resolution.actualTransactionId)
        #expect(try await repositories.transactions.transaction(id: id)?.excludedFromSpending == true)
        // PWA does not add no_receipt decisions to the same_expense history.
        #expect(model.presentation.matched.count == 4)
    }
    @Test func registerAsksForTheAccountWhenSeveralAreMappedToTheProvider() async throws {
        let repositories = try KMFixtureLoader.load(named: "reconciliation")
        let model = KMReconciliationModel(); await model.load(repositories)
        let row = try #require(model.presentation.pending.first { $0.status == .unmatchedStatement })
        let start = KMDate(instant: repositories.referenceDate)
        let first = KMAccount(id: "extra-first", name: "別名カード（本人）", accountType: .creditCard, statementProvider: row.statement.provider)
        let second = KMAccount(id: "extra-second", name: "別名カード（家族）", accountType: .creditCard, statementProvider: row.statement.provider)
        try await repositories.accounts.createAccount(first, startingBalanceYen: 0, startingDate: start)
        try await repositories.accounts.createAccount(second, startingBalanceYen: 0, startingDate: start)
        await model.load(repositories)
        let choices = model.registrationChoices(for: row.id)
        #expect(choices.count >= 2 && Set(choices.map(\.id)).isSuperset(of: [first.id, second.id]))
        let category = try #require(model.categories.first)
        let before = try await repositories.reconciliation.resolutions().count

        await model.perform(.register(statement: row.id, category: category.id, destination: nil, excluded: false, account: nil), repositories: repositories)
        #expect(model.errorMessage == "支払元を選択してください。")
        #expect(try await repositories.reconciliation.resolutions().count == before)

        await model.perform(.register(statement: row.id, category: category.id, destination: nil, excluded: false, account: second.id), repositories: repositories)
        #expect(model.errorMessage == nil)
        let resolution = try #require(try await repositories.reconciliation.resolutions().first { $0.statementId == row.id })
        #expect(resolution.accountId == second.id)
        let recordId = try #require(resolution.actualTransactionId)
        #expect(try await repositories.transactions.transaction(id: recordId)?.accountId == second.id)
    }
    @Test func registerOffersNoChoiceWhenOneAccountIsMappedToTheProvider() async throws {
        let repositories = try KMFixtureLoader.load(named: "empty")
        let card = KMAccount(id: "paypay-only", name: "PayPayカード", accountType: .creditCard, statementProvider: .paypayCard)
        try await repositories.accounts.createAccount(card, startingBalanceYen: 0, startingDate: KMDate(instant: repositories.referenceDate))
        let model = KMReconciliationModel(); await model.load(repositories)
        let csv = Data(("利用日/キャンセル日,利用店名・商品名,利用者,決済方法,支払区分,利用金額,手数料,支払総額,当月支払金額,翌月以降繰越金額,調整額,当月お支払日\n"
            + "2026/10/01,合成店,本人,PayPayクレジット,1回,1000,0,1000,1000,0,0,2026/11/27\n").utf8)
        await model.importCSV(csv, provider: .paypayCard, repositories: repositories)
        let row = try #require(model.presentation.pending.first { $0.status == .unmatchedStatement })
        #expect(model.registrationChoices(for: row.id).map(\.id) == [card.id])
    }
    @Test func staleCandidateCannotOverwriteEditedRecordAndRetryIsVisible() async throws {
        let repositories = try KMFixtureLoader.load(named: "reconciliation")
        let model = KMReconciliationModel(); await model.load(repositories)
        let row = try #require(model.presentation.pending.first), candidate = try #require(row.candidates.first)
        let original = candidate.transaction
        _ = try await repositories.transactions.saveManual(.init(kind: .expense, amountYen: 900, date: original.date,
            payeeName: original.payeeName ?? "", categoryId: try #require(original.categoryId), accountId: original.accountId,
            importedId: original.importedId ?? "test-edit"), id: original.id)
        await model.perform(.confirm(statement: row.id, receipt: candidate.receiptId), repositories: repositories)
        #expect(model.errorMessage == "照合の後に記録が変更されました。もう一度照合してから確認してください。")
        #expect(try await repositories.transactions.transaction(id: original.id)?.amountYen == -900)
        var decision = try #require(try await repositories.reconciliation.resolutions().first)
        decision.status = .failed
        try await repositories.reconciliation.saveResolution(decision)
        await model.load(repositories)
        #expect(model.presentation.failures.count == 1 && model.presentation.matched.count == 3)
        await model.perform(.retry(decision), repositories: repositories)
        #expect(model.errorMessage == nil && model.presentation.failures.isEmpty && model.presentation.matched.count == 4)
    }
    @Test func csvImportExplicitlyRunsAndDuplicateReimportStillRuns() async throws {
        let repositories = try KMFixtureLoader.load(named: "empty")
        let model = KMReconciliationModel(); await model.load(repositories)
        let csv = Data(("利用日/キャンセル日,利用店名・商品名,利用者,決済方法,支払区分,利用金額,手数料,支払総額,当月支払金額,翌月以降繰越金額,調整額,当月お支払日\n"
            + "2026/10/01,合成店,本人,PayPayクレジット,1回,1000,0,1000,1000,0,0,2026/11/27\n").utf8)
        await model.importCSV(csv, provider: .paypayCard, repositories: repositories)
        #expect(model.errorMessage == nil)
        #expect(model.statements.count == 1 && model.presentation.unmatched == 1)
        #expect(model.message == "1件を取り込み、照合しました。重複 0件。")
        let first = try #require(model.run?.runId)
        await model.importCSV(csv, provider: .paypayCard, repositories: repositories)
        #expect(model.errorMessage == nil && model.run?.runId != first)
        #expect(model.statements.count == 1 && model.imports.count == 1)
        #expect(model.message == "0件を取り込み、照合しました。重複 1件。")
        await model.importCSV(Data("不正なCSV".utf8), provider: .paypayCard, repositories: repositories)
        #expect(model.errorMessage != nil)
        #expect(model.statements.count == 1 && model.imports.count == 1)
    }
    /// 取り込みごとの内訳は持たない。取り込んだ直後は、件数が文言と結果の枠（記録なし）に出る。
    @Test func countsAreShownRightAfterAnImportWithoutAPerImportBreakdown() async throws {
        let repositories = try KMFixtureLoader.load(named: "empty")
        let model = KMReconciliationModel(); await model.load(repositories)
        let csv = Data(("利用日/キャンセル日,利用店名・商品名,利用者,決済方法,支払区分,利用金額,手数料,支払総額,当月支払金額,翌月以降繰越金額,調整額,当月お支払日\n"
            + "2026/10/01,合成店,本人,PayPayクレジット,1回,1000,0,1000,1000,0,0,2026/11/27\n").utf8)
        await model.importCSV(csv, provider: .paypayCard, repositories: repositories)
        #expect(model.errorMessage == nil)
        #expect(model.message == "1件を取り込み、照合しました。重複 0件。")
        #expect(model.statements.count == 1 && model.presentation.unmatched == 1)
        #expect(model.imports.count == 1)
    }
    @Test func rerunAndConfigurationFailureAreVisible() async throws {
        let model = KMReconciliationModel(); await model.load(nil)
        #expect(model.errorMessage != nil && !model.isLoading)
        let repositories = try KMFixtureLoader.load(named: "reconciliation")
        await model.load(repositories); await model.rerun(repositories)
        #expect(model.errorMessage == nil)
        #expect(model.runFeedback == "照合しました。新しく一致したものはありません。")
    }
    @Test func unmatchedEntryInitialValuesUseMerchantCategoryRuleAndStayEmptyWithoutRule() async throws {
        let repositories = try KMFixtureLoader.load(named: "reconciliation")
        let model = KMReconciliationModel(); await model.load(repositories)
        let unmatchedRows = model.presentation.pending.filter { $0.status == .unmatchedStatement && !$0.hasCandidates }
        #expect(unmatchedRows.count >= 2)
        let rowWithRule = unmatchedRows[0]
        let rowWithoutRule = unmatchedRows[1]

        let initialWithoutRule = await model.entryInitialValues(for: rowWithRule.statement, repositories: repositories)
        #expect(initialWithoutRule.categoryId == nil)
        let formWithoutRule = KMEntryFormModel(kind: .expense, initialValues: initialWithoutRule)
        await formWithoutRule.load(repositories)
        #expect(formWithoutRule.error == nil && formWithoutRule.categoryId.isEmpty)

        let targetCategory = try #require(model.categories.first)
        let alternativeCategory = try #require(model.categories.dropFirst().first)
        let normalizedMerchant = KMCategoryLearningService.normalizeName(rowWithRule.statement.merchant)
        for index in 1...3 {
            try await repositories.categoryLearning.saveCategoryObservation(KMCategoryLearningObservation(
                targetType: .categoryLearning, receiptId: "unmatched-rule-obs-\(index)",
                normalizedMerchant: normalizedMerchant, merchantCategoryId: targetCategory.id,
                items: [], confirmedAt: repositories.referenceDate))
        }
        await model.load(repositories)

        let initialWithRule = await model.entryInitialValues(for: rowWithRule.statement, repositories: repositories)
        #expect(initialWithRule.categoryId == targetCategory.id)
        let formWithRule = KMEntryFormModel(kind: .expense, initialValues: initialWithRule)
        await formWithRule.load(repositories)
        #expect(formWithRule.error == nil && formWithRule.categoryId == targetCategory.id)

        formWithRule.categoryId = alternativeCategory.id
        #expect(formWithRule.categoryId == alternativeCategory.id)

        let otherInitial = await model.entryInitialValues(for: rowWithoutRule.statement, repositories: repositories)
        #expect(otherInitial.categoryId == nil)
        let otherForm = KMEntryFormModel(kind: .expense, initialValues: otherInitial)
        await otherForm.load(repositories)
        #expect(otherForm.error == nil && otherForm.categoryId.isEmpty)
    }
    @Test func unmatchedEntryInitialValuesResolveStandardAccountNameAndPersistProvider() async throws {
        let repositories = try KMFixtureLoader.load(named: "empty")
        let card = KMAccount(id: "paypay-card-standard", name: "PayPayカード", accountType: .creditCard, statementProvider: nil)
        try await repositories.accounts.createAccount(card, startingBalanceYen: 0, startingDate: KMDate(instant: repositories.referenceDate))
        let model = KMReconciliationModel(); await model.load(repositories)
        let csv = Data(("利用日/キャンセル日,利用店名・商品名,利用者,決済方法,支払区分,利用金額,手数料,支払総額,当月支払金額,翌月以降繰越金額,調整額,当月お支払日\n"
            + "2026/10/01,合成店,本人,PayPayクレジット,1回,1000,0,1000,1000,0,0,2026/11/27\n").utf8)
        await model.importCSV(csv, provider: .paypayCard, repositories: repositories)
        #expect(model.errorMessage == nil)
        let row = try #require(model.presentation.pending.first { $0.status == .unmatchedStatement })
        #expect(try await repositories.accounts.accounts(includeClosed: true).first { $0.id == card.id }?.statementProvider == nil)

        let initial = await model.entryInitialValues(for: row.statement, repositories: repositories)
        #expect(initial.accountId == card.id)
        let form = KMEntryFormModel(kind: .expense, initialValues: initial)
        await form.load(repositories)
        #expect(form.error == nil && form.accountId == card.id)

        let savedAccounts = try await repositories.accounts.accounts(includeClosed: true)
        #expect(savedAccounts.count == 1)
        #expect(savedAccounts[0].statementProvider == .paypayCard)
        #expect(model.accounts.first { $0.id == card.id }?.statementProvider == .paypayCard)

        // Once saved, renaming the account still resolves via statementProvider (step 1).
        var renamed = savedAccounts[0]
        renamed.name = "メインカード"
        try await repositories.accounts.saveAccount(renamed)
        await model.load(repositories)
        let secondInitial = await model.entryInitialValues(for: row.statement, repositories: repositories)
        #expect(secondInitial.accountId == card.id)
    }
    @Test func unmatchedEntryInitialValuesLeaveAccountEmptyWithoutMatchingAccount() async throws {
        let repositories = try KMFixtureLoader.load(named: "empty")
        let other = KMAccount(id: "other-card", name: "別名カード", accountType: .creditCard, statementProvider: nil)
        try await repositories.accounts.createAccount(other, startingBalanceYen: 0, startingDate: KMDate(instant: repositories.referenceDate))
        let model = KMReconciliationModel(); await model.load(repositories)
        let csv = Data(("利用日/キャンセル日,利用店名・商品名,利用者,決済方法,支払区分,利用金額,手数料,支払総額,当月支払金額,翌月以降繰越金額,調整額,当月お支払日\n"
            + "2026/10/01,合成店,本人,PayPayクレジット,1回,1000,0,1000,1000,0,0,2026/11/27\n").utf8)
        await model.importCSV(csv, provider: .paypayCard, repositories: repositories)
        #expect(model.errorMessage == nil)
        let row = try #require(model.presentation.pending.first { $0.status == .unmatchedStatement })

        let initial = await model.entryInitialValues(for: row.statement, repositories: repositories)
        #expect(initial.accountId == nil)
        let form = KMEntryFormModel(kind: .expense, initialValues: initial)
        await form.load(repositories)
        #expect(form.error == nil && form.accountId.isEmpty)

        let savedAccounts = try await repositories.accounts.accounts(includeClosed: true)
        #expect(savedAccounts.count == 1)
        #expect(savedAccounts[0].statementProvider == nil)
    }
    @Test func accountLinkPromptAppearsForUnresolvedProviderAndSavesSelection() async throws {
        let repositories = try KMFixtureLoader.load(named: "empty")
        let other = KMAccount(id: "other-card", name: "メインカード", accountType: .creditCard, statementProvider: nil)
        try await repositories.accounts.createAccount(other, startingBalanceYen: 0, startingDate: KMDate(instant: repositories.referenceDate))
        let model = KMReconciliationModel(); await model.load(repositories)
        let csv = Data(("利用日/キャンセル日,利用店名・商品名,利用者,決済方法,支払区分,利用金額,手数料,支払総額,当月支払金額,翌月以降繰越金額,調整額,当月お支払日\n"
            + "2026/10/01,合成店,本人,PayPayクレジット,1回,1000,0,1000,1000,0,0,2026/11/27\n").utf8)
        await model.importCSV(csv, provider: .paypayCard, repositories: repositories)
        #expect(model.errorMessage == nil)
        #expect(model.accountLinkPrompt?.provider == .paypayCard)

        await model.linkAccount(id: other.id, repositories: repositories)
        #expect(model.errorMessage == nil)
        #expect(model.accountLinkPrompt == nil)

        let savedAccounts = try await repositories.accounts.accounts(includeClosed: true)
        #expect(savedAccounts.first { $0.id == other.id }?.statementProvider == .paypayCard)
        #expect(model.accounts.first { $0.id == other.id }?.statementProvider == .paypayCard)

        let row = try #require(model.presentation.pending.first { $0.status == .unmatchedStatement })
        let initial = await model.entryInitialValues(for: row.statement, repositories: repositories)
        #expect(initial.accountId == other.id)
    }
    @Test func accountLinkPromptDoesNotAppearWhenProviderIsResolved() async throws {
        let csv = Data(("利用日/キャンセル日,利用店名・商品名,利用者,決済方法,支払区分,利用金額,手数料,支払総額,当月支払金額,翌月以降繰越金額,調整額,当月お支払日\n"
            + "2026/10/01,合成店,本人,PayPayクレジット,1回,1000,0,1000,1000,0,0,2026/11/27\n").utf8)

        let mappedRepo = try KMFixtureLoader.load(named: "empty")
        let mappedCard = KMAccount(id: "mapped-card", name: "別名カード", accountType: .creditCard, statementProvider: .paypayCard)
        try await mappedRepo.accounts.createAccount(mappedCard, startingBalanceYen: 0, startingDate: KMDate(instant: mappedRepo.referenceDate))
        let mappedModel = KMReconciliationModel(); await mappedModel.load(mappedRepo)
        await mappedModel.importCSV(csv, provider: .paypayCard, repositories: mappedRepo)
        #expect(mappedModel.errorMessage == nil)
        #expect(mappedModel.accountLinkPrompt == nil)

        let standardRepo = try KMFixtureLoader.load(named: "empty")
        let standardCard = KMAccount(id: "standard-card", name: "PayPayカード", accountType: .creditCard, statementProvider: nil)
        try await standardRepo.accounts.createAccount(standardCard, startingBalanceYen: 0, startingDate: KMDate(instant: standardRepo.referenceDate))
        let standardModel = KMReconciliationModel(); await standardModel.load(standardRepo)
        await standardModel.importCSV(csv, provider: .paypayCard, repositories: standardRepo)
        #expect(standardModel.errorMessage == nil)
        #expect(standardModel.accountLinkPrompt == nil)
    }
    @Test func accountLinkPromptDoesNotAppearWithoutLinkableAccounts() async throws {
        let csv = Data(("利用日/キャンセル日,利用店名・商品名,利用者,決済方法,支払区分,利用金額,手数料,支払総額,当月支払金額,翌月以降繰越金額,調整額,当月お支払日\n"
            + "2026/10/01,合成店,本人,PayPayクレジット,1回,1000,0,1000,1000,0,0,2026/11/27\n").utf8)

        let emptyRepo = try KMFixtureLoader.load(named: "empty")
        let emptyModel = KMReconciliationModel(); await emptyModel.load(emptyRepo)
        await emptyModel.importCSV(csv, provider: .paypayCard, repositories: emptyRepo)
        #expect(emptyModel.errorMessage == nil)
        #expect(emptyModel.accountLinkPrompt == nil)

        let cashOnlyRepo = try KMFixtureLoader.load(named: "empty")
        let cash = KMAccount(id: "cash-only", name: "財布", accountType: .cash, statementProvider: nil)
        try await cashOnlyRepo.accounts.createAccount(cash, startingBalanceYen: 0, startingDate: KMDate(instant: cashOnlyRepo.referenceDate))
        let cashOnlyModel = KMReconciliationModel(); await cashOnlyModel.load(cashOnlyRepo)
        await cashOnlyModel.importCSV(csv, provider: .paypayCard, repositories: cashOnlyRepo)
        #expect(cashOnlyModel.errorMessage == nil)
        #expect(cashOnlyModel.accountLinkPrompt == nil)
    }
    @Test func accountLinkPromptCanBeDismissedWithoutReappearingForSameImport() async throws {
        let repositories = try KMFixtureLoader.load(named: "empty")
        let other = KMAccount(id: "other-card", name: "メインカード", accountType: .creditCard, statementProvider: nil)
        try await repositories.accounts.createAccount(other, startingBalanceYen: 0, startingDate: KMDate(instant: repositories.referenceDate))
        let model = KMReconciliationModel(); await model.load(repositories)
        let csv = Data(("利用日/キャンセル日,利用店名・商品名,利用者,決済方法,支払区分,利用金額,手数料,支払総額,当月支払金額,翌月以降繰越金額,調整額,当月お支払日\n"
            + "2026/10/01,合成店,本人,PayPayクレジット,1回,1000,0,1000,1000,0,0,2026/11/27\n").utf8)
        await model.importCSV(csv, provider: .paypayCard, repositories: repositories)
        #expect(model.accountLinkPrompt?.provider == .paypayCard)

        model.dismissAccountLinkPrompt()
        #expect(model.accountLinkPrompt == nil)

        await model.rerun(repositories)
        #expect(model.errorMessage == nil)
        #expect(model.accountLinkPrompt == nil)

        await model.importCSV(csv, provider: .paypayCard, repositories: repositories)
        #expect(model.errorMessage == nil)
        #expect(model.accountLinkPrompt == nil)

        let savedAccounts = try await repositories.accounts.accounts(includeClosed: true)
        #expect(savedAccounts.first { $0.id == other.id }?.statementProvider == nil)
    }

    @Test func unmatchedEntryInitialValuesShowErrorWhenProviderLinkSaveFails() async throws {
        let repositories = try KMFixtureLoader.load(named: "empty")
        let card = KMAccount(id: "paypay-card-standard", name: "PayPayカード", accountType: .creditCard, statementProvider: nil)
        try await repositories.accounts.createAccount(card, startingBalanceYen: 0, startingDate: KMDate(instant: repositories.referenceDate))
        let model = KMReconciliationModel(); await model.load(repositories)
        let csv = Data(("利用日/キャンセル日,利用店名・商品名,利用者,決済方法,支払区分,利用金額,手数料,支払総額,当月支払金額,翌月以降繰越金額,調整額,当月お支払日\n"
            + "2026/10/01,合成店,本人,PayPayクレジット,1回,1000,0,1000,1000,0,0,2026/11/27\n").utf8)
        await model.importCSV(csv, provider: .paypayCard, repositories: repositories)
        #expect(model.errorMessage == nil)
        let row = try #require(model.presentation.pending.first { $0.status == .unmatchedStatement })

        let failing = KMRepositories(transactions: repositories.transactions, accounts: SaveFailingAccounts(base: repositories.accounts),
            categories: repositories.categories, payees: repositories.payees, receipts: repositories.receipts,
            statements: repositories.statements, reconciliation: repositories.reconciliation, budgets: repositories.budgets,
            recurring: repositories.recurring, payroll: repositories.payroll, categoryLearning: repositories.categoryLearning,
            settings: repositories.settings, referenceDate: repositories.referenceDate)
        let initial = await model.entryInitialValues(for: row.statement, repositories: failing)
        #expect(initial.accountId == card.id)
        #expect(model.errorMessage?.hasPrefix("支払元の紐付けを保存できませんでした。") == true)
        let saved = try await repositories.accounts.accounts(includeClosed: true)
        #expect(saved.first { $0.id == card.id }?.statementProvider == nil)
    }
}

/// Reads pass through; saving an account always fails, to exercise the provider-link failure path.
@MainActor private struct SaveFailingAccounts: AccountRepository {
    struct SaveError: LocalizedError { var errorDescription: String? { "保存に失敗しました" } }
    let base: any AccountRepository
    func accounts(includeClosed: Bool) async throws -> [KMAccount] { try await base.accounts(includeClosed: includeClosed) }
    func accounts(asOf date: KMDate, includeClosed: Bool) async throws -> [KMAccount] {
        try await base.accounts(asOf: date, includeClosed: includeClosed)
    }
    func createAccount(_ account: KMAccount, startingBalanceYen: Int, startingDate: KMDate) async throws {
        try await base.createAccount(account, startingBalanceYen: startingBalanceYen, startingDate: startingDate)
    }
    func saveAccount(_ account: KMAccount) async throws { throw SaveError() }
    func deleteAccount(id: String) async throws { try await base.deleteAccount(id: id) }
}
