import Foundation
import Testing
@testable import KakeiMatchCore

struct ReconciliationPresentationTests {
    private let day = KMDate(rawValue: "2026-10-01")
    private func statement(_ id: String = "s", kind: KMStatementTransaction.Kind = .purchase,
                           importId: String = "import", provider: KMStatementProvider = .paypayCard) -> KMStatementTransaction {
        .init(id: id, importId: importId, provider: provider, kind: kind, usedDate: day,
              merchant: "合成食堂", amountYen: 880, sourceFingerprint: id, duplicateOrdinal: 1)
    }
    private func run(_ ids: [(String, KMReconciliationStatementResult.Status)]) -> KMReconciliationRun {
        .init(runId: "run", createdAt: .distantPast, completedAt: .distantPast, ruleVersion: "test",
              candidates: [], statementResults: ids.map { .init(statementTransactionId: $0.0, status: $0.1, reasonCodes: []) }, receiptResults: [])
    }
    private func decision(_ id: String, kind: KMReconciliationResolution.Resolution = .sameExpense,
                          status: KMReconciliationResolution.Status = .applied,
                          undoRequestedAt: Date? = nil) -> KMReconciliationResolution {
        .init(id: "decision-" + id, runId: "run", statementId: id, resolution: kind, source: .user,
              statementAmountYen: 880, status: status, undoRequestedAt: undoRequestedAt,
              createdAt: .distantPast, updatedAt: .distantPast)
    }
    @Test func emptyHasNoInventedResults() {
        let value = KMReconciliationPresentation.make(run: nil, resolutions: [], suspected: [], statements: [], receipts: [], transactions: [:])
        #expect(value.pending.isEmpty && value.matched.isEmpty && value.waiting == 0)
    }
    @Test func priorityAndIDOrderingMirrorPWALocalUI() {
        let statements = [statement("z"), statement("b"), statement("a"), statement("y")]
        let value = KMReconciliationPresentation.make(run: run([("z", .unmatchedStatement), ("b", .needsReview), ("a", .needsReview), ("y", .unmatchedStatement)]),
            resolutions: [], suspected: [], statements: statements, receipts: [], transactions: [:])
        #expect(value.pending.map(\.id) == ["a", "b", "y", "z"])
        #expect(value.needsReview == 2 && value.unmatched == 2)
    }
    @Test func decisionsAndFlagsAreExcludedRegardlessOfApplyStatus() {
        let rows = [statement("failed"), statement("ignored"), statement("suspected"), statement("new"), statement("registered")]
        let decisions = [decision("failed", status: .processing), decision("ignored", kind: .ignored), decision("registered", kind: .noReceipt)]
        let value = KMReconciliationPresentation.make(run: run(rows.map { ($0.id, .unmatchedStatement) }), resolutions: decisions,
            suspected: [.init(statementId: "suspected", markedAt: .distantPast)], statements: rows, receipts: [], transactions: [:])
        #expect(value.pending.map(\.id) == ["new"])
        #expect(value.failures.count == 1 && value.ignored.count == 1 && value.suspected.count == 1)
        // Unlike Data summary(), PWA counts only same_expense as matched, not newly registered expenses/transfers.
        #expect(value.matched.isEmpty)
        #expect(!value.isClear)
    }
    @Test func comparisonUsesCurrentActualValuesAndIntegerYen() {
        let s = statement()
        var t = KMTransaction(id: "t", date: KMDate(rawValue: "2026-09-29"), amountYen: -860, kind: .expense, accountId: "card")
        #expect(KMReconciliationPresentation.candidateReason(statement: s, transaction: t) == "金額が¥20違います")
        t.amountYen = -880
        #expect(KMReconciliationPresentation.candidateReason(statement: s, transaction: t) == "日付が2日ずれています")
        t.date = day
        #expect(KMReconciliationPresentation.candidateReason(statement: s, transaction: t) == "内容を確認してください")
    }
    @Test func refundOverridesCandidateReasonAndSplitCannotChangeAmount() {
        let t = KMTransaction(id: "t", date: day, amountYen: -860, kind: .expense, accountId: "card", isSplit: true)
        var r = run([("s", .needsReview)])
        r.candidates = [.init(statementTransactionId: "s", receiptId: "actual:t", rank: 1, score: 90,
                              amountDeltaYen: 20, dateDistanceDays: 0, merchantSimilarity: 1, reasons: [])]
        let split = KMReconciliationPresentation.make(run: r, resolutions: [], suspected: [], statements: [statement()], receipts: [], transactions: ["t": t])
        #expect(split.pending[0].reason == "金額が¥20違います")
        #expect(!split.pending[0].candidates[0].canConfirm)
        let refund = KMReconciliationPresentation.make(run: r, resolutions: [], suspected: [], statements: [statement(kind: .refund)], receipts: [], transactions: ["t": t])
        #expect(refund.pending[0].reason == "返金のため自動で処理できません")
    }
    @Test func registrationCandidatesAreTheOpenNonCashAccountsOfTheProvider() {
        let accounts = [
            KMAccount(id: "main", name: "PayPayカード", accountType: .creditCard, statementProvider: .paypayCard),
            KMAccount(id: "sub", name: "別のPayPayカード", accountType: .creditCard, statementProvider: .paypayCard),
            KMAccount(id: "old", name: "旧PayPayカード", closed: true, accountType: .creditCard, statementProvider: .paypayCard),
            KMAccount(id: "cash", name: "財布", accountType: .cash, statementProvider: .paypayCard),
            KMAccount(id: "rakuten", name: "楽天カード", accountType: .creditCard, statementProvider: .rakutenCard),
            KMAccount(id: "unset", name: "メインカード", accountType: .creditCard),
        ]
        // Several candidates: the screen asks which one to use.
        #expect(KMReconciliationPresentation.registrationCandidates(provider: .paypayCard, accounts: accounts).map(\.id) == ["main", "sub"])
        // One candidate: used as is, nothing to ask. None: the existing resolution (name match or new account) applies.
        #expect(KMReconciliationPresentation.registrationCandidates(provider: .rakutenCard, accounts: accounts).map(\.id) == ["rakuten"])
        #expect(KMReconciliationPresentation.registrationCandidates(provider: .aeonCard, accounts: accounts).isEmpty)
    }
    @Test func historyOnlyOffersUndoWithSavedClearedState() {
        var d = decision("s")
        #expect(!KMReconciliationPresentation.canUndo(d))
        d.actualSnapshot = .init(date: day, amountYen: -860, accountId: "card", cleared: false)
        #expect(KMReconciliationPresentation.canUndo(d))
        #expect(KMReconciliationPresentation.method(d, receipt: nil) == "判定：手動で一致。記録の金額を¥880に合わせました")
        d.source = .automatic
        #expect(!KMReconciliationPresentation.canUndo(d))
        #expect(KMReconciliationPresentation.method(d, receipt: nil) == "判定：自動で一致")
    }
    @Test func clockAndFeedbackMatchPWAWithExplicitTokyoTime() {
        let instant = Date(timeIntervalSince1970: 1_792_121_400) // 2026-10-16 04:50 UTC
        let formatter = ISO8601DateFormatter()
        let tokyoMidnight = formatter.date(from: "2026-10-13T15:30:00Z")!
        #expect(KMReconciliationPresentation.timestamp(tokyoMidnight) == "10/14 00:30")
        #expect(!KMReconciliationPresentation.timestamp(instant).isEmpty)
        #expect(KMReconciliationPresentation.shortDay(day) == "10/1")
        #expect(KMReconciliationPresentation.runFeedback(before: 4, after: 6) == "照合しました。新しく2件が一致しました。")
        #expect(KMReconciliationPresentation.runFeedback(before: 4, after: 4) == "照合しました。新しく一致したものはありません。")
        #expect(KMReconciliationPresentation.importFeedback(.init(id: "i", added: 7, duplicates: 1, excluded: 2, duplicateRowsInFile: 0,
            needsReviewRows: [.init(rowNumber: 3, reason: "支払方法を確認してください")])) == "7件を取り込み、照合しました。重複 1件。")
    }
    @Test func latestNewImportDayRequiresAStoredImportAndUsesTokyoDay() throws {
        let formatter = ISO8601DateFormatter()
        let times = try ["2026-10-13T15:30:00Z", "2026-09-02T07:00:00Z"].map {
            try #require(formatter.date(from: $0))
        }
        let imports = times.map {
            KMStatementImport(provider: .paypayCard, fileHash: "synthetic", encoding: "utf-8",
                headerSignature: "fixture", totalRows: 1, excludedRows: 0, duplicateRowsInFile: 0, createdAt: $0)
        }
        #expect(KMReconciliationPresentation.lastNewStatementImportDay([]) == nil)
        #expect(KMReconciliationPresentation.lastNewStatementImportDay(imports) == "2026-10-14")
    }

    @Test func categoryFrequencyStableRankAndHiddenGroups() {
        let rows = [KMCategory(id: "custom", name: "合成", usageCount: 3), .init(id: "fun", name: "趣味・娯楽"),
                    .init(id: "food", name: "食費"), .init(id: "hidden", name: "非表示", groupId: "hidden")]
        #expect(KMReconciliationPresentation.categoryChoices(rows, groups: [.init(id: "hidden", name: "非表示", hidden: true)]).map(\.id) == ["custom", "food", "fun"])
    }

    @Test func makePreservesCandidateOrderDuplicateReceiptPrecedenceAndDeletedTargets() {
        let firstTx = KMTransaction(id: "tx-1", date: day, amountYen: -880, kind: .expense, accountId: "card")
        let secondTx = KMTransaction(id: "tx-2", date: KMDate(rawValue: "2026-10-02"), amountYen: -880, kind: .expense, accountId: "card")
        let receiptFirst = KMReceipt(id: "r-dup", createdAt: .distantPast, updatedAt: .distantPast,
                                     aiSuggestion: .init(source: .unclassified),
                                     registration: .init(status: .applied, actualTransactionId: "tx-1"))
        let receiptSecond = KMReceipt(id: "r-dup", createdAt: .distantPast, updatedAt: .distantPast,
                                      aiSuggestion: .init(source: .unclassified),
                                      registration: .init(status: .applied, actualTransactionId: "tx-2"))
        var r = run([("s1", .needsReview), ("s2", .needsReview)])
        r.candidates = [
            .init(statementTransactionId: "s1", receiptId: "r-dup", rank: 1, score: 95,
                  amountDeltaYen: 0, dateDistanceDays: 0, merchantSimilarity: 1, reasons: []),
            .init(statementTransactionId: "s1", receiptId: "actual:tx-2", rank: 2, score: 85,
                  amountDeltaYen: 0, dateDistanceDays: 1, merchantSimilarity: 1, reasons: []),
            .init(statementTransactionId: "s2", receiptId: "actual:deleted-tx", rank: 1, score: 90,
                  amountDeltaYen: 0, dateDistanceDays: 0, merchantSimilarity: 1, reasons: []),
        ]
        let value = KMReconciliationPresentation.make(run: r, resolutions: [], suspected: [],
            statements: [statement("s1"), statement("s2")],
            receipts: [receiptFirst, receiptSecond],
            transactions: ["tx-1": firstTx, "tx-2": secondTx])
        #expect(value.pending.map(\.id) == ["s1", "s2"])
        #expect(value.pending[0].candidates.map(\.transaction.id) == ["tx-1", "tx-2"])
        #expect(value.pending[0].hasCandidates)
        #expect(value.pending[1].candidates.isEmpty)
        #expect(value.pending[1].hasCandidates)
    }

    @Test func unreconciledStatementsAreReconstructedWithoutRunOrWhenMissingFromRun() {
        let s1 = statement("s1")
        let s2 = statement("s2")
        #expect(KMReconciliationPresentation.unreconciledStatementIds(statements: [], run: nil, resolutions: [], suspected: []).isEmpty)
        #expect(KMReconciliationPresentation.unreconciledStatementIds(statements: [s1, s2], run: nil, resolutions: [], suspected: []) == ["s1", "s2"])
        let partialRun = run([("s1", .unmatchedStatement)])
        #expect(KMReconciliationPresentation.unreconciledStatementIds(statements: [s1, s2], run: partialRun, resolutions: [], suspected: []) == ["s2"])
        #expect(KMReconciliationPresentation.unreconciledStatementIds(
            statements: [s1, s2], run: partialRun, resolutions: [decision("s2", kind: .ignored)], suspected: []
        ).isEmpty)
        let fullRun = run([("s1", .matched), ("s2", .needsReview)])
        #expect(KMReconciliationPresentation.unreconciledStatementIds(statements: [s1, s2], run: fullRun, resolutions: [], suspected: []).isEmpty)
    }
}
