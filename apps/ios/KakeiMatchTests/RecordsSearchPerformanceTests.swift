import Foundation
import XCTest
@testable import KakeiMatch

final class RecordsSearchPerformanceTests: XCTestCase {
    private struct Fixture: Sendable {
        let transactions: [KMTransaction]
        let accounts: [KMAccount]
        let categories: [KMCategory]
        let receipts: [KMReceipt]
        let accountsById: [String: KMAccount]
        let referenceDate: Date

        static let shared = make(transactionCount: 4_000, receiptCount: 200)

        private static func make(transactionCount: Int, receiptCount: Int) -> Fixture {
            var rng = KMPerformanceSplitMix64(seed: 0x0000_0610_2026_1209)
            let referenceDate = Date(timeIntervalSince1970: 1_790_000_000)

            let accounts: [KMAccount] = [
                KMAccount(id: "acc-cash", name: "現金", accountType: .cash),
                KMAccount(id: "acc-bank-main", name: "メイン銀行", accountType: .bank),
                KMAccount(id: "acc-bank-sub", name: "貯蓄銀行", accountType: .bank),
                KMAccount(id: "acc-card-smbc", name: "三井住友カード", accountType: .creditCard),
                KMAccount(id: "acc-card-rakuten", name: "楽天カード", accountType: .creditCard),
                KMAccount(id: "acc-card-aeon", name: "イオンカード", accountType: .creditCard),
                KMAccount(id: "acc-paypay", name: "PayPay残高", accountType: .other),
                KMAccount(id: "acc-ic", name: "交通系IC", accountType: .other),
            ]
            let accountsById = Dictionary(accounts.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })

            let expenseCategories: [KMCategory] = [
                KMCategory(id: "cat-food", name: "食費"),
                KMCategory(id: "cat-daily", name: "日用品"),
                KMCategory(id: "cat-transport", name: "交通費"),
                KMCategory(id: "cat-dining", name: "外食"),
                KMCategory(id: "cat-cafe", name: "カフェ"),
                KMCategory(id: "cat-util", name: "水道光熱費"),
                KMCategory(id: "cat-comm", name: "通信費"),
                KMCategory(id: "cat-medical", name: "医療費"),
                KMCategory(id: "cat-fun", name: "趣味・娯楽"),
                KMCategory(id: "cat-clothes", name: "衣服"),
            ]
            let incomeCategories: [KMCategory] = [
                KMCategory(id: "cat-salary", name: "給与", isIncome: true, groupName: "収入"),
                KMCategory(id: "cat-bonus", name: "賞与・副収入", isIncome: true, groupName: "収入"),
            ]
            let categories = expenseCategories + incomeCategories

            // 全角・半角カタカナを混在させ、検索時の NFKC 正規化経路を実測対象に含める。
            let payees = [
                "スーパーみどり 本店",
                "ｽｰﾊﾟｰみどり 駅前店",
                "ドラッグストア青葉",
                "ベーカリーあお",
                "ｶﾌｪ・ﾗﾃ 中央店",
                "コンビニ中央24",
                "ＪＲ東日本 モバイルSuica",
                "電気ガスサービス",
                "クリニックさくら",
                "書店ブックモール",
                "ホームセンター北口",
                "レストラン太陽",
            ]
            let memos = [
                "週次のまとめ買い",
                "日用品と洗剤を補充",
                "ランチミーティング",
                "通勤定期チャージ",
                "特売 ｾｰﾙ品あり",
                "家族の夕食",
                "光熱費引き落とし",
                "ポイント利用",
                "",
            ]
            let receiptItemNames = [
                "特選牛乳 1000ml",
                "食パン6枚切",
                "有機バナナ",
                "ﾌﾞﾚﾝﾄﾞｺｰﾋｰ豆",
                "キッチンペーパー",
                "鶏むね肉パック",
            ]

            var transactions: [KMTransaction] = []
            transactions.reserveCapacity(transactionCount)
            var receipts: [KMReceipt] = []
            receipts.reserveCapacity(receiptCount)

            var index = 0
            while transactions.count < transactionCount {
                let year = 2024 + Int(rng.next() % 3)
                let month = 1 + Int(rng.next() % 12)
                // KMDate(rawValue:) は暦日検証で precondition するため全月で有効な 1...28 日に固定する。
                let day = 1 + Int(rng.next() % 28)
                let date = KMDate(rawValue: String(format: "%04d-%02d-%02d", year, month, day))
                let txId = String(format: "tx-%05d", index)
                let role = Int(rng.next() % 100)

                if role < 8, transactions.count + 1 < transactionCount {
                    let srcIdx = Int(rng.next() % UInt64(accounts.count))
                    let dstIdx = (srcIdx + 1 + Int(rng.next() % UInt64(accounts.count - 1))) % accounts.count
                    let amount = (1 + Int(rng.next() % 50)) * 1_000
                    let peerId = String(format: "tx-%05d-in", index)
                    let memo = memos[Int(rng.next() % UInt64(memos.count))]

                    transactions.append(
                        KMTransaction(
                            id: txId,
                            date: date,
                            amountYen: -amount,
                            kind: .transfer,
                            accountId: accounts[srcIdx].id,
                            memo: memo.isEmpty ? nil : memo,
                            transferAccountId: accounts[dstIdx].id,
                            transferId: peerId
                        )
                    )
                    transactions.append(
                        KMTransaction(
                            id: peerId,
                            date: date,
                            amountYen: amount,
                            kind: .transfer,
                            accountId: accounts[dstIdx].id,
                            memo: memo.isEmpty ? nil : memo,
                            transferAccountId: accounts[srcIdx].id,
                            transferId: txId
                        )
                    )
                } else if role < 15 {
                    let cat = incomeCategories[Int(rng.next() % UInt64(incomeCategories.count))]
                    let acc = accounts[Int(rng.next() % 3)]
                    let amount = (50 + Int(rng.next() % 250)) * 1_000
                    transactions.append(
                        KMTransaction(
                            id: txId,
                            date: date,
                            amountYen: amount,
                            kind: .income,
                            payeeName: cat.id == "cat-salary" ? "株式会社サンプル" : "副業クライアント",
                            categoryName: cat.name,
                            accountId: acc.id,
                            categoryId: cat.id,
                            memo: "月次振込"
                        )
                    )
                } else {
                    let cat = expenseCategories[Int(rng.next() % UInt64(expenseCategories.count))]
                    let acc = accounts[Int(rng.next() % UInt64(accounts.count))]
                    let payee = payees[Int(rng.next() % UInt64(payees.count))]
                    let memo = memos[Int(rng.next() % UInt64(memos.count))]
                    let amount = 100 + Int(rng.next() % 12_000)
                    let isSplit = (index % 20 == 0)

                    let splits: [KMTransactionSplit]? = isSplit ? [
                        KMTransactionSplit(
                            id: "\(txId)-s1",
                            categoryId: cat.id,
                            amountYen: -(amount / 2),
                            memo: "分割前半",
                            payeeName: payee
                        ),
                        KMTransactionSplit(
                            id: "\(txId)-s2",
                            categoryId: expenseCategories[(index + 1) % expenseCategories.count].id,
                            amountYen: -(amount - amount / 2),
                            memo: "分割後半 日用品",
                            payeeName: payee
                        ),
                    ] : nil

                    transactions.append(
                        KMTransaction(
                            id: txId,
                            date: date,
                            amountYen: -amount,
                            kind: .expense,
                            payeeName: payee,
                            categoryName: cat.name,
                            accountId: acc.id,
                            categoryId: cat.id,
                            memo: memo.isEmpty ? nil : memo,
                            isSplit: isSplit ? true : nil,
                            splits: splits
                        )
                    )

                    if receipts.count < receiptCount, index % 15 == 0 {
                        let itemA = receiptItemNames[Int(rng.next() % UInt64(receiptItemNames.count))]
                        let itemB = receiptItemNames[Int(rng.next() % UInt64(receiptItemNames.count))]
                        let confirmed = KMConfirmedReceipt(
                            merchant: payee,
                            purchasedDate: date,
                            purchasedTime: nil,
                            totalAmountYen: amount,
                            categoryId: cat.id,
                            accountId: acc.id,
                            excludedFromSpending: nil,
                            memo: nil,
                            taxAmountYen: nil,
                            items: [
                                KMReceiptItem(id: "\(txId)-i1", name: itemA, amountYen: amount / 2, quantity: nil, unitPriceYen: nil, categoryId: nil, taxRatePercent: nil),
                                KMReceiptItem(id: "\(txId)-i2", name: itemB, amountYen: amount - amount / 2, quantity: nil, unitPriceYen: nil, categoryId: nil, taxRatePercent: nil),
                            ],
                            adjustments: nil,
                            taxes: nil
                        )
                        receipts.append(
                            KMReceipt(
                                id: "receipt-\(receipts.count)",
                                createdAt: referenceDate,
                                updatedAt: referenceDate,
                                image: nil,
                                extraction: nil,
                                aiFlowId: nil,
                                itemCategories: nil,
                                reviewedWarnings: nil,
                                classificationAttempt: nil,
                                aiSuggestion: KMReceipt.AISuggestion(
                                    categoryId: nil,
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
                                    actualTransactionId: txId,
                                    lastError: nil
                                )
                            )
                        )
                    }
                }
                index += 1
            }

            return Fixture(
                transactions: transactions,
                accounts: accounts,
                categories: categories,
                receipts: receipts,
                accountsById: accountsById,
                referenceDate: referenceDate
            )
        }
    }

    func testCompoundFilterSearchPerformance() {
        let fixture = Fixture.shared
        let store = MainActor.assumeIsolated {
            KMInMemoryStore(
                transactions: fixture.transactions,
                accounts: fixture.accounts,
                categories: fixture.categories,
                receipts: fixture.receipts
            )
        }
        let query = KMTransactionQuery(
            kind: .expense,
            startDate: KMDate(rawValue: "2024-01-01"),
            endDate: KMDate(rawValue: "2026-12-31"),
            accountId: "acc-card-smbc",
            categoryId: "cat-food",
            keyword: "スーパー",
            minAmountYen: 1_000,
            maxAmountYen: 10_000,
            limit: nil
        )

        let clock = ContinuousClock()
        var samples: [Double] = []
        var lastCount = 0

        measure(metrics: [XCTClockMetric()], options: KMPerformanceMeasure.options()) {
            let elapsed = clock.measure {
                let count: Int? = self.runOnMainActor {
                    let rows = try await store.transactions(matching: query)
                    return rows.count
                }
                if let count {
                    lastCount = count
                }
            }
            samples.append(KMPerformanceMeasure.seconds(from: elapsed))
        }

        XCTAssertGreaterThan(lastCount, 0)
        // 閾値 1.5s の根拠:
        // 4,000 件の複合絞り込みはフィルタ先行化と述語評価順により通常数 ms〜数十 ms で完了する。
        // CI（Debug ビルド・共有ランナー）の揺らぎで誤検知せず、全件ソートや全件 NFKC への退行など
        // 桁が変わる悪化だけを検知するため緩い上限を置く。
        XCTAssertLessThan(
            KMPerformanceMeasure.median(samples),
            1.5,
            "Compound search regressed severely (median=\(KMPerformanceMeasure.median(samples))s, samples=\(samples))"
        )
    }

    func testKeywordOnlyAllHistorySearchWithReceiptsPerformance() {
        let fixture = Fixture.shared
        let store = MainActor.assumeIsolated {
            KMInMemoryStore(
                transactions: fixture.transactions,
                accounts: fixture.accounts,
                categories: fixture.categories,
                receipts: fixture.receipts
            )
        }
        let query = KMTransactionQuery(keyword: "ﾌﾞﾚﾝﾄﾞｺｰﾋｰ", limit: nil)

        let clock = ContinuousClock()
        var samples: [Double] = []
        var lastCount = 0

        measure(metrics: [XCTClockMetric()], options: KMPerformanceMeasure.options()) {
            let elapsed = clock.measure {
                let count: Int? = self.runOnMainActor {
                    let rows = try await store.transactions(matching: query)
                    return rows.count
                }
                if let count {
                    lastCount = count
                }
            }
            samples.append(KMPerformanceMeasure.seconds(from: elapsed))
        }

        XCTAssertGreaterThan(lastCount, 0)
        // 閾値 2.5s の根拠:
        // 他条件なしの全履歴検索は 4,000 件すべてで NFKC 正規化が走る最重経路だが、レシート辞書化により O(N + R) で終わる。
        // 行ごとのレシート線形探索 O(N * R) への退行のみを確実に検知できる水準に設定する。
        XCTAssertLessThan(
            KMPerformanceMeasure.median(samples),
            2.5,
            "Keyword-only search regressed severely (median=\(KMPerformanceMeasure.median(samples))s, samples=\(samples))"
        )
    }

    func testRecordsModelUnfilteredSearchSortAndTotalPerformance() {
        let fixture = Fixture.shared
        let store = MainActor.assumeIsolated {
            KMInMemoryStore(
                transactions: fixture.transactions,
                accounts: fixture.accounts,
                categories: fixture.categories,
                receipts: fixture.receipts
            )
        }
        let repositories = MainActor.assumeIsolated {
            KMRepositories(inMemory: store, referenceDate: fixture.referenceDate)
        }
        let model = MainActor.assumeIsolated {
            KMRecordsModel(searchDebounce: .zero)
        }

        runOnMainActor {
            await model.configure(repositories)
            await model.showSearch()
        }

        let clock = ContinuousClock()
        var samples: [Double] = []
        var rowCount = 0

        measure(metrics: [XCTClockMetric()], options: KMPerformanceMeasure.options()) {
            let elapsed = clock.measure {
                let count: Int? = self.runOnMainActor {
                    await model.performSearch(clear: true)
                    return model.searchRows.count
                }
                if let count {
                    rowCount = count
                }
            }
            samples.append(KMPerformanceMeasure.seconds(from: elapsed))
        }

        XCTAssertGreaterThan(rowCount, 3_500)
        // 閾値 2.0s の根拠:
        // 振替の片側を除く約 3,800 件のソートと合計算出を通常数十 ms で完了するため、
        // 不要な再読込や O(N^2) 処理の混入など桁違いの悪化のみを検知する。
        XCTAssertLessThan(
            KMPerformanceMeasure.median(samples),
            2.0,
            "RecordsModel unfiltered search regressed severely (median=\(KMPerformanceMeasure.median(samples))s, samples=\(samples))"
        )
    }

    func testSearchSummaryMappingWithAccountsDictionaryPerformance() {
        let fixture = Fixture.shared
        let rows = fixture.transactions
        let accountsById = fixture.accountsById

        let clock = ContinuousClock()
        var samples: [Double] = []
        var mappedCount = 0

        measure(metrics: [XCTClockMetric()], options: KMPerformanceMeasure.options()) {
            let elapsed = clock.measure {
                let summaries = rows.map { row in
                    KMRecordsPresentation.summary(row, accountsById: accountsById, receipt: nil, search: true)
                }
                mappedCount = summaries.count
            }
            samples.append(KMPerformanceMeasure.seconds(from: elapsed))
        }

        XCTAssertEqual(mappedCount, rows.count)
        // 閾値 1.0s の根拠:
        // accountsById による O(1) 解決の同期変換は 4,000 件でも通常数 ms で完了する。
        // 行ごとの口座線形探索や重いフォーマッタ生成の混入など桁違いの悪化のみを検知する。
        XCTAssertLessThan(
            KMPerformanceMeasure.median(samples),
            1.0,
            "Search summary mapping regressed severely (median=\(KMPerformanceMeasure.median(samples))s, samples=\(samples))"
        )
    }
}
