import Foundation
import Testing
@testable import KakeiMatch

/// P0-3: 「別の支出」「登録しない」は押した直後に確認なしで確定する。取り消す手段が無いと誤タップが戻せないため、
/// 状態の層（KMLocalReconciliation）と画面モデルの層の両方で、取り消すと元の確認状態へ戻ることを固定する。
@MainActor struct ReconciliationUndoDecisionTests {
    private let now = Date(timeIntervalSince1970: 1_792_000_000)

    private func statement(_ id: String = "s") -> KMStatementTransaction {
        .init(id: id, importId: "import", provider: .paypayCard, kind: .purchase, usedDate: KMDate(rawValue: "2026-10-01"), merchant: "人工ストア",
            amountYen: 1000, sourceFingerprint: "fingerprint", duplicateOrdinal: 1)
    }
    /// 明細は¥1000、記録は¥980。金額違いなので、自動一致せず「要確認」になる。
    private func service() -> KMLocalReconciliation {
        KMLocalReconciliation(statements: [statement()], imports: [],
            transactions: [.init(id: "t", date: KMDate(rawValue: "2026-10-01"), amountYen: -980, kind: .expense,
                payeeName: "人工ストア", accountId: "card")],
            accounts: [.init(id: "card", name: "PayPayカード", accountType: .creditCard, statementProvider: .paypayCard),
                .init(id: "cash", name: "現金", accountType: .cash)], categories: [.init(id: "food", name: "食費")])
    }

    // MARK: 状態の層

    @Test func undoingARejectedPairBringsTheCandidateBack() throws {
        var state = service()
        #expect(try state.run(id: "one", at: now).statementResults.first?.status == .needsReview)
        try state.rejectPair(runId: "one", statementId: "s", receiptId: "actual:t")
        #expect(try state.run(id: "two", at: now).statementResults.first?.status != .needsReview)

        try state.unrejectPair(statementId: "s", receiptId: "actual:t")
        #expect(state.rejections.isEmpty)
        #expect(try state.run(id: "three", at: now).statementResults.first?.status == .needsReview)
        // 台帳には、却下の前後を通して何も書いていない。
        #expect(state.transactions[0].amountYen == -980 && !state.transactions[0].cleared)
    }

    @Test func undoingARejectionThatWasNeverMadeIsRefused() throws {
        var state = service()
        _ = try state.run(id: "one", at: now)
        #expect(throws: KMReconciliationError("undo_unavailable")) {
            try state.unrejectPair(statementId: "s", receiptId: "actual:t")
        }
    }

    @Test func rejectionIsKeptOnceAnotherDecisionIsMadeOnTheStatement() throws {
        var state = service()
        _ = try state.run(id: "one", at: now)
        try state.rejectPair(runId: "one", statementId: "s", receiptId: "actual:t")
        _ = try state.run(id: "two", at: now)
        _ = try state.ignore(runId: "two", statementId: "s", at: now)
        // 判断が付いた明細の却下だけを外すと、判断と却下が食い違うので外さない。
        #expect(throws: KMReconciliationError("decision_conflict")) {
            try state.unrejectPair(statementId: "s", receiptId: "actual:t")
        }
        #expect(state.rejections.count == 1)
    }

    @Test func undoingIgnoreReturnsTheStatementToReviewWithoutAutoRegistering() throws {
        var state = service()
        _ = try state.run(id: "one", at: now)
        let decision = try state.ignore(runId: "one", statementId: "s", at: now)
        #expect(state.resolutions.map(\.id) == [decision.id])

        try state.undoIgnore(decision.id, at: now)
        #expect(state.resolutions.isEmpty)
        #expect(state.undoHistory.count == 1)
        #expect(state.manualStatementIds.contains("s"))
        // 「登録しない」は家計簿を書かない判断なので、戻しても台帳は元のまま。
        #expect(state.transactions[0].amountYen == -980 && !state.transactions[0].cleared)
        // 戻した明細は、自動では確定せず人の確認に出る。
        #expect(try state.run(id: "two", at: now).statementResults.first?.status == .needsReview)
        #expect(state.resolutions.isEmpty)
        // 取り消した後は、もう一度判断できる。
        _ = try state.ignore(runId: "two", statementId: "s", at: now)
        #expect(state.resolutions.count == 1)
    }

    @Test func undoIgnoreRefusesUnknownIdsAndOtherKindsOfDecision() throws {
        var state = service()
        _ = try state.run(id: "one", at: now)
        #expect(throws: KMReconciliationError("undo_unavailable")) { try state.undoIgnore("missing", at: now) }
        let same = try state.sameExpense(runId: "one", statementId: "s", receiptId: "actual:t", at: now)
        // 「同じ支出」は台帳を書き換える別の判断。ここから取り消すと台帳を戻さず判断だけ消えてしまう。
        #expect(throws: KMReconciliationError("undo_unavailable")) { try state.undoIgnore(same.id, at: now) }
        #expect(state.resolutions.map(\.id) == [same.id])
        #expect(state.transactions[0].amountYen == -1000 && state.transactions[0].cleared)
    }

    // MARK: 画面モデルの層

    @Test func rejectOffersUndoAndUndoRestoresTheCandidate() async throws {
        let repositories = try KMFixtureLoader.load(named: "reconciliation")
        let model = KMReconciliationModel(); await model.load(repositories)
        #expect(model.undoNotice == nil)
        let row = try #require(model.presentation.pending.first), candidate = try #require(row.candidates.first)

        await model.perform(.reject(statement: row.id, receipt: candidate.receiptId), repositories: repositories)
        #expect(model.errorMessage == nil)
        #expect(model.presentation.pending.first { $0.id == row.id }?.hasCandidates == false)
        let notice = try #require(model.undoNotice)
        guard case let .undoReject(statement, receipt)? = notice.action else { Issue.record("取り消しの操作が付いていない"); return }
        #expect(statement == row.id && receipt == candidate.receiptId)

        await model.perform(.undoReject(statement: statement, receipt: receipt), repositories: repositories)
        #expect(model.errorMessage == nil)
        #expect(model.presentation.pending.first { $0.id == row.id }?.hasCandidates == true)
        #expect(model.undoNotice?.action == nil, "取り消しが終わった知らせにはボタンを出さない")
        #expect(try await repositories.transactions.transaction(id: candidate.transaction.id)?.amountYen == -860)
    }

    @Test func ignoreOffersUndoAndUndoReturnsTheStatementToReview() async throws {
        let repositories = try KMFixtureLoader.load(named: "reconciliation")
        let model = KMReconciliationModel(); await model.load(repositories)
        let row = try #require(model.presentation.pending.first)
        let resolutionsBefore = try await repositories.reconciliation.resolutions()

        await model.perform(.ignore(row.id), repositories: repositories)
        #expect(model.errorMessage == nil && model.presentation.ignored.count == 1)
        #expect(!model.presentation.pending.contains { $0.id == row.id })
        let notice = try #require(model.undoNotice)
        guard case let .undoIgnore(decisionId)? = notice.action else { Issue.record("取り消しの操作が付いていない"); return }

        // 履歴の行からの取り消しと同じ操作。トーストを見逃しても、この操作で戻せる。
        await model.perform(.undoIgnore(decisionId), repositories: repositories)
        #expect(model.errorMessage == nil)
        #expect(model.presentation.ignored.isEmpty)
        #expect(model.presentation.pending.contains { $0.id == row.id })
        #expect(try await repositories.reconciliation.resolutions() == resolutionsBefore)
        #expect(model.undoNotice?.action == nil)
    }

    @Test func failedUndoKeepsTheNoticeSoItCanBeRetried() async throws {
        let repositories = try KMFixtureLoader.load(named: "reconciliation")
        let model = KMReconciliationModel(); await model.load(repositories)
        let row = try #require(model.presentation.pending.first)
        await model.perform(.ignore(row.id), repositories: repositories)
        let notice = try #require(model.undoNotice)
        guard case let .undoIgnore(decisionId)? = notice.action else { Issue.record("取り消しの操作が付いていない"); return }

        // 別経路で先に取り消されていて、モデルからの取り消しが失敗する状況。
        try await repositories.reconciliation.undoIgnoreStatement(id: decisionId, at: now)
        await model.perform(.undoIgnore(decisionId), repositories: repositories)

        #expect(model.errorMessage != nil)
        #expect(model.undoNotice?.id == notice.id, "失敗した取り消しの案内は消さない")
    }
}
