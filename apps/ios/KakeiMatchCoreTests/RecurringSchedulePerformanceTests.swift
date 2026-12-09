import Foundation
import XCTest
@testable import KakeiMatchCore

final class RecurringSchedulePerformanceTests: XCTestCase {
    private struct Fixture: Sendable {
        let inputs: [KMRecurringScheduleInput]
        let anchorDate: KMDate
        let lowerBound: KMDate
        let through: KMDate
        let futureNextDate: KMDate

        static let shared = make()

        private static func make() -> Fixture {
            let anchorDate = KMDate(rawValue: "2026-10-15")
            let lowerBound = KMDate(rawValue: "2026-09-15")
            let through = KMDate(rawValue: "2026-10-15")
            let futureNextDate = KMDate(rawValue: "2026-11-01")

            var inputs: [KMRecurringScheduleInput] = []
            inputs.reserveCapacity(600)
            for index in 0..<600 {
                let frequency: KMRecurringTransaction.Frequency
                let startDate: KMDate
                switch index % 3 {
                case 0:
                    // 長期過去起算の週次を混ぜ、O(D) 全件列挙から O(1) 直接算出への改善効果を捉える。
                    frequency = .weekly
                    let year = 1920 + (index % 90)
                    let month = 1 + (index % 12)
                    let day = 1 + (index % 28)
                    startDate = KMDate(rawValue: String(format: "%04d-%02d-%02d", year, month, day))
                case 1:
                    // 31 日起算など月末スキップ境界を含める。
                    frequency = .monthly
                    let year = 1980 + (index % 40)
                    let month = (index % 2 == 0) ? 1 : 3
                    let day = (index % 4 == 0) ? 31 : 28
                    startDate = KMDate(rawValue: String(format: "%04d-%02d-%02d", year, month, day))
                default:
                    // うるう日（2/29）を含め、年次の直接算出パスを検証する。
                    frequency = .yearly
                    let year = 1960 + ((index % 15) * 4)
                    startDate = KMDate(rawValue: String(format: "%04d-02-29", year))
                }

                inputs.append(
                    KMRecurringScheduleInput(
                        name: "定期ルール\(index)",
                        kind: index % 10 == 0 ? .income : .expense,
                        amountYen: 1_000 + index * 100,
                        categoryId: "cat-fixed",
                        accountId: "acc-bank",
                        frequency: frequency,
                        startDate: startDate,
                        postsTransaction: true
                    )
                )
            }

            return Fixture(
                inputs: inputs,
                anchorDate: anchorDate,
                lowerBound: lowerBound,
                through: through,
                futureNextDate: futureNextDate
            )
        }
    }

    private func makeOptions(iterations: Int = 5) -> XCTMeasureOptions {
        let options = XCTMeasureOptions()
        options.iterationCount = iterations
        return options
    }

    private func seconds(from duration: Duration) -> Double {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) * 1e-18
    }

    private func median(_ samples: [Double]) -> Double {
        let sorted = samples.sorted()
        precondition(!sorted.isEmpty)
        let mid = sorted.count / 2
        if sorted.count.isMultiple(of: 2) {
            return (sorted[mid - 1] + sorted[mid]) / 2.0
        }
        return sorted[mid]
    }

    func testNextOccurrenceDirectCalculationPerformance() {
        let fixture = Fixture.shared
        let clock = ContinuousClock()
        var samples: [Double] = []
        var computedCount = 0

        measure(metrics: [XCTClockMetric()], options: makeOptions()) {
            let elapsed = clock.measure {
                var count = 0
                for input in fixture.inputs {
                    if KMRecurringScheduleService.nextOccurrence(input: input, onOrAfter: fixture.anchorDate) != nil {
                        count += 1
                    }
                    if KMEntryPresentation.nextOccurrence(after: fixture.anchorDate, frequency: input.frequency) != nil {
                        count += 1
                    }
                }
                computedCount = count
            }
            samples.append(seconds(from: elapsed))
        }

        XCTAssertEqual(computedCount, fixture.inputs.count * 2)
        // 閾値 1.0s の根拠:
        // O(1) 直接算出と utcCalendar 共有化により 600 ルール×2 経路でも通常数 ms で完了する。
        // startDate からの全件列挙 O(D) や反復ごとの Calendar 生成へ退行した桁違いの悪化のみを検知する。
        XCTAssertLessThan(
            median(samples),
            1.0,
            "Recurring nextOccurrence calculation regressed severely (median=\(median(samples))s, samples=\(samples))"
        )
    }

    func testAutomaticOccurrencesAndLowerBoundScanPerformance() {
        let fixture = Fixture.shared
        let clock = ContinuousClock()
        var samples: [Double] = []
        var totalDates = 0

        measure(metrics: [XCTClockMetric()], options: makeOptions()) {
            let elapsed = clock.measure {
                var count = 0
                for (index, input) in fixture.inputs.enumerated() {
                    let nextDate = index.isMultiple(of: 2) ? fixture.futureNextDate : fixture.lowerBound
                    let due = KMRecurringScheduleService.automaticOccurrences(
                        input: input,
                        scheduleId: "rec-\(index)",
                        through: fixture.through,
                        nextDate: nextDate
                    )
                    count += due.count
                    let window = KMRecurringScheduleService.occurrenceDates(
                        input: input,
                        from: fixture.lowerBound,
                        through: fixture.through
                    )
                    count += window.count
                }
                totalDates = count
            }
            samples.append(seconds(from: elapsed))
        }

        XCTAssertGreaterThan(totalDates, 0)
        // 閾値 1.5s の根拠:
        // 下限ジャンプと未到来早期リターンにより 600 件の長期ルールでも直近 1 か月分しか走査せず数 ms で終わる。
        // startDate からの全期間列挙へ戻った桁違いの悪化のみを検知する。
        XCTAssertLessThan(
            median(samples),
            1.5,
            "Recurring automaticOccurrences/lowerBound scan regressed severely (median=\(median(samples))s, samples=\(samples))"
        )
    }
}
