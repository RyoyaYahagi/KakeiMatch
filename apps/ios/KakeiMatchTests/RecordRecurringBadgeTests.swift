import Foundation
import Testing
@testable import KakeiMatch

struct RecordRecurringBadgeTests {
    @Test func recurringRecordShowsTextLabelInNoteAndAccessibility() {
        let row = KMRecordSummary(kind: .expense, amountYen: -50_000, date: "2026-10-01", categoryName: "住居", isRecurring: true)
        #expect(row.note.contains("定期"))
        #expect(row.accessibilityLabel.contains("定期"))
        let plain = KMRecordSummary(kind: .expense, amountYen: -50_000, date: "2026-10-01", categoryName: "住居")
        #expect(!plain.note.contains("定期"))
    }

    @Test func summaryMarksOnlyScheduleGeneratedTransactions() {
        let generated = KMTransaction(id: "t1", date: KMDate(rawValue: "2026-10-01"), amountYen: -50_000, kind: .expense,
                                      accountId: "a",
                                      importedId: KMRecurringScheduleService.importedId(scheduleId: "s1", date: KMDate(rawValue: "2026-10-01")))
        let manual = KMTransaction(id: "t2", date: KMDate(rawValue: "2026-10-02"), amountYen: -300, kind: .expense,
                                   accountId: "a", importedId: "manual:t2")
        #expect(KMRecordsPresentation.summary(generated, accounts: [], receipt: nil).isRecurring)
        #expect(!KMRecordsPresentation.summary(manual, accounts: [], receipt: nil).isRecurring)
    }
}
