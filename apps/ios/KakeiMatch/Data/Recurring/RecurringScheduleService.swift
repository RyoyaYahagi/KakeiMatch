import Foundation

struct KMRecurringCatchUpPlan: Equatable, Sendable {
    var dates: [KMDate]
    var startDate: KMDate? { dates.first }
    var endDate: KMDate? { dates.last }
    /// Catch-up totals mirror TS BigInt and may exceed Number's safe-integer range.
    var totalAmountYen: Decimal
}

/// Outcome of the automatic due-date run. Failures are returned instead of swallowed so a broken
/// schedule (closed account, hidden category) cannot stop generating without the user noticing.
struct KMRecurringRunResult: Equatable, Sendable {
    struct Failure: Equatable, Sendable {
        var scheduleId: String
        var name: String
        var message: String
    }
    var changed = false
    var failures: [Failure] = []
}

/// Calendar-date recurrence and catch-up planning. Persistence, locking, and
/// native ledger writes remain the caller's responsibility.
enum KMRecurringScheduleService {
    static let maximumBatchOccurrences = 5_000

    static func occurrenceDates(input: KMRecurringScheduleInput, through: KMDate) -> [KMDate] {
        occurrenceDates(input: input, from: nil, through: through)
    }

    static func occurrenceDates(input: KMRecurringScheduleInput, from lowerBound: KMDate?, through: KMDate) -> [KMDate] {
        let start = input.startDate
        let effectiveStart = lowerBound.map { max(start, $0) } ?? start
        guard effectiveStart <= through else { return [] }
        let (year, month, day) = dateParts(start)
        let (lowerYear, lowerMonth, _) = dateParts(effectiveStart)
        switch input.frequency {
        case .weekly:
            guard let startInstant = utcDate(year: year, month: month, day: day) else { return [] }
            var dayOffset = 0
            if effectiveStart > start {
                guard let diff = dayDifference(from: start, to: effectiveStart), diff >= 0 else { return [] }
                let (steps, overflow) = ((diff + 6) / 7).multipliedReportingOverflow(by: 7)
                guard !overflow else { return [] }
                dayOffset = steps
            }
            var dates: [KMDate] = []
            while true {
                let (offset, overflow) = dayOffset.addingReportingOverflow(7)
                guard !overflow, let candidate = shifting(startInstant, days: dayOffset), candidate <= through else { break }
                if candidate >= effectiveStart { dates.append(candidate) }
                dayOffset = offset
            }
            return dates
        case .monthly:
            var dates: [KMDate] = []
            let startAbsolute = year * 12 + month - 1
            let lowerAbsolute = lowerYear * 12 + lowerMonth - 1
            var monthOffset = max(0, lowerAbsolute - startAbsolute)
            while true {
                let absolute = startAbsolute + monthOffset
                guard absolute >= 12, absolute < 120_000 else { break }
                let currentYear = absolute / 12, currentMonth = absolute % 12 + 1
                if day <= daysInMonth(year: currentYear, month: currentMonth),
                   let candidate = try? KMDate(String(format: "%04d-%02d-%02d", currentYear, currentMonth, day)) {
                    if candidate > through { break }
                    if candidate >= effectiveStart { dates.append(candidate) }
                }
                monthOffset += 1
            }
            return dates
        case .yearly:
            var dates: [KMDate] = []
            var currentYear = max(year, lowerYear)
            while currentYear <= 9999 {
                if day <= daysInMonth(year: currentYear, month: month),
                   let candidate = try? KMDate(String(format: "%04d-%02d-%02d", currentYear, month, day)) {
                    if candidate > through { break }
                    if candidate >= effectiveStart { dates.append(candidate) }
                }
                guard currentYear < 9999 else { break }
                currentYear += 1
            }
            return dates
        }
    }

    static func currentMonthDates(in plan: KMRecurringCatchUpPlan, month: KMYearMonth) -> [KMDate] {
        plan.dates.filter { $0.yearMonth == month }
    }

    static func nextOccurrence(input: KMRecurringScheduleInput, onOrAfter today: KMDate) -> KMDate? {
        let maxYear = min(today.yearMonth.year + 8, 9999)
        guard let through = try? KMDate(String(format: "%04d-12-31", maxYear)) else { return nil }
        let start = input.startDate
        let target = max(start, today)
        guard target <= through else { return nil }
        let (year, month, day) = dateParts(start)
        let (targetYear, targetMonth, _) = dateParts(target)
        switch input.frequency {
        case .weekly:
            guard let startInstant = utcDate(year: year, month: month, day: day) else { return nil }
            let dayOffset: Int
            if target > start {
                guard let diff = dayDifference(from: start, to: target), diff >= 0 else { return nil }
                let (steps, overflow) = ((diff + 6) / 7).multipliedReportingOverflow(by: 7)
                guard !overflow else { return nil }
                dayOffset = steps
            } else {
                dayOffset = 0
            }
            guard let candidate = shifting(startInstant, days: dayOffset), candidate <= through else { return nil }
            return candidate
        case .monthly:
            let startAbsolute = year * 12 + month - 1
            let targetAbsolute = targetYear * 12 + targetMonth - 1
            var absolute = max(startAbsolute, targetAbsolute)
            while absolute >= 12 && absolute < 120_000 {
                let currentYear = absolute / 12, currentMonth = absolute % 12 + 1
                if day <= daysInMonth(year: currentYear, month: currentMonth),
                   let candidate = try? KMDate(String(format: "%04d-%02d-%02d", currentYear, currentMonth, day)) {
                    if candidate > through { return nil }
                    if candidate >= target { return candidate }
                }
                absolute += 1
            }
            return nil
        case .yearly:
            var currentYear = max(year, targetYear)
            while currentYear <= 9999 {
                if day <= daysInMonth(year: currentYear, month: month),
                   let candidate = try? KMDate(String(format: "%04d-%02d-%02d", currentYear, month, day)) {
                    if candidate > through { return nil }
                    if candidate >= target { return candidate }
                }
                guard currentYear < 9999 else { break }
                currentYear += 1
            }
            return nil
        }
    }

    /// Dates already consumed by an audit, stable imported ID, or native schedule row are never recreated.
    static func missingOccurrences(input: KMRecurringScheduleInput, scheduleId: String, through: KMDate,
                                   auditedDates: Set<KMDate> = [], importedIds: Set<String> = [],
                                   nativeScheduleDates: Set<KMDate> = []) -> [KMDate] {
        occurrenceDates(input: input, through: through).filter { date in
            !auditedDates.contains(date) && !nativeScheduleDates.contains(date) &&
                !importedIds.contains(importedId(scheduleId: scheduleId, date: date))
        }
    }

    /// Actual starts a newly-created recurring schedule at the next occurrence on or after today.
    /// An overdue existing nextDate is preserved so missed scheduled runs can still be posted.
    static func automaticOccurrences(input: KMRecurringScheduleInput, scheduleId: String, through: KMDate,
                                     nextDate: KMDate?, auditedDates: Set<KMDate> = [],
                                     importedIds: Set<String> = [], nativeScheduleDates: Set<KMDate> = []) -> [KMDate] {
        let firstDate = nextDate ?? nextOccurrence(input: input, onOrAfter: through) ?? input.startDate
        guard firstDate <= through else { return [] }
        return occurrenceDates(input: input, from: firstDate, through: through).filter { date in
            !auditedDates.contains(date) && !nativeScheduleDates.contains(date) &&
                !importedIds.contains(importedId(scheduleId: scheduleId, date: date))
        }
    }

    static func validatedInput(_ input: KMRecurringScheduleInput) throws -> KMRecurringScheduleInput {
        let name = KMJSString.trim(input.name)
        guard !name.isEmpty, name.utf16.count <= 200, input.amountYen > 0, KMMonthlyBudgetSettings.validAmount(input.amountYen),
              KMMonthlyBudgetSettings.validIdentifier(input.categoryId), KMMonthlyBudgetSettings.validIdentifier(input.accountId) else {
            throw KMDataError.invalidData("名前・金額・日付・カテゴリ・口座を確認してください。")
        }
        return KMRecurringScheduleInput(name: name, kind: input.kind, amountYen: input.amountYen,
            categoryId: input.categoryId, accountId: input.accountId, frequency: input.frequency,
            startDate: input.startDate, postsTransaction: input.postsTransaction,
            excludedFromSpending: input.kind == .expense ? input.excludedFromSpending : nil)
    }

    static func validateMastersAndUniqueness(input: KMRecurringScheduleInput, editingId: String? = nil,
                                            categories: [KMCategory], accounts: [KMAccount],
                                            schedules: [KMRecurringTransaction]) throws {
        let value = try validatedInput(input)
        guard categories.contains(where: { $0.id == value.categoryId && !$0.hidden && $0.isIncome == (value.kind == .income) }) else {
            throw KMDataError.invalidData("種類に合う利用中のカテゴリを選んでください。")
        }
        guard accounts.contains(where: { $0.id == value.accountId && !$0.closed }) else {
            throw KMDataError.invalidData("利用中の口座を選んでください。")
        }
        guard !schedules.contains(where: { $0.id != editingId && KMJSString.trim($0.name) == value.name }) else {
            throw KMDataError.invalidData("同じ名前の定期登録があります。既存の定期登録を編集してください。")
        }
    }

    static func preview(input: KMRecurringScheduleInput, scheduleId: String, through: KMDate,
                        auditedDates: Set<KMDate> = [], importedIds: Set<String> = [],
                        nativeScheduleDates: Set<KMDate> = []) throws -> KMRecurringCatchUpPlan {
        let validated = try validatedInput(input)
        let dates = missingOccurrences(input: validated, scheduleId: scheduleId, through: through,
            auditedDates: auditedDates, importedIds: importedIds, nativeScheduleDates: nativeScheduleDates)
        let total = Decimal(validated.amountYen) * Decimal(dates.count)
        return KMRecurringCatchUpPlan(dates: dates, totalAmountYen: total)
    }

    /// Validates a UI-selected catch-up subset against the latest due occurrence list.
    static func selectedOccurrences(_ selected: [KMDate], input: KMRecurringScheduleInput, through: KMDate,
                                    alreadyConsumed: Set<KMDate> = []) throws -> [KMDate] {
        let validated = try validatedInput(input)
        let allowed = Set(occurrenceDates(input: validated, through: through))
        guard Set(selected).count == selected.count, selected.allSatisfy(allowed.contains) else {
            throw KMDataError.invalidData("定期登録の対象日が変わりました。画面を更新してください。")
        }
        // PWA validates against due dates first, then skips consumed dates idempotently.
        // findMissingOccurrences preserves the selected order, including chunk boundaries.
        return selected.filter { !alreadyConsumed.contains($0) }
    }

    static func importedId(scheduleId: String, date: KMDate) -> String {
        "\(importedIdPrefix)\(scheduleId):\(date.rawValue)"
    }

    static let importedIdPrefix = "kakeimatch:schedule:"

    /// 記録一覧で手入力と区別するための判定。定期登録が作った取引だけがこの接頭辞を持つ。
    static func isScheduleGenerated(importedId: String?) -> Bool {
        importedId?.hasPrefix(importedIdPrefix) == true
    }

    static func batches(_ dates: [KMDate]) -> [[KMDate]] {
        stride(from: 0, to: dates.count, by: maximumBatchOccurrences).map {
            Array(dates[$0..<min($0 + maximumBatchOccurrences, dates.count)])
        }
    }

    private static func daysInMonth(year: Int, month: Int) -> Int {
        let leap = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)
        return [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31][month - 1]
    }

    private static let utcCalendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }()

    private static func dateParts(_ date: KMDate) -> (year: Int, month: Int, day: Int) {
        let raw = date.rawValue
        return (Int(raw.prefix(4))!, Int(raw.dropFirst(5).prefix(2))!, Int(raw.suffix(2))!)
    }

    private static func utcDate(year: Int, month: Int, day: Int) -> Date? {
        var components = DateComponents()
        components.calendar = utcCalendar
        components.timeZone = utcCalendar.timeZone
        components.year = year; components.month = month; components.day = day
        return utcCalendar.date(from: components)
    }

    private static func dayDifference(from start: KMDate, to end: KMDate) -> Int? {
        let s = dateParts(start), e = dateParts(end)
        guard let startInstant = utcDate(year: s.year, month: s.month, day: s.day),
              let endInstant = utcDate(year: e.year, month: e.month, day: e.day) else { return nil }
        return utcCalendar.dateComponents([.day], from: startInstant, to: endInstant).day
    }

    private static func shifting(_ startInstant: Date, days: Int) -> KMDate? {
        guard let shifted = utcCalendar.date(byAdding: .day, value: days, to: startInstant) else { return nil }
        let result = utcCalendar.dateComponents([.year, .month, .day], from: shifted)
        guard let year = result.year, (1...9999).contains(year), let month = result.month, let day = result.day else { return nil }
        return try? KMDate(String(format: "%04d-%02d-%02d", year, month, day))
    }
}
