import CryptoKit
import Foundation

// MARK: - Minimized Snapshot v1 Schema (K9: independent categories[] 7 fields)

struct KMRelaySnapshotRange: Codable, Equatable, Sendable {
    let fromMonth: String
    let toMonth: String
}

struct KMRelaySnapshotSummary: Codable, Equatable, Sendable {
    let months: Int
    let accountsTotal: Int
    let accountsOpen: Int
    let accountsClosed: Int
    let transactionsCount: Int
}

struct KMRelaySnapshotTruncation: Codable, Equatable, Sendable {
    let transactionsTruncated: Bool
    let transactionLimit: Int
    let transactionLookbackMonths: Int
    let monthlyTruncated: Bool
    let monthlyLookbackMonths: Int
    let totalTransactionsInWindow: Int
}

struct KMRelaySnapshotLimits: Equatable, Sendable {
    static let `default` = KMRelaySnapshotLimits()

    let transactionLookbackMonths: Int
    let maxTransactions: Int
    let monthlyLookbackMonths: Int
    let maxPayloadBytes: Int

    init(
        transactionLookbackMonths: Int = 12,
        maxTransactions: Int = 1000,
        monthlyLookbackMonths: Int = 24,
        maxPayloadBytes: Int = 2 * 1024 * 1024
    ) {
        self.transactionLookbackMonths = max(1, transactionLookbackMonths)
        self.maxTransactions = max(1, maxTransactions)
        self.monthlyLookbackMonths = max(1, monthlyLookbackMonths)
        self.maxPayloadBytes = max(1024, maxPayloadBytes)
    }
}

enum KMRelaySnapshotError: Error, LocalizedError, Equatable, Sendable {
    case noAllowedReadCapabilities
    case payloadTooLarge(actualBytes: Int, limitBytes: Int)

    var errorDescription: String? {
        switch self {
        case .noAllowedReadCapabilities:
            return "許可されている読み取り権限がありません。"
        case .payloadTooLarge(let actualBytes, let limitBytes):
            return "スナップショットのサイズ（\(actualBytes) bytes）が上限（\(limitBytes) bytes）を超過しました。"
        }
    }
}

struct KMRelaySnapshotAccount: Codable, Equatable, Sendable {
    let id: String
    let name: String
    let offBudget: Bool
    let closed: Bool
    let balanceYen: Int
}

/// 契約 §3.7 (K9): 独立 categories[] 7項目
struct KMRelaySnapshotCategory: Codable, Equatable, Sendable {
    let id: String
    let name: String
    let isIncome: Bool
    let hidden: Bool
    let groupId: String?
    let groupName: String
    let sortOrder: Int
}

struct KMRelaySnapshotSplit: Codable, Equatable, Sendable {
    let id: String
    let amountYen: Int
    let categoryId: String?
    let categoryName: String?
    let payeeName: String?
    let memo: String?
}

struct KMRelaySnapshotTransaction: Codable, Equatable, Sendable {
    let id: String
    let date: String
    let amountYen: Int
    let accountId: String
    let accountName: String
    let transferAccountId: String?
    let transferAccountName: String?
    let payeeName: String?
    let categoryId: String?
    let categoryName: String?
    let memo: String?
    let excludedFromSpending: Bool
    let updatedAt: String?
    let splits: [KMRelaySnapshotSplit]
}

struct KMRelaySnapshotMonthlyCategory: Codable, Equatable, Sendable {
    let categoryId: String?
    let categoryName: String
    let expenseYen: Int
}

struct KMRelaySnapshotMonthly: Codable, Equatable, Sendable {
    let month: String
    let incomeYen: Int
    let expenseYen: Int
    let balanceYen: Int
    let byCategory: [KMRelaySnapshotMonthlyCategory]
}

/// リレー配信用の最小化スナップショット v1（真実源はアプリ本体、リレーはキャッシュのみ）
struct KMRelaySnapshotDocument: Codable, Equatable, Sendable {
    let schemaVersion: Int
    let source: String
    let generatedAt: String
    let revision: String
    let includedCapabilities: [String]?
    let summary: KMRelaySnapshotSummary?
    let truncation: KMRelaySnapshotTruncation?
    let range: KMRelaySnapshotRange?
    let accounts: [KMRelaySnapshotAccount]
    let categories: [KMRelaySnapshotCategory]
    let transactions: [KMRelaySnapshotTransaction]
    let monthly: [KMRelaySnapshotMonthly]
}

// MARK: - Fail-Closed Push Policy

/// リレーへの最小化スナップショット送信可否を判定するポリシー（fail-closed）
enum KMRelaySnapshotPushPolicy {
    /// 明示的同意オフ・キルスイッチオン・リモート削除保留中・未ペアリング・URL未設定・
    /// read権限全denied・HMAC鍵未設定・Workers+D1時のE2EE鍵未設定のいずれかに
    /// 該当する場合は `force == true` であっても必ず `false` を返す。
    static func shouldPush(
        consentEnabled: Bool,
        killSwitchEnabled: Bool,
        isPaired: Bool,
        baseURL: URL?,
        deploymentMode: KMRelayDeploymentMode = .homeHost,
        hasE2EEKey: Bool = false,
        hasHMACSecret: Bool = true,
        pendingRemoteDeletion: Bool = false,
        allowedReadCapabilities: Set<KMRelayCapability> = Set(KMRelayCapability.readCapabilities),
        fingerprint: String,
        lastPushedFingerprint: String?,
        force: Bool = false
    ) -> Bool {
        guard consentEnabled,
              !killSwitchEnabled,
              !pendingRemoteDeletion,
              isPaired,
              baseURL != nil,
              hasHMACSecret
        else {
            return false
        }
        let readSet = allowedReadCapabilities.intersection(KMRelayCapability.readCapabilities)
        guard !readSet.isEmpty else {
            return false
        }
        if deploymentMode.requiresE2EE && !hasE2EEKey {
            return false
        }
        if force {
            return true
        }
        return fingerprint != lastPushedFingerprint
    }
}

// MARK: - Pure Snapshot Builder

enum KMRelaySnapshotBuilder {
    private struct FingerprintPayload: Encodable {
        let schemaVersion: Int
        let source: String
        let includedCapabilities: [String]
        let summary: KMRelaySnapshotSummary?
        let truncation: KMRelaySnapshotTruncation?
        let range: KMRelaySnapshotRange?
        let accounts: [KMRelaySnapshotAccount]
        let categories: [KMRelaySnapshotCategory]
        let transactions: [KMRelaySnapshotTransaction]
        let monthly: [KMRelaySnapshotMonthly]
    }

    /// Asia/Tokyo タイムゾーンで ISO-8601 日時文字列を生成する
    static func formatTokyoISO8601(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = TimeZone(identifier: "Asia/Tokyo")
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }

    static func makeSnapshot(
        accounts: [KMAccount],
        categories: [KMCategory],
        transactions: [KMTransaction],
        allowedReadCapabilities: Set<KMRelayCapability> = Set(KMRelayCapability.readCapabilities),
        limits: KMRelaySnapshotLimits = .default,
        generatedAt: Date = Date()
    ) throws -> KMRelaySnapshotDocument {
        let effectiveReads = allowedReadCapabilities.intersection(KMRelayCapability.readCapabilities)
        guard !effectiveReads.isEmpty else {
            throw KMRelaySnapshotError.noAllowedReadCapabilities
        }
        let includedCapabilityNames = effectiveReads.map(\.rawValue).sorted()

        let allowSummary = effectiveReads.contains(.readSummary)
        let allowBalances = effectiveReads.contains(.readBalances)
        let allowCategories = effectiveReads.contains(.readCategories)
        let allowTransactions = effectiveReads.contains(.readTransactions)
        let allowMonthly = effectiveReads.contains(.readMonthly)

        let accountNameById = Dictionary(uniqueKeysWithValues: accounts.map { ($0.id, $0.name) })
        let categoryNameById = Dictionary(uniqueKeysWithValues: categories.map { ($0.id, $0.name) })

        let snapshotAccounts: [KMRelaySnapshotAccount]
        if allowBalances {
            snapshotAccounts = accounts
                .sorted { $0.id < $1.id }
                .map { account in
                    KMRelaySnapshotAccount(
                        id: account.id,
                        name: account.name,
                        offBudget: account.offbudget == true,
                        closed: account.closed,
                        balanceYen: account.balanceYen
                    )
                }
        } else {
            snapshotAccounts = []
        }

        let snapshotCategories: [KMRelaySnapshotCategory]
        if allowCategories {
            snapshotCategories = categories.enumerated().map { index, category in
                KMRelaySnapshotCategory(
                    id: category.id,
                    name: category.name,
                    isIncome: category.isIncome,
                    hidden: category.hidden,
                    groupId: category.groupId,
                    groupName: category.groupName,
                    sortOrder: index
                )
            }
        } else {
            snapshotCategories = []
        }

        // 基準暦月（Asia/Tokyo）で期間上限を算出する（同一月内の秒変化で fingerprint がブレない）
        let referenceMonth = KMDate(instant: generatedAt).yearMonth
        let txMinMonth = referenceMonth.shifted(by: -(limits.transactionLookbackMonths - 1))
        let monthlyMinMonth = referenceMonth.shifted(by: -(limits.monthlyLookbackMonths - 1))

        let allVisibleTransactions = transactions
            .filter { $0.kind != .transfer || $0.amountYen < 0 }
            .sorted {
                if $0.date != $1.date { return $0.date > $1.date }
                return $0.id < $1.id
            }

        var transactionsTruncated = false
        var totalTransactionsInWindow = 0
        let snapshotTransactions: [KMRelaySnapshotTransaction]
        var transactionMonths: [KMYearMonth] = []

        if allowTransactions {
            let inWindow = allVisibleTransactions.filter { $0.date.yearMonth >= txMinMonth }
            totalTransactionsInWindow = inWindow.count
            let droppedByDate = inWindow.count < allVisibleTransactions.count
            let droppedByCount = inWindow.count > limits.maxTransactions
            transactionsTruncated = droppedByDate || droppedByCount

            let limited = Array(inWindow.prefix(limits.maxTransactions))
            transactionMonths = Array(Set(limited.map(\.date.yearMonth))).sorted()
            snapshotTransactions = limited.map { row -> KMRelaySnapshotTransaction in
                let splits = (row.splits ?? []).map { split in
                    KMRelaySnapshotSplit(
                        id: split.id,
                        amountYen: split.amountYen,
                        categoryId: split.categoryId,
                        categoryName: split.categoryId.flatMap { categoryNameById[$0] },
                        payeeName: split.payeeName,
                        memo: split.memo
                    )
                }
                return KMRelaySnapshotTransaction(
                    id: row.id,
                    date: row.date.rawValue,
                    amountYen: row.amountYen,
                    accountId: row.accountId,
                    accountName: accountNameById[row.accountId] ?? row.accountId,
                    transferAccountId: row.transferAccountId,
                    transferAccountName: row.transferAccountId.flatMap { accountNameById[$0] ?? $0 },
                    payeeName: row.payeeName,
                    categoryId: row.categoryId,
                    categoryName: row.categoryId.flatMap { categoryNameById[$0] } ?? row.categoryName,
                    memo: row.memo,
                    excludedFromSpending: row.excludedFromSpending == true,
                    updatedAt: row.updatedAt.map { formatTokyoISO8601($0) },
                    splits: splits
                )
            }
        } else {
            snapshotTransactions = []
        }

        // 月次集計（read.monthly 許可時は元取引から計算し、read.transactions が denied でも集計可能にする）
        let allDistinctMonths = Array(Set(transactions.map(\.date.yearMonth))).sorted()
        var monthlyTruncated = false
        let snapshotMonthly: [KMRelaySnapshotMonthly]
        var monthlyMonths: [KMYearMonth] = []

        if allowMonthly {
            let windowMonths = allDistinctMonths.filter { $0 >= monthlyMinMonth }
            let limitedMonths = Array(windowMonths.suffix(limits.monthlyLookbackMonths))
            monthlyTruncated = limitedMonths.count < allDistinctMonths.count
            monthlyMonths = limitedMonths
            snapshotMonthly = try limitedMonths.map { month in
                let summary = try KMTransactionAggregation.monthly(
                    transactions: transactions,
                    accounts: accounts,
                    categories: categories,
                    month: month
                )
                return KMRelaySnapshotMonthly(
                    month: month.rawValue,
                    incomeYen: summary.incomeYen,
                    expenseYen: summary.expenseYen,
                    balanceYen: summary.balanceYen,
                    byCategory: summary.categories.map { cat in
                        KMRelaySnapshotMonthlyCategory(
                            categoryId: cat.categoryId,
                            categoryName: cat.categoryName,
                            expenseYen: cat.amountYen
                        )
                    }
                )
            }
        } else {
            snapshotMonthly = []
        }

        let summary: KMRelaySnapshotSummary? = allowSummary ? KMRelaySnapshotSummary(
            months: allDistinctMonths.count,
            accountsTotal: accounts.count,
            accountsOpen: accounts.filter { !$0.closed }.count,
            accountsClosed: accounts.filter(\.closed).count,
            transactionsCount: allVisibleTransactions.count
        ) : nil

        let rangeMonths: [KMYearMonth] = {
            if allowSummary {
                return allDistinctMonths
            }
            let combined = Set(transactionMonths).union(monthlyMonths)
            return combined.sorted()
        }()

        let range: KMRelaySnapshotRange? = {
            guard let first = rangeMonths.first, let last = rangeMonths.last else { return nil }
            return KMRelaySnapshotRange(fromMonth: first.rawValue, toMonth: last.rawValue)
        }()

        let truncation: KMRelaySnapshotTruncation? = (allowTransactions || allowMonthly) ? KMRelaySnapshotTruncation(
            transactionsTruncated: transactionsTruncated,
            transactionLimit: limits.maxTransactions,
            transactionLookbackMonths: limits.transactionLookbackMonths,
            monthlyTruncated: monthlyTruncated,
            monthlyLookbackMonths: limits.monthlyLookbackMonths,
            totalTransactionsInWindow: totalTransactionsInWindow
        ) : nil

        let fingerprintPayload = FingerprintPayload(
            schemaVersion: 1,
            source: "ios-app",
            includedCapabilities: includedCapabilityNames,
            summary: summary,
            truncation: truncation,
            range: range,
            accounts: snapshotAccounts,
            categories: snapshotCategories,
            transactions: snapshotTransactions,
            monthly: snapshotMonthly
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let payloadData = try encoder.encode(fingerprintPayload)
        let digest = SHA256.hash(data: payloadData)
        let revision = digest.map { String(format: "%02x", $0) }.joined()

        return KMRelaySnapshotDocument(
            schemaVersion: 1,
            source: "ios-app",
            generatedAt: formatTokyoISO8601(generatedAt),
            revision: revision,
            includedCapabilities: includedCapabilityNames,
            summary: summary,
            truncation: truncation,
            range: range,
            accounts: snapshotAccounts,
            categories: snapshotCategories,
            transactions: snapshotTransactions,
            monthly: snapshotMonthly
        )
    }

    static func computeFingerprint(
        accounts: [KMAccount],
        categories: [KMCategory],
        transactions: [KMTransaction],
        allowedReadCapabilities: Set<KMRelayCapability> = Set(KMRelayCapability.readCapabilities),
        limits: KMRelaySnapshotLimits = .default,
        referenceDate: Date = Date()
    ) -> String {
        guard let doc = try? makeSnapshot(
            accounts: accounts,
            categories: categories,
            transactions: transactions,
            allowedReadCapabilities: allowedReadCapabilities,
            limits: limits,
            generatedAt: referenceDate
        ) else {
            return ""
        }
        return doc.revision
    }

    static func encodeJSONData(
        _ document: KMRelaySnapshotDocument,
        maxBytes: Int? = nil
    ) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(document)
        if let maxBytes, data.count > maxBytes {
            throw KMRelaySnapshotError.payloadTooLarge(actualBytes: data.count, limitBytes: maxBytes)
        }
        return data
    }
}
