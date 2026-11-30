import Foundation
import Testing
@testable import KakeiMatchCore

#if KM_PERSONAL
struct CardCountTests {
    private let day = KMDate(rawValue: "2026-10-01")
    private func statement(_ id: String, _ provider: KMStatementProvider) -> KMStatementTransaction {
        .init(id: id, importId: "import-\(provider.rawValue)", provider: provider, kind: .purchase, usedDate: day,
              merchant: "合成食堂", amountYen: 880, sourceFingerprint: id, duplicateOrdinal: 0)
    }
    private func account(_ id: String, _ provider: KMStatementProvider?, closed: Bool = false, type: KMAccountType = .creditCard) -> KMAccount {
        KMAccount(id: id, name: "口座-\(id)", closed: closed, accountType: type, statementProvider: provider)
    }
    private func record(_ id: String, account: String, kind: KMTransactionKind = .expense) -> KMTransaction {
        KMTransaction(id: id, date: day, amountYen: kind == .income ? 880 : -880, kind: kind, accountId: account)
    }

    @Test func countsStatementsAndLedgerExpenseRecordsPerProviderIndependently() {
        let statements = [statement("p1", .paypayCard), statement("p2", .paypayCard), statement("p3", .paypayCard),
                          statement("r1", .rakutenCard), statement("r2", .rakutenCard)]
        let accounts = [account("acc-paypay", .paypayCard), account("acc-rakuten", .rakutenCard), account("acc-bank", nil, type: .bank)]
        // Ledger side has no relation to which statements exist or were reconciled: 2 on PayPay, 4 on Rakuten, 1 on an unlinked bank account.
        let transactions = [record("t1", account: "acc-paypay"), record("t2", account: "acc-paypay"),
                            record("t3", account: "acc-rakuten"), record("t4", account: "acc-rakuten"),
                            record("t5", account: "acc-rakuten"), record("t6", account: "acc-rakuten"),
                            record("t7", account: "acc-bank")]
        let counts = KMReconciliationAnalytics.cardCounts(statements: statements, accounts: accounts, transactions: transactions)
        #expect(counts == [.init(provider: .rakutenCard, statements: 2, ledgerRecords: 4),
                           .init(provider: .paypayCard, statements: 3, ledgerRecords: 2)])
    }

    @Test func onlyExpenseRecordsAreCountedAndClosedAccountsAreIncluded() {
        let accounts = [account("open", .smbcCard), account("closed", .smbcCard, closed: true)]
        let transactions = [record("e1", account: "open"), record("e2", account: "closed"),
                            record("income", account: "open", kind: .income), record("move", account: "open", kind: .transfer)]
        let counts = KMReconciliationAnalytics.cardCounts(statements: [statement("s", .smbcCard)], accounts: accounts, transactions: transactions)
        #expect(counts == [.init(provider: .smbcCard, statements: 1, ledgerRecords: 2)])
    }

    @Test func recordsOnSeveralAccountsOfOneProviderAreSummed() {
        let accounts = [account("a", .aeonCard), account("b", .aeonCard)]
        let counts = KMReconciliationAnalytics.cardCounts(statements: [], accounts: accounts,
                                                          transactions: [record("1", account: "a"), record("2", account: "b"), record("3", account: "b")])
        #expect(counts == [.init(provider: .aeonCard, statements: 0, ledgerRecords: 3)])
    }

    @Test func providerWithStatementsButNoLinkedAccountShowsNotSetUpInsteadOfZero() {
        let counts = KMReconciliationAnalytics.cardCounts(statements: [statement("s", .rakutenCard)], accounts: [account("x", nil)],
                                                          transactions: [record("1", account: "x")])
        #expect(counts == [.init(provider: .rakutenCard, statements: 1, ledgerRecords: nil)])
        #expect(counts.first?.line == "楽天カード：明細 1件 ／ 家計簿の記録 支払い元の口座が未設定")
    }

    @Test func linkedAccountWithoutRecordsIsZeroAndNothingIsInventedForUnknownProviders() {
        let counts = KMReconciliationAnalytics.cardCounts(statements: [], accounts: [account("a", .paypayCard)], transactions: [])
        #expect(counts == [.init(provider: .paypayCard, statements: 0, ledgerRecords: 0)])
        #expect(KMReconciliationAnalytics.cardCounts(statements: [], accounts: [], transactions: []).isEmpty)
    }

    @Test func legacyPaypayAndPaypayCardAreCountedSeparately() {
        let counts = KMReconciliationAnalytics.cardCounts(statements: [statement("a", .paypay), statement("b", .paypayCard)],
            accounts: [account("old", .paypay), account("new", .paypayCard)], transactions: [record("1", account: "old"), record("2", account: "new"), record("3", account: "new")])
        #expect(counts == [.init(provider: .paypay, statements: 1, ledgerRecords: 1), .init(provider: .paypayCard, statements: 1, ledgerRecords: 2)])
    }

    @Test func lineShowsBothCountsWithLabelsThatAreNotAReconciliationResult() {
        let line = KMStatementCardCount(provider: .rakutenCard, statements: 12, ledgerRecords: 9).line
        #expect(line == "楽天カード：明細 12件 ／ 家計簿の記録 9件")
        #expect(!line.contains("一致"))
    }
}
#endif
