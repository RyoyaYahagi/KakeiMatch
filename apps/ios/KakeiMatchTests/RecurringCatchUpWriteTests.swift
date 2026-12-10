import Foundation
import Testing
@testable import KakeiMatch

@MainActor struct RecurringCatchUpWriteTests {
    private let now = ISO8601DateFormatter().date(from: "2026-10-14T03:30:00Z")!

    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func database(_ store: KMSQLiteStore) throws -> KMStoreDatabase {
        try KMStoreDatabase(url: store.directory.appendingPathComponent(try store.profile().current.uuidString)
            .appendingPathComponent("household.sqlite"))
    }

    private func repository(durable: Bool, directory: URL) throws -> KMRepositories {
        let memory = KMInMemoryStore(accounts: [
            .init(id: "bank", name: "銀行", accountType: .bank)
        ], categories: [
            .init(id: "food", name: "食費")
        ])
        guard durable else { return KMRepositories(inMemory: memory) }
        let store = try KMSQLiteStore(directory: directory)
        try database(store).save(memory)
        return KMRepositories(persistent: store)
    }

    @Test(arguments: [false, true]) func previewsAndSavesWithoutGeneratingBeforeSelectedCatchUp(durable: Bool) async throws {
        let directory = try directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let repo = try repository(durable: durable, directory: directory)
        let value = KMRecurringTransaction(id: "synthetic-schedule", name: "合成定期", kind: .expense, amountYen: 1_700,
            categoryId: "food", accountId: "bank", frequency: .monthly, startDate: KMDate(rawValue: "2026-08-01"),
            postsTransaction: true, nextDate: nil, completed: false, editable: true)
        let today = KMDate(instant: now)

        let preview = try await repo.recurring.previewRecurringCatchUp(value, through: today)
        #expect(preview.dates.map(\.rawValue) == ["2026-08-01", "2026-09-01", "2026-10-01"])
        let selected = KMRecurringScheduleService.currentMonthDates(in: preview, month: today.yearMonth)
        #expect(selected.map(\.rawValue) == ["2026-10-01"])

        try await repo.recurring.saveRecurringForCatchUp(value, at: now)
        #expect(try await repo.transactions.transactions(matching: .init(limit: nil)).isEmpty)
        #expect(try await repo.recurring.recurringTransactions().first?.nextDate == KMDate(rawValue: "2026-11-01"))

        try await repo.recurring.catchUpRecurring(id: value.id, dates: selected, through: today, at: now)
        let rows = try await repo.transactions.transactions(matching: .init(limit: nil))
        #expect(rows.map(\.date) == [KMDate(rawValue: "2026-10-01")])
        let generation = try #require(await repo.recurring.recurringGenerations(scheduleId: value.id).first)
        #expect(generation.occurrences.map(\.date) == selected)

        try await repo.recurring.undoRecurringGeneration(id: generation.id, dates: nil, at: now)
        #expect(try await repo.transactions.transactions(matching: .init(limit: nil)).isEmpty)
        let undone = try #require(await repo.recurring.recurringGenerations(scheduleId: value.id).first)
        #expect(undone.undoneAt == now)
        #expect(undone.occurrences.map(\.status) == [.deleted])
    }

    @Test(arguments: [false, true]) func currentMonthCatchUpIsNotFollowedBySkippedAutomaticOccurrences(durable: Bool) async throws {
        let directory = try directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let repo = try repository(durable: durable, directory: directory)
        let value = KMRecurringTransaction(id: "synthetic-schedule", name: "合成定期", kind: .expense, amountYen: 1_700,
            categoryId: "food", accountId: "bank", frequency: .monthly, startDate: KMDate(rawValue: "2026-08-01"),
            postsTransaction: true, nextDate: nil, completed: false, editable: true)
        let today = KMDate(instant: now)
        let preview = try await repo.recurring.previewRecurringCatchUp(value, through: today)
        let selected = KMRecurringScheduleService.currentMonthDates(in: preview, month: today.yearMonth)

        try await repo.recurring.saveRecurringForCatchUp(value, at: now)
        try await repo.recurring.catchUpRecurring(id: value.id, dates: selected, through: today, at: now)
        try await repo.recurring.runRecurring(through: today, at: now)

        let rows = try await repo.transactions.transactions(matching: .init(limit: nil))
        #expect(rows.map(\.date) == [KMDate(rawValue: "2026-10-01")])
        #expect(try await repo.recurring.recurringTransactions().first?.nextDate == KMDate(rawValue: "2026-11-01"))
    }

    @Test(arguments: [false, true]) func persistsSpendingExclusionAndCatchUpRowsInheritIt(durable: Bool) async throws {
        let directory = try directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let repo = try repository(durable: durable, directory: directory)
        let value = KMRecurringTransaction(id: "synthetic-schedule", name: "合成定期", kind: .expense, amountYen: 1_700,
            categoryId: "food", accountId: "bank", frequency: .monthly, startDate: KMDate(rawValue: "2026-08-01"),
            postsTransaction: true, nextDate: nil, completed: false, editable: true, excludedFromSpending: true)
        let today = KMDate(instant: now)

        try await repo.recurring.saveRecurringForCatchUp(value, at: now)
        let reloaded = durable ? KMRepositories(persistent: try KMSQLiteStore(directory: directory)) : repo
        let saved = try #require(await reloaded.recurring.recurringTransactions().first)
        #expect(saved.excludedFromSpending == true)
        #expect(saved.isExcludedFromSpending)

        try await reloaded.recurring.catchUpRecurring(id: value.id, dates: [KMDate(rawValue: "2026-10-01")], through: today, at: now)
        let rows = try await reloaded.transactions.transactions(matching: .init(limit: nil))
        #expect(rows.map(\.date) == [KMDate(rawValue: "2026-10-01")])
        #expect(rows.first?.excludedFromSpending == true)
    }

    @Test(arguments: [false, true]) func automaticRunInheritsSavedSpendingExclusion(durable: Bool) async throws {
        let directory = try directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let repo = try repository(durable: durable, directory: directory)
        let value = KMRecurringTransaction(id: "synthetic-schedule", name: "合成定期", kind: .expense, amountYen: 1_700,
            categoryId: "food", accountId: "bank", frequency: .monthly, startDate: KMDate(rawValue: "2026-01-01"),
            postsTransaction: true, nextDate: KMDate(rawValue: "2026-10-01"), completed: false, editable: true,
            excludedFromSpending: true)

        try await repo.recurring.saveRecurring(value, at: now)
        let rows = try await repo.transactions.transactions(matching: .init(limit: nil))
        #expect(rows.map(\.date) == [KMDate(rawValue: "2026-10-01")])
        #expect(rows.first?.excludedFromSpending == true)
    }

    @Test func noOpRunRecurringSkipsSQLiteWriteWhileDueRunPersists() async throws {
        let directory = try directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let memory = KMInMemoryStore(accounts: [.init(id: "bank", name: "銀行", accountType: .bank)],
                                     categories: [.init(id: "food", name: "食費")])
        let store = try KMSQLiteStore(directory: directory)
        try database(store).save(memory)
        let value = KMRecurringTransaction(id: "synthetic-schedule", name: "合成定期", kind: .expense, amountYen: 1_700,
            categoryId: "food", accountId: "bank", frequency: .monthly, startDate: KMDate(rawValue: "2026-08-01"),
            postsTransaction: true, nextDate: nil, completed: false, editable: true)
        let today = KMDate(instant: now)

        try await store.saveRecurringForCatchUp(value, at: now)
        try await store.catchUpRecurring(id: value.id, dates: [KMDate(rawValue: "2026-10-01")], through: today, at: now)
        let revisionBefore = try database(store).revision()

        // Same-day run has no due occurrence and no nextDate change, so SQLite revision stays unchanged.
        try await store.runRecurring(through: today, at: now)
        #expect(try database(store).revision() == revisionBefore)

        // Next month has a due occurrence and must commit and survive reopen.
        let nextMonthInstant = ISO8601DateFormatter().date(from: "2026-11-02T03:30:00Z")!
        let nextMonthDay = KMDate(instant: nextMonthInstant)
        try await store.runRecurring(through: nextMonthDay, at: nextMonthInstant)
        #expect(try database(store).revision() == revisionBefore + 1)

        let reopened = try KMSQLiteStore(directory: directory)
        let rows = try await reopened.transactions(matching: .init(limit: nil))
        #expect(rows.map(\.date.rawValue).sorted() == ["2026-10-01", "2026-11-01"])
        #expect(try await reopened.recurringTransactions().first?.nextDate == KMDate(rawValue: "2026-12-01"))

        // A schedule that only advances nextDate (postsTransaction == false) must also persist without posting rows.
        try await reopened.deleteRecurring(id: value.id)
        let reminder = KMRecurringTransaction(id: "synthetic-reminder", name: "合成リマインダー", kind: .expense, amountYen: 500,
            categoryId: "food", accountId: "bank", frequency: .monthly, startDate: KMDate(rawValue: "2026-10-01"),
            postsTransaction: false, nextDate: nil, completed: false, editable: true)
        try await reopened.saveRecurringForCatchUp(reminder, at: nextMonthInstant)
        let revisionAfterReminder = try database(reopened).revision()
        let decemberInstant = ISO8601DateFormatter().date(from: "2026-12-02T03:30:00Z")!
        let decemberDay = KMDate(instant: decemberInstant)
        try await reopened.runRecurring(through: decemberDay, at: decemberInstant)
        #expect(try database(reopened).revision() == revisionAfterReminder + 1)
        let reopenedAgain = try KMSQLiteStore(directory: directory)
        #expect(try await reopenedAgain.transactions(matching: .init(limit: nil)).count == 2)
        let savedReminder = try #require(await reopenedAgain.recurringTransactions().first { $0.id == reminder.id })
        #expect(savedReminder.nextDate == KMDate(rawValue: "2027-01-01"))
    }

    @Test(arguments: [false, true]) func runRecurringIsolatesScheduleWithClosedAccountOrHiddenCategory(durable: Bool) async throws {
        let directory = try directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let memory = KMInMemoryStore(accounts: [
            .init(id: "bank", name: "銀行", accountType: .bank),
            .init(id: "closed-bank", name: "閉鎖予定口座", accountType: .bank)
        ], categories: [
            .init(id: "food", name: "食費"),
            .init(id: "hidden-cat", name: "非表示予定")
        ])
        let repo: KMRepositories
        if durable {
            let store = try KMSQLiteStore(directory: directory)
            try database(store).save(memory)
            repo = KMRepositories(persistent: store)
        } else {
            repo = KMRepositories(inMemory: memory, referenceDate: now)
        }
        let september = ISO8601DateFormatter().date(from: "2026-09-15T03:30:00Z")!
        let brokenAccount = KMRecurringTransaction(id: "broken-account", name: "閉鎖口座の定期", kind: .expense, amountYen: 1_000,
            categoryId: "food", accountId: "closed-bank", frequency: .monthly, startDate: KMDate(rawValue: "2026-10-01"),
            postsTransaction: true, nextDate: nil, completed: false, editable: true)
        let brokenCategory = KMRecurringTransaction(id: "broken-category", name: "非表示カテゴリの定期", kind: .expense, amountYen: 2_000,
            categoryId: "hidden-cat", accountId: "bank", frequency: .monthly, startDate: KMDate(rawValue: "2026-10-01"),
            postsTransaction: true, nextDate: nil, completed: false, editable: true)
        let healthy = KMRecurringTransaction(id: "healthy", name: "正常な定期", kind: .expense, amountYen: 3_000,
            categoryId: "food", accountId: "bank", frequency: .monthly, startDate: KMDate(rawValue: "2026-10-01"),
            postsTransaction: true, nextDate: nil, completed: false, editable: true)

        try await repo.recurring.saveRecurringForCatchUp(brokenAccount, at: september)
        try await repo.recurring.saveRecurringForCatchUp(brokenCategory, at: september)
        try await repo.recurring.saveRecurringForCatchUp(healthy, at: september)

        try await repo.accounts.saveAccount(.init(id: "closed-bank", name: "閉鎖予定口座", closed: true, accountType: .bank))
        try await repo.categories.saveCategory(.init(id: "hidden-cat", name: "非表示予定", hidden: true))

        let today = KMDate(instant: now)
        try await repo.recurring.runRecurring(through: today, at: now)

        let rows = try await repo.transactions.transactions(matching: .init(limit: nil))
        #expect(rows.count == 1)
        #expect(rows.first?.payeeName == "正常な定期")
        #expect(rows.first?.date == KMDate(rawValue: "2026-10-01"))

        let savedSchedules = try await repo.recurring.recurringTransactions()
        #expect(savedSchedules.first { $0.id == "healthy" }?.nextDate == KMDate(rawValue: "2026-11-01"))
        #expect(savedSchedules.first { $0.id == "broken-account" }?.nextDate == KMDate(rawValue: "2026-10-01"))
        #expect(savedSchedules.first { $0.id == "broken-category" }?.nextDate == KMDate(rawValue: "2026-10-01"))

        if !durable {
            let model = KMRecurringModel()
            await model.load(repo)
            // The failure is no longer silent: the screen names the schedules that could not be registered,
            // while the list itself still loads so they can be fixed or deleted.
            #expect(model.error?.contains("閉鎖口座の定期") == true)
            #expect(model.error?.contains("非表示カテゴリの定期") == true)
            #expect(model.schedules.count == 3)
        }
    }

    @Test(arguments: [false, true]) func runRecurringReportsFailedSchedulesWithoutStoppingHealthyOnes(durable: Bool) async throws {
        let directory = try directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let memory = KMInMemoryStore(accounts: [
            .init(id: "bank", name: "銀行", accountType: .bank),
            .init(id: "closed-bank", name: "閉鎖予定口座", accountType: .bank)
        ], categories: [.init(id: "food", name: "食費")])
        let repo: KMRepositories
        if durable {
            let store = try KMSQLiteStore(directory: directory)
            try database(store).save(memory)
            repo = KMRepositories(persistent: store)
        } else {
            repo = KMRepositories(inMemory: memory, referenceDate: now)
        }
        let september = ISO8601DateFormatter().date(from: "2026-09-15T03:30:00Z")!
        let broken = KMRecurringTransaction(id: "broken", name: "閉鎖口座の定期", kind: .expense, amountYen: 1_000,
            categoryId: "food", accountId: "closed-bank", frequency: .monthly, startDate: KMDate(rawValue: "2026-10-01"),
            postsTransaction: true, nextDate: nil, completed: false, editable: true)
        let healthy = KMRecurringTransaction(id: "healthy", name: "正常な定期", kind: .expense, amountYen: 3_000,
            categoryId: "food", accountId: "bank", frequency: .monthly, startDate: KMDate(rawValue: "2026-10-01"),
            postsTransaction: true, nextDate: nil, completed: false, editable: true)
        try await repo.recurring.saveRecurringForCatchUp(broken, at: september)
        try await repo.recurring.saveRecurringForCatchUp(healthy, at: september)
        try await repo.accounts.saveAccount(.init(id: "closed-bank", name: "閉鎖予定口座", closed: true, accountType: .bank))

        let result = try await repo.recurring.runRecurring(through: KMDate(instant: now), at: now)
        #expect(result.changed)
        #expect(result.failures.map(\.scheduleId) == ["broken"])
        #expect(result.failures.map(\.name) == ["閉鎖口座の定期"])
        #expect(result.failures.first?.message.isEmpty == false)
        #expect(try await repo.transactions.transactions(matching: .init(limit: nil)).map(\.payeeName) == ["正常な定期"])
        // The failed schedule keeps its next date so the same due date is retried once the account is usable again.
        let saved = try await repo.recurring.recurringTransactions()
        #expect(saved.first { $0.id == "broken" }?.nextDate == KMDate(rawValue: "2026-10-01"))
    }

    @Test(arguments: [false, true]) func autoPostOffNeitherPreviewsNorGeneratesPastDates(durable: Bool) async throws {
        let directory = try directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let repo = try repository(durable: durable, directory: directory)
        let value = KMRecurringTransaction(id: "synthetic-reminder", name: "合成リマインダー", kind: .expense, amountYen: 1_700,
            categoryId: "food", accountId: "bank", frequency: .monthly, startDate: KMDate(rawValue: "2026-08-01"),
            postsTransaction: false, nextDate: nil, completed: false, editable: true)
        let preview = try await repo.recurring.previewRecurringCatchUp(value, through: KMDate(instant: now))
        #expect(preview.dates.isEmpty)
        #expect(preview.totalAmountYen == 0)
        try await repo.recurring.saveRecurring(value, at: now)
        #expect(try await repo.transactions.transactions(matching: .init(limit: nil)).isEmpty)
    }
}
