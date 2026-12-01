import Foundation

/// Default `statementProvider` for well-known credit card products, resolved from the account name.
/// The result is only ever stored as an ordinary setting (form pre-selection or the one-time bulk
/// application); reconciliation and card counts never infer a provider from a name at run time.
enum KMStatementProviderDefaults {
    /// Single definition of the name → provider table. Names are compared after `normalizedName`.
    /// The Amazon cards are issued by 三井住友カード, so they map to `smbc_card`.
    static let table: [(name: String, provider: KMStatementProvider)] = [
        ("楽天カード", .rakutenCard),
        ("三井住友カード", .smbcCard),
        ("イオンカード", .aeonCard),
        ("PayPayカード", .paypayCard),
        ("Amazonマスターカード", .smbcCard),
        ("Amazonカード", .smbcCard),
        ("アマゾンマスターカード", .smbcCard),
        ("アマゾンカード", .smbcCard),
    ]

    private static let providerByNormalizedName: [String: KMStatementProvider] =
        Dictionary(uniqueKeysWithValues: table.map { (normalizedName($0.name), $0.provider) })

    /// NFKC, whitespace removed, lowercased. No partial or fuzzy matching.
    static func normalizedName(_ name: String) -> String {
        let folded = name.precomposedStringWithCompatibilityMapping
        return String(String.UnicodeScalarView(folded.unicodeScalars.filter { !CharacterSet.whitespacesAndNewlines.contains($0) })).lowercased()
    }

    /// Provider whose normalized name equals the normalized account name, if any.
    static func provider(forAccountName name: String) -> KMStatementProvider? {
        providerByNormalizedName[normalizedName(name)]
    }

    /// Initial value for the account form. Only a credit card account whose provider is still unset gets one.
    static func initialProvider(accountName: String, accountType: KMAccountType, current: KMStatementProvider?) -> KMStatementProvider? {
        guard accountType == .creditCard, current == nil else { return nil }
        return provider(forAccountName: accountName)
    }

    /// One-time bulk application over existing accounts. Never overwrites a provider and only touches
    /// credit card accounts. Several open accounts may end up on the same provider; registering a statement
    /// then asks which of them to use.
    static func applyingBulkDefaults(to accounts: [KMAccount]) -> (accounts: [KMAccount], changedIds: [String]) {
        var result = accounts
        for index in accounts.indices {
            let account = accounts[index]
            if let provider = initialProvider(accountName: account.name, accountType: account.accountType, current: account.statementProvider) {
                result[index].statementProvider = provider
            }
        }
        return (result, accounts.indices.filter { result[$0] != accounts[$0] }.map { accounts[$0].id })
    }
}
