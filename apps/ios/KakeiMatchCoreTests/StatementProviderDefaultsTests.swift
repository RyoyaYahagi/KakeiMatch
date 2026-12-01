import Foundation
import Testing
@testable import KakeiMatchCore

struct StatementProviderDefaultsTests {
    @Test(arguments: [
        ("楽天カード", KMStatementProvider.rakutenCard),
        ("三井住友カード", .smbcCard),
        ("イオンカード", .aeonCard),
        ("PayPayカード", .paypayCard),
        ("Amazonマスターカード", .smbcCard),
        ("Amazonカード", .smbcCard),
        ("アマゾンマスターカード", .smbcCard),
        ("アマゾンカード", .smbcCard),
    ])
    func everyTableNameResolves(name: String, provider: KMStatementProvider) {
        #expect(KMStatementProviderDefaults.provider(forAccountName: name) == provider)
    }

    @Test(arguments: [
        ("  楽天カード  ", KMStatementProvider.rakutenCard),
        ("楽天 カード", .rakutenCard),
        ("楽天\u{3000}カード", .rakutenCard),
        ("paypayカード", .paypayCard),
        ("PAYPAYカード", .paypayCard),
        ("ＰａｙＰａｙカード", .paypayCard),
        ("ＡＭＡＺＯＮカード", .smbcCard),
        ("amazon マスターカード", .smbcCard),
        ("三井住友ｶｰﾄﾞ", .smbcCard),
    ])
    func notationVariantsNormalizeToTheSameName(name: String, provider: KMStatementProvider) {
        #expect(KMStatementProviderDefaults.provider(forAccountName: name) == provider)
    }

    @Test(arguments: ["", "楽天", "楽天カード（サブ）", "楽天カードプレミアム", "メイン楽天カード", "三井住友銀行", "Amazon", "PayPay", "ゴールドカード", "楽天銀行"])
    func partialAndUnrelatedNamesDoNotResolve(name: String) {
        #expect(KMStatementProviderDefaults.provider(forAccountName: name) == nil)
    }

    @Test func initialValueOnlyAppliesToUnsetCreditCards() {
        #expect(KMStatementProviderDefaults.initialProvider(accountName: "楽天カード", accountType: .creditCard, current: nil) == .rakutenCard)
        #expect(KMStatementProviderDefaults.initialProvider(accountName: "楽天カード", accountType: .creditCard, current: .smbcCard) == nil)
        for type in [KMAccountType.bank, .cash, .other] {
            #expect(KMStatementProviderDefaults.initialProvider(accountName: "楽天カード", accountType: type, current: nil) == nil)
        }
        #expect(KMStatementProviderDefaults.initialProvider(accountName: "楽天", accountType: .creditCard, current: nil) == nil)
    }

    @Test func bulkApplicationFillsOnlyUnsetCreditCardsWithMatchingNames() {
        let accounts = [
            KMAccount(id: "rakuten", name: "楽天カード", accountType: .creditCard),
            KMAccount(id: "amazon", name: "Amazonカード", accountType: .creditCard),
            KMAccount(id: "bank", name: "三井住友カード", accountType: .bank),
            KMAccount(id: "cash", name: "イオンカード", accountType: .cash),
            KMAccount(id: "other", name: "PayPayカード", accountType: .other),
            KMAccount(id: "unrelated", name: "メインカード", accountType: .creditCard),
            KMAccount(id: "partial", name: "楽天カード（サブ）", accountType: .creditCard),
        ]
        let result = KMStatementProviderDefaults.applyingBulkDefaults(to: accounts)
        #expect(result.changedIds == ["rakuten", "amazon"])
        #expect(result.accounts.map(\.statementProvider) == [.rakutenCard, .smbcCard, nil, nil, nil, nil, nil])
        #expect(result.accounts.map(\.id) == accounts.map(\.id))
    }

    @Test func bulkApplicationNeverOverwritesAnExistingValue() {
        let accounts = [
            KMAccount(id: "rakuten-as-smbc", name: "楽天カード", accountType: .creditCard, statementProvider: .smbcCard),
            KMAccount(id: "legacy", name: "PayPayカード", accountType: .creditCard, statementProvider: .paypay),
            KMAccount(id: "same", name: "イオンカード", accountType: .creditCard, statementProvider: .aeonCard),
        ]
        let result = KMStatementProviderDefaults.applyingBulkDefaults(to: accounts)
        #expect(result.accounts == accounts)
        #expect(result.changedIds.isEmpty)
    }

    @Test func bulkApplicationAlsoFillsASecondOpenAccountOfTheSameProvider() {
        let accounts = [
            KMAccount(id: "mapped", name: "メインの楽天", accountType: .creditCard, statementProvider: .rakutenCard),
            KMAccount(id: "named", name: "楽天カード", accountType: .creditCard),
            KMAccount(id: "dup-a", name: "三井住友カード", accountType: .creditCard),
            KMAccount(id: "dup-b", name: "Amazonカード", accountType: .creditCard),
            KMAccount(id: "old", name: "三井住友カード", closed: true, accountType: .creditCard),
        ]
        let result = KMStatementProviderDefaults.applyingBulkDefaults(to: accounts)
        // Several open accounts may share a provider: registering a statement asks which one to use.
        #expect(result.accounts.map(\.statementProvider) == [.rakutenCard, .rakutenCard, .smbcCard, .smbcCard, .smbcCard])
        #expect(result.changedIds == ["named", "dup-a", "dup-b", "old"])
    }

    @Test func bulkApplicationIsIdempotent() {
        let accounts = [KMAccount(id: "rakuten", name: "楽天カード", accountType: .creditCard)]
        let once = KMStatementProviderDefaults.applyingBulkDefaults(to: accounts)
        let twice = KMStatementProviderDefaults.applyingBulkDefaults(to: once.accounts)
        #expect(twice.accounts == once.accounts)
        #expect(twice.changedIds.isEmpty)
    }
}
