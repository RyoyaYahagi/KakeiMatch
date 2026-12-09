import Foundation
import XCTest
@testable import KakeiMatch

final class ReconciliationPerformanceTests: XCTestCase {
    private struct Fixture: Sendable {
        let accounts: [KMAccount]
        let categories: [KMCategory]
        let groups: [KMCategoryGroup]
        let transactions: [KMTransaction]
        let statements: [KMStatementTransaction]
        let receipts: [KMReceipt]
        let run: KMReconciliationRun
        let resolutions: [KMReconciliationResolution]
        let suspected: [KMSuspectedStatement]
        let transactionsById: [String: KMTransaction]
        let unresolvedIds: Set<String>
        let batchLookupIds: Set<String>
        let referenceDate: Date

        static let shared = make()

        private static func make() -> Fixture {
            var rng = KMPerformanceSplitMix64(seed: 0x0000_0613_2026_1209)
            let referenceDate = Date(timeIntervalSince1970: 1_790_000_000)

            let accounts: [KMAccount] = [
                KMAccount(id: "acc-smbc", name: "三井住友カード", accountType: .creditCard, statementProvider: .smbcCard),
                KMAccount(id: "acc-rakuten", name: "楽天カード", accountType: .creditCard, statementProvider: .rakutenCard),
                KMAccount(id: "acc-paypay", name: "PayPay", accountType: .other, statementProvider: .paypay),
                KMAccount(id: "acc-bank", name: "メイン銀行", accountType: .bank),
            ]

            var groups: [KMCategoryGroup] = []
            var categories: [KMCategory] = []
            groups.reserveCapacity(20)
            categories.reserveCapacity(200)
            for groupIndex in 0..<20 {
                let groupId = String(format: "grp-%02d", groupIndex)
                let isHiddenGroup = groupIndex >= 16
                var categoryIds: [String] = []
                for offset in 0..<10 {
                    let index = groupIndex * 10 + offset
                    let catId = String(format: "cat-%03d", index)
                    categoryIds.append(catId)
                    categories.append(
                        KMCategory(
                            id: catId,
                            name: "カテゴリ\(index)",
                            isIncome: false,
                            hidden: offset == 9,
                            groupName: "グループ\(groupIndex)",
                            groupId: groupId,
                            usageCount: Int(rng.next() % 5)
                        )
                    )
                }
                groups.append(
                    KMCategoryGroup(
                        id: groupId,
                        name: "グループ\(groupIndex)",
                        isIncome: false,
                        hidden: isHiddenGroup,
                        categoryIds: categoryIds
                    )
                )
            }

            let merchants = [
                "スーパーみどり 本店",
                "ドラッグストア青葉",
                "コンビニ中央24",
                "カフェラテ駅前",
                "ホームセンター北口",
                "レストラン太陽",
                "家電量販店ウエスト",
                "書店ブックモール",
                "電気ガスサービス",
                "交通チャージ",
            ]
            let providers: [KMStatementProvider] = [.smbcCard, .rakutenCard, .aeonCard, .paypay, .paypayCard]

            var transactions: [KMTransaction] = []
            transactions.reserveCapacity(3_000)
            for index in 0..<3_000 {
                let year = 2025 + (index % 2)
                let month = 1 + (index % 12)
                // KMDate(rawValue:) は暦日検証で precondition するため全月で安全な 1...28 日に収める。
                let day = 1 + (index % 28)
                let date = KMDate(rawValue: String(format: "%04d-%02d-%02d", year, month, day))
                let amount = 300 + Int(rng.next() % 18_000)
                let merchant = merchants[index % merchants.count]
                let account = accounts[index % accounts.count]
                let category = categories[index % 100]
                transactions.append(
                    KMTransaction(
                        id: String(format: "tx-%04d", index),
                        date: date,
                        amountYen: -amount,
                        kind: .expense,
                        payeeName: merchant,
                        categoryName: category.name,
                        accountId: account.id,
                        categoryId: category.id
                    )
                )
            }
            let transactionsById = Dictionary(transactions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })

            var receipts: [KMReceipt] = []
            receipts.reserveCapacity(1_000)
            for index in 0..<1_000 {
                let tx = transactions[index]
                let confirmed = KMConfirmedReceipt(
                    merchant: tx.payeeName ?? "合成店舗",
                    purchasedDate: tx.date,
                    purchasedTime: nil,
                    totalAmountYen: abs(tx.amountYen),
                    categoryId: tx.categoryId ?? "cat-000",
                    accountId: tx.accountId,
                    excludedFromSpending: nil,
                    memo: nil,
                    taxAmountYen: nil,
                    items: nil,
                    adjustments: nil,
                    taxes: nil
                )
                receipts.append(
                    KMReceipt(
                        id: String(format: "rcpt-%04d", index),
                        createdAt: referenceDate,
                        updatedAt: referenceDate,
                        image: nil,
                        extraction: nil,
                        aiFlowId: nil,
                        itemCategories: nil,
                        reviewedWarnings: nil,
                        classificationAttempt: nil,
                        aiSuggestion: KMReceipt.AISuggestion(
                            categoryId: tx.categoryId,
                            source: .unclassified,
                            probabilities: nil,
                            model: nil,
                            attemptedAt: nil,
                            flowId: nil,
                            categoryRules: nil
                        ),
                        confirmedValue: confirmed,
                        registration: KMReceipt.Registration(
                            status: .applied,
                            actualTransactionId: tx.id,
                            lastError: nil
                        )
                    )
                )
            }

            var statements: [KMStatementTransaction] = []
            statements.reserveCapacity(1_500)
            for index in 0..<1_500 {
                let tx = transactions[index]
                let provider = providers[index % providers.count]
                // 500 円以下・10,000 円以上・同日複数件を混ぜ、attention の全判定経路を通す。
                let amountYen: Int
                switch index % 10 {
                case 0: amountYen = 350
                case 1: amountYen = 15_000
                default: amountYen = abs(tx.amountYen)
                }
                statements.append(
                    KMStatementTransaction(
                        id: String(format: "stmt-%04d", index),
                        importId: "import-001",
                        provider: provider,
                        externalId: nil,
                        kind: .purchase,
                        usedDate: tx.date,
                        usedTime: nil,
                        postedDate: nil,
                        merchant: tx.payeeName ?? "合成店舗",
                        amountYen: amountYen,
                        paymentMethod: nil,
                        sourceFingerprint: String(format: "fp-%04d", index),
                        duplicateOrdinal: 0
                    )
                )
            }

            var candidates: [KMReconciliationCandidate] = []
            var statementResults: [KMReconciliationStatementResult] = []
            var resolutions: [KMReconciliationResolution] = []
            var unresolvedIds: Set<String> = []
            candidates.reserveCapacity(1_500)
            statementResults.reserveCapacity(1_500)

            for index in 0..<1_500 {
                let statementId = statements[index].id
                if index < 300 {
                    statementResults.append(
                        KMReconciliationStatementResult(
                            statementTransactionId: statementId,
                            status: .matched,
                            matchedReceiptId: receipts[index].id,
                            reasonCodes: ["exact"]
                        )
                    )
                    resolutions.append(
                        KMReconciliationResolution(
                            id: String(format: "res-%04d", index),
                            runId: "run-perf-001",
                            statementId: statementId,
                            resolution: .sameExpense,
                            source: .automatic,
                            receiptId: receipts[index].id,
                            categoryId: transactions[index].categoryId,
                            accountId: transactions[index].accountId,
                            statementAmountYen: statements[index].amountYen,
                            importedId: nil,
                            status: .applied,
                            actualTransactionId: transactions[index].id,
                            actualSnapshot: nil,
                            statementSnapshot: nil,
                            destinationAccountId: nil,
                            excludedFromSpending: nil,
                            undoRequestedAt: nil,
                            errorCode: nil,
                            createdAt: referenceDate,
                            updatedAt: referenceDate
                        )
                    )
                } else if index < 1_100 {
                    unresolvedIds.insert(statementId)
                    statementResults.append(
                        KMReconciliationStatementResult(
                            statementTransactionId: statementId,
                            status: .needsReview,
                            matchedReceiptId: nil,
                            reasonCodes: ["amount_close"]
                        )
                    )
                    // レシート参照と actual:<id> 参照を混在させ、両方の解決経路を計測する。
                    let primaryReceiptId = index < 900 ? receipts[index].id : "actual:\(transactions[index].id)"
                    let secondaryReceiptId = "actual:\(transactions[(index + 1) % transactions.count].id)"
                    candidates.append(
                        KMReconciliationCandidate(
                            statementTransactionId: statementId,
                            receiptId: primaryReceiptId,
                            rank: 1,
                            score: Decimal(string: "0.92") ?? 1,
                            amountDeltaYen: 0,
                            dateDistanceDays: 0,
                            merchantSimilarity: Decimal(string: "0.95") ?? 1,
                            reasons: ["same_amount"]
                        )
                    )
                    candidates.append(
                        KMReconciliationCandidate(
                            statementTransactionId: statementId,
                            receiptId: secondaryReceiptId,
                            rank: 2,
                            score: Decimal(string: "0.75") ?? 1,
                            amountDeltaYen: 100,
                            dateDistanceDays: 1,
                            merchantSimilarity: Decimal(string: "0.80") ?? 1,
                            reasons: ["near_date"]
                        )
                    )
                } else {
                    unresolvedIds.insert(statementId)
                    statementResults.append(
                        KMReconciliationStatementResult(
                            statementTransactionId: statementId,
                            status: .unmatchedStatement,
                            matchedReceiptId: nil,
                            reasonCodes: ["no_candidate"]
                        )
                    )
                }
            }

            let run = KMReconciliationRun(
                runId: "run-perf-001",
                createdAt: referenceDate,
                completedAt: referenceDate,
                mode: "local",
                analysis: nil,
                inputFingerprint: "perf-fp",
                ruleVersion: "v1",
                candidates: candidates,
                statementResults: statementResults,
                receiptResults: []
            )

            let suspected = [
                KMSuspectedStatement(statementId: statements[1_499].id, markedAt: referenceDate)
            ]
            unresolvedIds.remove(statements[1_499].id)

            let batchLookupIds = Set((0..<500).map { String(format: "tx-%04d", $0 * 5) })

            return Fixture(
                accounts: accounts,
                categories: categories,
                groups: groups,
                transactions: transactions,
                statements: statements,
                receipts: receipts,
                run: run,
                resolutions: resolutions,
                suspected: suspected,
                transactionsById: transactionsById,
                unresolvedIds: unresolvedIds,
                batchLookupIds: batchLookupIds,
                referenceDate: referenceDate
            )
        }
    }

    private func makeSeededSQLiteStore(in directory: URL) throws -> KMSQLiteStore {
        let fixture = Fixture.shared
        return try MainActor.assumeIsolated {
            let store = try KMSQLiteStore(directory: directory)
            let memory = KMInMemoryStore(
                transactions: fixture.transactions,
                accounts: fixture.accounts,
                categories: fixture.categories,
                groups: fixture.groups,
                receipts: fixture.receipts
            )
            memory.statementValues = fixture.statements
            memory.runValues = [fixture.run]
            memory.resolutionValues = fixture.resolutions
            memory.suspectedValues = fixture.suspected
            let dbURL = directory
                .appendingPathComponent(try store.profile().current.uuidString)
                .appendingPathComponent("household.sqlite")
            try KMStoreDatabase(url: dbURL).save(memory)
            return store
        }
    }

    func testReconciliationModelReloadSQLitePerformance() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("km-perf-reconcile-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = try makeSeededSQLiteStore(in: directory)
        let repositories = MainActor.assumeIsolated { KMRepositories(persistent: store) }
        let model = MainActor.assumeIsolated { KMReconciliationModel() }

        // 初回ロードでキャッシュを温め、PR #613 が対象とした再読込時の N+1 解消効果を測る。
        runOnMainActor {
            await model.load(repositories)
        }

        let clock = ContinuousClock()
        var samples: [Double] = []
        var pendingCount = 0
        var transactionCount = 0

        measure(metrics: [XCTClockMetric()], options: KMPerformanceMeasure.options()) {
            let elapsed = clock.measure {
                let counts: (Int, Int)? = self.runOnMainActor {
                    await model.load(repositories)
                    return (model.presentation.pending.count, model.transactions.count)
                }
                if let counts {
                    pendingCount = counts.0
                    transactionCount = counts.1
                }
            }
            samples.append(KMPerformanceMeasure.seconds(from: elapsed))
        }

        XCTAssertGreaterThan(pendingCount, 1_000)
        XCTAssertGreaterThan(transactionCount, 700)
        // 閾値 5.0s の根拠:
        // バッチ取得・辞書化により 3,000 取引・1,500 明細・1,600 候補の再読込は通常数十〜数百 ms で完了する。
        // N+1 の KMSQLiteStore.access 再混入（1,600 回のスナップショット複製）のような桁違いの退行だけを
        // CI ランナーの揺らぎを吸収しながら検知するため緩い上限を置く。
        XCTAssertLessThan(
            KMPerformanceMeasure.median(samples),
            5.0,
            "Reconciliation SQLite reload regressed severely (median=\(KMPerformanceMeasure.median(samples))s, samples=\(samples))"
        )
    }

    func testBatchTransactionsSQLitePerformance() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("km-perf-batch-tx-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = try makeSeededSQLiteStore(in: directory)
        let lookupIds = Fixture.shared.batchLookupIds

        runOnMainActor {
            _ = try await store.transactions(ids: lookupIds)
        }

        let clock = ContinuousClock()
        var samples: [Double] = []
        var fetchedCount = 0

        measure(metrics: [XCTClockMetric()], options: KMPerformanceMeasure.options()) {
            let elapsed = clock.measure {
                let count: Int? = self.runOnMainActor {
                    let result = try await store.transactions(ids: lookupIds)
                    return result.count
                }
                if let count {
                    fetchedCount = count
                }
            }
            samples.append(KMPerformanceMeasure.seconds(from: elapsed))
        }

        XCTAssertEqual(fetchedCount, lookupIds.count)
        // 閾値 2.0s の根拠:
        // 500 ID のバッチ取得は単一 access と 1 パス走査（3,000 取引）で通常数 ms〜数十 ms で完了する。
        // 単件取得ループ（500 回 access）へ退行した桁違いの悪化のみを検知する。
        XCTAssertLessThan(
            KMPerformanceMeasure.median(samples),
            2.0,
            "SQLite batch transactions(ids:) regressed severely (median=\(KMPerformanceMeasure.median(samples))s, samples=\(samples))"
        )
    }

    func testReconciliationReviewAttentionAndSummaryPerformance() throws {
        let fixture = Fixture.shared
        let clock = ContinuousClock()
        var samples: [Double] = []
        var lastAttentionCount = 0
        var lastNeedsReview = 0

        measure(metrics: [XCTClockMetric()], options: KMPerformanceMeasure.options()) {
            let elapsed = clock.measure {
                do {
                    let attention = try KMReconciliationReview.attention(
                        statements: fixture.statements,
                        unresolvedIds: fixture.unresolvedIds
                    )
                    let summary = KMReconciliationReview.summary(
                        run: fixture.run,
                        resolutions: fixture.resolutions,
                        suspected: fixture.suspected
                    )
                    lastAttentionCount = attention.count
                    lastNeedsReview = summary.needsReview
                } catch {
                    XCTFail("Unexpected review error: \(error)")
                }
            }
            samples.append(KMPerformanceMeasure.seconds(from: elapsed))
        }

        XCTAssertGreaterThan(lastAttentionCount, 0)
        XCTAssertEqual(lastNeedsReview, 800)
        // 閾値 2.0s の根拠:
        // 事前集計化により 1,500 明細の attention/summary は O(S + C) で通常数 ms〜数十 ms で完了する。
        // 明細ごとの全件再走査 O(P * S) への退行だけを環境差を避けて検知する。
        XCTAssertLessThan(
            KMPerformanceMeasure.median(samples),
            2.0,
            "ReconciliationReview attention/summary regressed severely (median=\(KMPerformanceMeasure.median(samples))s, samples=\(samples))"
        )
    }

    func testReconciliationPresentationMakeAndCategoryChoicesPerformance() {
        let fixture = Fixture.shared
        let clock = ContinuousClock()
        var samples: [Double] = []
        var lastPendingCount = 0
        var lastCategoryCount = 0

        measure(metrics: [XCTClockMetric()], options: KMPerformanceMeasure.options()) {
            let elapsed = clock.measure {
                let presentation = KMReconciliationPresentation.make(
                    run: fixture.run,
                    resolutions: fixture.resolutions,
                    suspected: fixture.suspected,
                    statements: fixture.statements,
                    receipts: fixture.receipts,
                    transactions: fixture.transactionsById
                )
                let choices = KMReconciliationPresentation.categoryChoices(
                    fixture.categories,
                    groups: fixture.groups
                )
                lastPendingCount = presentation.pending.count
                lastCategoryCount = choices.count
            }
            samples.append(KMPerformanceMeasure.seconds(from: elapsed))
        }

        XCTAssertGreaterThan(lastPendingCount, 1_000)
        XCTAssertGreaterThan(lastCategoryCount, 100)
        // 閾値 2.0s の根拠:
        // 辞書・グルーピング事前構築により通常数 ms〜数十 ms で完了する。
        // 候補・レシートの線形探索 O(P * C + C * R) へ戻った桁違いの悪化のみを検知する。
        XCTAssertLessThan(
            KMPerformanceMeasure.median(samples),
            2.0,
            "ReconciliationPresentation make/categoryChoices regressed severely (median=\(KMPerformanceMeasure.median(samples))s, samples=\(samples))"
        )
    }
}
