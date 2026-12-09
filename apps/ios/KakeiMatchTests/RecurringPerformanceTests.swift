import Foundation
import XCTest
@testable import KakeiMatch

final class RecurringPerformanceTests: XCTestCase {
    private struct Fixture: Sendable {
        let accounts: [KMAccount]
        let categories: [KMCategory]
        let transactions: [KMTransaction]
        let schedules: [KMRecurringTransaction]
        let occurrences: [KMRecurringProcessedOccurrence]
        let through: KMDate
        let timestamp: Date

        static let shared = make()

        private static func make() -> Fixture {
            let timestamp = Date(timeIntervalSince1970: 1_790_000_000)
            // runRecurringApplyingChanges は today = min(through, KMDate(instant: timestamp)) を使うため、
            // 全タイムゾーンで today == through に確定するよう timestamp より前の基準日を置く。
            let through = KMDate(rawValue: "2026-09-15")

            let accounts = [
                KMAccount(id: "acc-bank", name: "メイン銀行", accountType: .bank),
                KMAccount(id: "acc-card", name: "クレジットカード", accountType: .creditCard),
            ]
            let categories = [
                KMCategory(id: "cat-fixed", name: "固定費"),
                KMCategory(id: "cat-sub", name: "サブスク"),
                KMCategory(id: "cat-income", name: "給与", isIncome: true, groupName: "収入"),
            ]

            var schedules: [KMRecurringTransaction] = []
            schedules.reserveCapacity(100)
            var occurrences: [KMRecurringProcessedOccurrence] = []
            occurrences.reserveCapacity(2_100)
            let frequencies: [KMRecurringTransaction.Frequency] = [.monthly, .weekly, .yearly]
            for index in 0..<100 {
                let frequency = frequencies[index % frequencies.count]
                let isIncome = index % 10 == 0
                let startYear = 2020 + (index % 5)
                let startMonth = 1 + (index % 12)
                // KMDate(rawValue:) は暦日検証で precondition するため全月で安全な 1...28 日に収める。
                let startDay = 1 + (index % 28)
                let scheduleId = String(format: "rec-%03d", index)
                let name = "定期取引\(index)"
                let kind: KMRecurringTransaction.Kind = isIncome ? .income : .expense
                let amountYen = 1_000 + (index * 250)
                let categoryId = isIncome ? "cat-income" : (index % 2 == 0 ? "cat-fixed" : "cat-sub")
                let accountId = accounts[index % accounts.count].id
                let startDate = KMDate(rawValue: String(format: "%04d-%02d-%02d", startYear, startMonth, startDay))
                let input = KMRecurringScheduleInput(
                    name: name,
                    kind: kind,
                    amountYen: amountYen,
                    categoryId: categoryId,
                    accountId: accountId,
                    frequency: frequency,
                    startDate: startDate,
                    postsTransaction: true
                )
                // runRecurringApplyingChanges は nextDate を nextOccurrence(onOrAfter: today) と突き合わせて
                // 差分があれば更新するため、当日処理済み状態と一致する nextDate を設定して no-op 条件を保つ。
                let nextDate = KMRecurringScheduleService.nextOccurrence(input: input, onOrAfter: through)
                if nextDate == through {
                    // 当日到来分があるスケジュールは処理済み履歴を先頭へ入れ、prefix(1_500) でも no-op を維持する。
                    occurrences.append(
                        KMRecurringProcessedOccurrence(
                            scheduleId: scheduleId,
                            date: through,
                            importedId: KMRecurringScheduleService.importedId(scheduleId: scheduleId, date: through),
                            processedAt: timestamp
                        )
                    )
                }
                schedules.append(
                    KMRecurringTransaction(
                        id: scheduleId,
                        name: name,
                        kind: kind,
                        amountYen: amountYen,
                        categoryId: categoryId,
                        accountId: accountId,
                        frequency: frequency,
                        startDate: startDate,
                        postsTransaction: true,
                        nextDate: nextDate,
                        completed: false,
                        editable: true
                    )
                )
            }

            var transactions: [KMTransaction] = []
            transactions.reserveCapacity(4_000)

            for index in 0..<4_000 {
                let year = 2022 + (index % 5)
                let month = 1 + (index % 12)
                let day = 1 + (index % 28)
                let date = KMDate(rawValue: String(format: "%04d-%02d-%02d", year, month, day))
                let scheduleId = schedules[index % schedules.count].id
                let importedId = index < 2_000
                    ? KMRecurringScheduleService.importedId(scheduleId: scheduleId, date: date)
                    : nil

                transactions.append(
                    KMTransaction(
                        id: String(format: "tx-%04d", index),
                        date: date,
                        amountYen: -(500 + (index % 9_000)),
                        kind: .expense,
                        payeeName: "履歴店舗\(index % 40)",
                        categoryName: "固定費",
                        accountId: accounts[index % accounts.count].id,
                        categoryId: "cat-fixed",
                        importedId: importedId
                    )
                )

                if let importedId {
                    occurrences.append(
                        KMRecurringProcessedOccurrence(
                            scheduleId: scheduleId,
                            date: date,
                            importedId: importedId,
                            processedAt: timestamp
                        )
                    )
                }
            }

            return Fixture(
                accounts: accounts,
                categories: categories,
                transactions: transactions,
                schedules: schedules,
                occurrences: occurrences,
                through: through,
                timestamp: timestamp
            )
        }
    }

    func testRecurringInMemoryNoOpScanPerformance() {
        let fixture = Fixture.shared
        let store = MainActor.assumeIsolated {
            let memory = KMInMemoryStore(
                transactions: fixture.transactions,
                accounts: fixture.accounts,
                categories: fixture.categories
            )
            memory.recurringValues = fixture.schedules
            memory.serviceState.occurrences = fixture.occurrences
            return memory
        }

        let clock = ContinuousClock()
        var samples: [Double] = []
        var changedAny = false

        measure(metrics: [XCTClockMetric()], options: KMPerformanceMeasure.options()) {
            let elapsed = clock.measure {
                let changed: Bool? = self.runOnMainActor {
                    try await store.runRecurringApplyingChanges(
                        through: fixture.through,
                        at: fixture.timestamp
                    )
                }
                if changed == true {
                    changedAny = true
                }
            }
            samples.append(KMPerformanceMeasure.seconds(from: elapsed))
        }

        XCTAssertFalse(changedAny)
        // 閾値 1.5s の根拠:
        // importedIds と auditedBySchedule の事前構築により 100 定期×4,000 取引×2,000 履歴の
        // 到来 0 件スキャンは O(T + O + S) で通常数 ms で完了する。
        // スケジュールごとの全件再走査 O(S * (T + O)) への退行だけを検知する。
        XCTAssertLessThan(
            KMPerformanceMeasure.median(samples),
            1.5,
            "Recurring in-memory scan regressed severely (median=\(KMPerformanceMeasure.median(samples))s, samples=\(samples))"
        )
    }

    func testRecurringSQLiteNoOpWriteSkipPerformance() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("km-perf-recurring-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let fixture = Fixture.shared
        let (store, dbURL, initialRevision) = try MainActor.assumeIsolated {
            let store = try KMSQLiteStore(directory: directory)
            let memory = KMInMemoryStore(
                transactions: Array(fixture.transactions.prefix(3_000)),
                accounts: fixture.accounts,
                categories: fixture.categories
            )
            memory.recurringValues = Array(fixture.schedules.prefix(80))
            memory.serviceState.occurrences = Array(fixture.occurrences.prefix(1_500))
            let dbURL = directory
                .appendingPathComponent(try store.profile().current.uuidString)
                .appendingPathComponent("household.sqlite")
            let database = try KMStoreDatabase(url: dbURL)
            try database.save(memory)
            return (store, dbURL, try database.revision())
        }

        // 初回実行でスナップショットキャッシュを温め、起動ごとの no-op 再実行コストを計測する。
        runOnMainActor {
            try await store.runRecurring(through: fixture.through, at: fixture.timestamp)
        }

        let clock = ContinuousClock()
        var samples: [Double] = []

        measure(metrics: [XCTClockMetric()], options: KMPerformanceMeasure.options()) {
            let elapsed = clock.measure {
                self.runOnMainActor {
                    try await store.runRecurring(through: fixture.through, at: fixture.timestamp)
                }
            }
            samples.append(KMPerformanceMeasure.seconds(from: elapsed))
        }

        let finalRevision = try MainActor.assumeIsolated {
            try KMStoreDatabase(url: dbURL).revision()
        }
        XCTAssertEqual(finalRevision, initialRevision)
        // 閾値 2.0s の根拠:
        // no-op 時に SQLite の全件再書込（22 コレクション JSON 再エンコード＋DELETE/INSERT）を省略するため
        // 通常数 ms〜数十 ms で完了する。no-op 書込スキップが壊れた場合の桁違いの悪化のみを検知する。
        XCTAssertLessThan(
            KMPerformanceMeasure.median(samples),
            2.0,
            "Recurring SQLite no-op run regressed severely (median=\(KMPerformanceMeasure.median(samples))s, samples=\(samples))"
        )
    }
}
