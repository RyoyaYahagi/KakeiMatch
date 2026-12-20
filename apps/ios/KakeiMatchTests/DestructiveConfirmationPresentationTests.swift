import Foundation
import Testing
@testable import KakeiMatch

/// P0-5 / P0-6: 確認ダイアログが「何がいくつ消えるか」を正しく本人へ示すための文面。
struct DestructiveConfirmationPresentationTests {
    private func transaction(_ id: String) -> KMTransaction {
        KMTransaction(id: id, date: KMDate(rawValue: "2026-10-01"), amountYen: -1_700, kind: .expense,
            payeeName: "合成予定", accountId: "cash", categoryId: "food")
    }

    private func generation(_ statuses: [(String, KMRecurringGeneration.Status)]) -> KMRecurringGeneration {
        let input = KMRecurringScheduleInput(name: "合成予定", kind: .expense, amountYen: 1_700, categoryId: "food", accountId: "cash",
            frequency: .monthly, startDate: KMDate(rawValue: "2026-07-01"), postsTransaction: true)
        let occurrences = statuses.map {
            KMRecurringGeneration.Occurrence(date: KMDate(rawValue: $0.0), transaction: transaction($0.0), status: $0.1)
        }
        return KMRecurringGeneration(id: "generation", scheduleId: "schedule", input: input,
            occurrences: occurrences, createdAt: Date(timeIntervalSince1970: 0), undoneAt: nil)
    }

    @Test func undoMessageCountsOnlyOccurrencesStillCreated() {
        let mixed = generation([("2026-07-01", .deleted), ("2026-08-01", .created), ("2026-09-01", .retained), ("2026-10-01", .created)])
        #expect(KMRecurringPresentation.undoConfirmationMessage(mixed)
            == "2026-08-01〜2026-10-01の2件（合計¥3,400）を削除します。編集済みの取引は残ります。")
    }

    @Test func undoMessageShowsWholeGenerationTotal() {
        let all = generation([("2026-08-01", .created), ("2026-09-01", .created), ("2026-10-01", .created)])
        #expect(KMRecurringPresentation.undoConfirmationMessage(all)
            == "2026-08-01〜2026-10-01の3件（合計¥5,100）を削除します。編集済みの取引は残ります。")
    }

    @Test func undoMessageIsEmptyWhenNothingRemains() {
        let none = generation([("2026-08-01", .deleted), ("2026-09-01", .retained)])
        #expect(KMRecurringPresentation.undoConfirmationMessage(none).isEmpty)
        #expect(KMRecurringPresentation.undoLabel(none) == nil)
    }

    @Test func budgetResetConfirmationNamesWhatIsDeletedPerMode() throws {
        let month = try KMYearMonth("2026-10")
        let defaults = KMBudgetPresentation.resetConfirmation(mode: .default, month: month)
        #expect(defaults.title == "予算を未設定に戻しますか？")
        #expect(defaults.confirmLabel == "未設定に戻す")
        #expect(defaults.message.contains("基本予算"))
        #expect(defaults.message.contains("月ごとに変更した予算は残ります"))

        let monthly = KMBudgetPresentation.resetConfirmation(mode: .monthly, month: month)
        #expect(monthly.title == "基本予算に戻しますか？")
        #expect(monthly.confirmLabel == "基本予算に戻す")
        #expect(monthly.message.contains("2026年10月だけ変更した予算"))
    }
}
