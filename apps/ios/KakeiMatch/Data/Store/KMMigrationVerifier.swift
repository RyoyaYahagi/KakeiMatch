import CryptoKit
import Foundation

/// Per-collection count comparison result.
struct KMCountComparison: Equatable, Sendable {
    var source: Int
    var target: Int
    var matches: Bool { source == target }
}

/// Detailed 4-layer verification report. Never contains sensitive financial strings or raw payloads.
struct KMMigrationVerificationReport: Equatable, Sendable {
    var passed: Bool
    var failureCode: KMMigrationFailureCode?
    var collectionCounts: [String: KMCountComparison]
    var artifactCount: KMCountComparison
    var provenanceCount: KMCountComparison
    var revisionMatch: Bool
    var amountSummaryMatch: Bool
    var fingerprintMatches: [String: Bool]
    var artifactsBinaryMatch: Bool
    var provenanceBinaryMatch: Bool
    var referentialIntegrityPassed: Bool
    var mismatches: [String]
}

/// Requirement ③: 4-layer migration verifier comparing a read-only legacy SQLite snapshot against
/// a freshly reopened SwiftData store readback.
enum KMMigrationVerifier {
    static let allCollectionKeys: [String] = [
        "transactions",
        "accounts",
        "categories",
        "groups",
        "payees",
        "receipts",
        "receipt-drafts",
        "imports",
        "statements",
        "runs",
        "resolutions",
        "suspected",
        "recurring",
        "payroll",
        "rules",
        "rule-overrides",
        "service-state",
        "ledger-writes",
        "master-writes",
        "settings",
        "monthly-settings",
        "native-budgets",
    ]

    static func verify(source: KMLegacySnapshot, target: KMLegacySnapshot) throws -> KMMigrationVerificationReport {
        var mismatches: [String] = []
        var firstFailureCode: KMMigrationFailureCode?

        func recordFailure(_ code: KMMigrationFailureCode, _ tag: String) {
            if firstFailureCode == nil { firstFailureCode = code }
            mismatches.append(tag)
        }

        // MARK: Layer 1 - Count Verification (all 22 collections + artifacts + provenance + control.revision)
        let sourceCounts = collectionCounts(for: source)
        let targetCounts = collectionCounts(for: target)
        var countComparisons: [String: KMCountComparison] = [:]
        for key in allCollectionKeys {
            let comparison = KMCountComparison(source: sourceCounts[key] ?? 0, target: targetCounts[key] ?? 0)
            countComparisons[key] = comparison
            if !comparison.matches {
                recordFailure(.verificationCountMismatch, "count:\(key)")
            }
        }
        let artifactCount = KMCountComparison(source: source.artifacts.count, target: target.artifacts.count)
        if !artifactCount.matches {
            recordFailure(.verificationCountMismatch, "count:artifacts")
        }
        let provenanceCount = KMCountComparison(source: source.provenance.count, target: target.provenance.count)
        if !provenanceCount.matches {
            recordFailure(.verificationCountMismatch, "count:provenance")
        }
        let revisionMatch = source.revision == target.revision
        if !revisionMatch {
            recordFailure(.verificationCountMismatch, "control:revision")
        }

        // MARK: Layer 2 - Amount & Balance Verification
        let sourceAmounts = try computeAmountSummary(for: source)
        let targetAmounts = try computeAmountSummary(for: target)
        let amountSummaryMatch = (sourceAmounts == targetAmounts)
        if !amountSummaryMatch {
            recordFailure(.verificationAmountMismatch, "amounts:summary")
        }

        // MARK: Layer 3 - Canonical JSON SHA-256 (all 22 collections) + Binary SHA-256 (artifacts & provenance)
        let sourceFingerprints = try computeCollectionFingerprints(for: source)
        let targetFingerprints = try computeCollectionFingerprints(for: target)
        var fingerprintMatches: [String: Bool] = [:]
        for key in allCollectionKeys {
            let match = (sourceFingerprints[key] != nil && sourceFingerprints[key] == targetFingerprints[key])
            fingerprintMatches[key] = match
            if !match {
                recordFailure(.verificationFingerprintMismatch, "fingerprint:\(key)")
            }
        }

        let artifactsBinaryMatch = try verifyArtifactsBinary(source: source.artifacts, target: target.artifacts)
        if !artifactsBinaryMatch {
            recordFailure(.verificationArtifactMismatch, "binary:artifacts")
        }

        let provenanceBinaryMatch = verifyProvenanceBinary(source: source.provenance, target: target.provenance)
        if !provenanceBinaryMatch {
            recordFailure(.verificationProvenanceMismatch, "binary:provenance")
        }

        // MARK: Layer 4 - Referential Integrity Verification
        let refMismatches = try verifyReferentialIntegrity(source: source, target: target)
        let referentialIntegrityPassed = refMismatches.isEmpty
        if !referentialIntegrityPassed {
            for tag in refMismatches {
                recordFailure(.verificationReferentialMismatch, tag)
            }
        }

        let passed = mismatches.isEmpty
        return KMMigrationVerificationReport(
            passed: passed,
            failureCode: firstFailureCode,
            collectionCounts: countComparisons,
            artifactCount: artifactCount,
            provenanceCount: provenanceCount,
            revisionMatch: revisionMatch,
            amountSummaryMatch: amountSummaryMatch,
            fingerprintMatches: fingerprintMatches,
            artifactsBinaryMatch: artifactsBinaryMatch,
            provenanceBinaryMatch: provenanceBinaryMatch,
            referentialIntegrityPassed: referentialIntegrityPassed,
            mismatches: mismatches
        )
    }

    // MARK: - Layer 1 Helpers

    private static func collectionCounts(for snapshot: KMLegacySnapshot) -> [String: Int] {
        [
            "transactions": snapshot.transactions.count,
            "accounts": snapshot.accounts.count,
            "categories": snapshot.categories.count,
            "groups": snapshot.groups.count,
            "payees": snapshot.payees.count,
            "receipts": snapshot.receipts.count,
            "receipt-drafts": snapshot.receiptDrafts.count,
            "imports": snapshot.imports.count,
            "statements": snapshot.statements.count,
            "runs": snapshot.runs.count,
            "resolutions": snapshot.resolutions.count,
            "suspected": snapshot.suspected.count,
            "recurring": snapshot.recurring.count,
            "payroll": snapshot.payroll.count,
            "rules": snapshot.rules.count,
            "rule-overrides": snapshot.ruleOverrides.count,
            "service-state": 1,
            "ledger-writes": 1,
            "master-writes": 1,
            "settings": 1,
            "monthly-settings": 1,
            "native-budgets": 1,
        ]
    }

    // MARK: - Layer 2 Helpers

    private struct AccountBalanceTuple: Equatable {
        var baseBalanceYen: Int
        var openingEntriesYen: Int
        var computedBalanceYen: Int
    }

    private struct AmountSummary: Equatable {
        var totalTransactionsYen: Int
        var totalsByKind: [KMTransactionKind: Int]
        var splitParentTotalYen: Int
        var splitChildrenTotalYen: Int
        var splitParentChildAllEqual: Bool
        var accountBalances: [String: AccountBalanceTuple]
        var defaultBudgetTotalYen: Int?
        var defaultCategoryAllocationsTotalYen: Int
        var monthlyBudgetTotalsYen: Int
        var monthlyCategoryOverridesTotalYen: Int
        var nativeBudgetsTotalYen: Int
    }

    private static func computeAmountSummary(for snapshot: KMLegacySnapshot) throws -> AmountSummary {
        var totalTransactions = 0
        var byKind: [KMTransactionKind: Int] = [.expense: 0, .income: 0, .transfer: 0]
        var splitParentTotal = 0
        var splitChildrenTotal = 0
        var splitAllEqual = true
        var txByAccount: [String: Int] = [:]

        for tx in snapshot.transactions {
            totalTransactions = try KMYen.add(totalTransactions, tx.amountYen)
            byKind[tx.kind] = try KMYen.add(byKind[tx.kind] ?? 0, tx.amountYen)
            txByAccount[tx.accountId] = try KMYen.add(txByAccount[tx.accountId] ?? 0, tx.amountYen)

            if tx.isSplit == true {
                splitParentTotal = try KMYen.add(splitParentTotal, tx.amountYen)
                let children = tx.splits ?? []
                var childSum = 0
                for split in children {
                    childSum = try KMYen.add(childSum, split.amountYen)
                }
                splitChildrenTotal = try KMYen.add(splitChildrenTotal, childSum)
                if childSum != tx.amountYen {
                    splitAllEqual = false
                }
            }
        }

        var openingByAccount: [String: Int] = [:]
        for entry in snapshot.masterWriteState.balanceEntries {
            openingByAccount[entry.accountId] = try KMYen.add(openingByAccount[entry.accountId] ?? 0, entry.amountYen)
        }

        var accountBalances: [String: AccountBalanceTuple] = [:]
        for account in snapshot.accounts {
            let base = try KMYen.checked(account.balanceYen)
            let opening = openingByAccount[account.id] ?? 0
            let txTotal = txByAccount[account.id] ?? 0
            let computed = try KMYen.add(try KMYen.add(base, opening), txTotal)
            accountBalances[account.id] = AccountBalanceTuple(
                baseBalanceYen: base,
                openingEntriesYen: opening,
                computedBalanceYen: computed
            )
        }

        var defaultCategoryAllocationsTotal = 0
        for amount in snapshot.monthlySettings.defaults.values {
            defaultCategoryAllocationsTotal = try KMYen.add(defaultCategoryAllocationsTotal, amount)
        }

        var monthlyBudgetTotals = 0
        for value in (snapshot.monthlySettings.monthlyTotals ?? [:]).values {
            if case .amount(let amount) = value {
                monthlyBudgetTotals = try KMYen.add(monthlyBudgetTotals, amount)
            }
        }

        var monthlyCategoryOverridesTotal = 0
        for monthMap in snapshot.monthlySettings.monthlyOverrides.values {
            for value in monthMap.values {
                if case .amount(let amount) = value {
                    monthlyCategoryOverridesTotal = try KMYen.add(monthlyCategoryOverridesTotal, amount)
                }
            }
        }

        var nativeBudgetsTotal = 0
        for monthMap in snapshot.nativeBudgets.values {
            for amount in monthMap.values {
                nativeBudgetsTotal = try KMYen.add(nativeBudgetsTotal, amount)
            }
        }

        return AmountSummary(
            totalTransactionsYen: totalTransactions,
            totalsByKind: byKind,
            splitParentTotalYen: splitParentTotal,
            splitChildrenTotalYen: splitChildrenTotal,
            splitParentChildAllEqual: splitAllEqual,
            accountBalances: accountBalances,
            defaultBudgetTotalYen: snapshot.monthlySettings.defaultTotal,
            defaultCategoryAllocationsTotalYen: defaultCategoryAllocationsTotal,
            monthlyBudgetTotalsYen: monthlyBudgetTotals,
            monthlyCategoryOverridesTotalYen: monthlyCategoryOverridesTotal,
            nativeBudgetsTotalYen: nativeBudgetsTotal
        )
    }

    // MARK: - Layer 3 Helpers

    private static func canonicalSHA256<T: Encodable>(_ value: T) throws -> String {
        let encoder = KMJSON.encoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(value)
        return sha256Hex(data)
    }

    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func computeCollectionFingerprints(for snapshot: KMLegacySnapshot) throws -> [String: String] {
        let sortedDrafts = snapshot.receiptDrafts.sorted { $0.key < $1.key }.map(\.value)
        return [
            "transactions": try canonicalSHA256(snapshot.transactions),
            "accounts": try canonicalSHA256(snapshot.accounts),
            "categories": try canonicalSHA256(snapshot.categories),
            "groups": try canonicalSHA256(snapshot.groups),
            "payees": try canonicalSHA256(snapshot.payees),
            "receipts": try canonicalSHA256(snapshot.receipts),
            "receipt-drafts": try canonicalSHA256(sortedDrafts),
            "imports": try canonicalSHA256(snapshot.imports),
            "statements": try canonicalSHA256(snapshot.statements),
            "runs": try canonicalSHA256(snapshot.runs),
            "resolutions": try canonicalSHA256(snapshot.resolutions),
            "suspected": try canonicalSHA256(snapshot.suspected),
            "recurring": try canonicalSHA256(snapshot.recurring),
            "payroll": try canonicalSHA256(snapshot.payroll),
            "rules": try canonicalSHA256(snapshot.rules),
            "rule-overrides": try canonicalSHA256(snapshot.ruleOverrides),
            "service-state": try canonicalSHA256(snapshot.serviceState),
            "ledger-writes": try canonicalSHA256(snapshot.ledgerWriteState),
            "master-writes": try canonicalSHA256(snapshot.masterWriteState),
            "settings": try canonicalSHA256(snapshot.settings),
            "monthly-settings": try canonicalSHA256(snapshot.monthlySettings),
            "native-budgets": try canonicalSHA256(snapshot.nativeBudgets),
        ]
    }

    private static func verifyArtifactsBinary(source: [KMBackupArtifact], target: [KMBackupArtifact]) throws -> Bool {
        guard source.count == target.count else { return false }
        let sourceMap = Dictionary(uniqueKeysWithValues: source.map { ($0.metadata.id, $0) })
        let targetMap = Dictionary(uniqueKeysWithValues: target.map { ($0.metadata.id, $0) })
        guard sourceMap.count == source.count, targetMap.count == target.count,
              Set(sourceMap.keys) == Set(targetMap.keys) else {
            return false
        }
        for (id, srcArtifact) in sourceMap {
            guard let dstArtifact = targetMap[id] else { return false }
            let srcMetaHash = try canonicalSHA256(srcArtifact.metadata)
            let dstMetaHash = try canonicalSHA256(dstArtifact.metadata)
            guard srcMetaHash == dstMetaHash,
                  srcArtifact.data.count == dstArtifact.data.count,
                  sha256Hex(srcArtifact.data) == sha256Hex(dstArtifact.data) else {
                return false
            }
        }
        return true
    }

    private static func verifyProvenanceBinary(source: [KMLegacyProvenanceEntry], target: [KMLegacyProvenanceEntry]) -> Bool {
        guard source.count == target.count else { return false }
        let sourceMap = Dictionary(uniqueKeysWithValues: source.map { ($0.id, $0.payload) })
        let targetMap = Dictionary(uniqueKeysWithValues: target.map { ($0.id, $0.payload) })
        guard sourceMap.count == source.count, targetMap.count == target.count,
              Set(sourceMap.keys) == Set(targetMap.keys) else {
            return false
        }
        for (id, srcData) in sourceMap {
            guard let dstData = targetMap[id],
                  srcData.count == dstData.count,
                  sha256Hex(srcData) == sha256Hex(dstData) else {
                return false
            }
        }
        return true
    }

    // MARK: - Layer 4 Helpers

    private static func verifyReferentialIntegrity(source: KMLegacySnapshot, target: KMLegacySnapshot) throws -> [String] {
        var issues: [String] = []

        let targetAccountIds = Set(target.accounts.map(\.id))
        let targetTxById = Dictionary(uniqueKeysWithValues: target.transactions.map { ($0.id, $0) })
        let targetArtifactIds = Set(target.artifacts.map(\.metadata.id))
        let targetImportIds = Set(target.imports.map(\.id))

        // 1. Transaction accountId existence, transfer pairing, and split parent-child sum consistency
        for tx in target.transactions {
            if !targetAccountIds.contains(tx.accountId) {
                issues.append("ref:transaction_account_missing")
                break
            }
            if tx.kind == .transfer {
                if let transferAccountId = tx.transferAccountId, !targetAccountIds.contains(transferAccountId) {
                    issues.append("ref:transfer_account_missing")
                    break
                }
                if let transferId = tx.transferId, targetTxById[transferId] == nil {
                    issues.append("ref:transfer_peer_missing")
                    break
                }
            }
            if tx.isSplit == true {
                let childSum = try (tx.splits ?? []).reduce(0) { try KMYen.add($0, $1.amountYen) }
                if childSum != tx.amountYen {
                    issues.append("ref:split_sum_mismatch")
                    break
                }
            }
        }

        // 2. Receipt image blobId existence in artifacts (for all blobs present in source)
        let sourceArtifactIds = Set(source.artifacts.map(\.metadata.id))
        for receipt in target.receipts {
            if let blobId = receipt.image?.blobId, sourceArtifactIds.contains(blobId), !targetArtifactIds.contains(blobId) {
                issues.append("ref:receipt_artifact_missing")
                break
            }
        }

        // 3. receipt-drafts key set exact match
        if Set(source.receiptDrafts.keys) != Set(target.receiptDrafts.keys) {
            issues.append("ref:receipt_drafts_keys_mismatch")
        }

        // 4. statements[].importId existence in imports
        for statement in target.statements {
            if !targetImportIds.contains(statement.importId) {
                issues.append("ref:statement_import_missing")
                break
            }
        }

        return issues
    }
}
