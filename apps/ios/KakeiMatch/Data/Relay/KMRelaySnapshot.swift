import CryptoKit
import Foundation

// MARK: - Minimized Snapshot v1 Schema (K9: independent categories[] 7 fields)

struct KMRelaySnapshotRange: Codable, Equatable, Sendable {
    let fromMonth: String
    let toMonth: String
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
    let range: KMRelaySnapshotRange?
    let accounts: [KMRelaySnapshotAccount]
    let categories: [KMRelaySnapshotCategory]
    let transactions: [KMRelaySnapshotTransaction]
    let monthly: [KMRelaySnapshotMonthly]
}

// MARK: - Fail-Closed Push Policy

/// リレーへの最小化スナップショット送信可否を判定するポリシー（fail-closed）
enum KMRelaySnapshotPushPolicy {
    /// 明示的同意オフ・キルスイッチオン・未ペアリング・URL未設定・Workers+D1時のE2EE鍵未設定のいずれかに
    /// 該当する場合は `force == true` であっても必ず `false` を返す。
    static func shouldPush(
        consentEnabled: Bool,
        killSwitchEnabled: Bool,
        isPaired: Bool,
        baseURL: URL?,
        deploymentMode: KMRelayDeploymentMode = .homeHost,
        hasE2EEKey: Bool = false,
        fingerprint: String,
        lastPushedFingerprint: String?,
        force: Bool = false
    ) -> Bool {
        guard consentEnabled, !killSwitchEnabled, isPaired, baseURL != nil else {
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
        generatedAt: Date = Date()
    ) throws -> KMRelaySnapshotDocument {
        let accountNameById = Dictionary(uniqueKeysWithValues: accounts.map { ($0.id, $0.name) })
        let categoryNameById = Dictionary(uniqueKeysWithValues: categories.map { ($0.id, $0.name) })

        let snapshotAccounts = accounts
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

        let snapshotCategories = categories.enumerated().map { index, category in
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

        // 振替は契約上出金側（負金額）または単一行のみを出力し、日付降順・ID昇順で決定論的に並べる
        let visibleTransactions = transactions
            .filter { $0.kind != .transfer || $0.amountYen < 0 }
            .sorted {
                if $0.date != $1.date { return $0.date > $1.date }
                return $0.id < $1.id
            }

        let snapshotTransactions = visibleTransactions.map { row -> KMRelaySnapshotTransaction in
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

        // 月次集計（全取引の月を昇順に集計）
        let distinctMonths = Array(Set(transactions.map(\.date.yearMonth))).sorted()
        let snapshotMonthly: [KMRelaySnapshotMonthly] = try distinctMonths.map { month in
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

        let range: KMRelaySnapshotRange? = {
            guard let first = distinctMonths.first, let last = distinctMonths.last else { return nil }
            return KMRelaySnapshotRange(fromMonth: first.rawValue, toMonth: last.rawValue)
        }()

        let fingerprintPayload = FingerprintPayload(
            schemaVersion: 1,
            source: "ios-app",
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
        transactions: [KMTransaction]
    ) -> String {
        guard let doc = try? makeSnapshot(
            accounts: accounts,
            categories: categories,
            transactions: transactions,
            generatedAt: Date(timeIntervalSince1970: 0)
        ) else {
            return ""
        }
        return doc.revision
    }

    static func encodeJSONData(_ document: KMRelaySnapshotDocument) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(document)
    }
}
