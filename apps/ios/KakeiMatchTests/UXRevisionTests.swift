import Foundation
import Testing
@testable import KakeiMatch

@MainActor struct UXRevisionTests {
    private let day = KMDate(rawValue: "2026-10-14")

    @Test func adjustmentsSurviveBackupWithoutCreatingTransactions() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try KMSQLiteStore(directory: dir)
        let account = KMAccount(id: "test", name: "合成現金", accountType: .cash)
        try await store.createAccount(account, startingBalanceYen: -1660, startingDate: day)
        let initial = try await store.accounts(asOf: day, includeClosed: true)
        let old = try #require(initial.first)
        try await store.adjustBalance(account: old, to: 12000, on: day, close: false)
        await #expect(throws: KMDataError.self) {
            try await store.adjustBalance(account: old, to: 0, on: day, close: true)
        }
        let url = try await store.exportNativeBackup()
        let decoded = try KMSwiftDataStore.decodeBackup(url)
        #expect(decoded.snapshot.transactions.isEmpty)
        let rows = try await decoded.snapshot.toInMemoryStore().accounts(asOf: day, includeClosed: true)
        #expect(rows.first?.balanceYen == 12000)
        let updated = try #require(rows.first)
        try await store.adjustBalance(account: updated, to: 0, on: day, close: true)
        let closed = try await store.accounts(asOf: day, includeClosed: true)
        #expect(closed.first?.balanceYen == 0)
        #expect(closed.first?.closed == true)
    }

    @Test func futureBalanceBlocksEntireClose() async throws {
        let store = KMInMemoryStore()
        let account = KMAccount(id: "test", name: "合成口座")
        try await store.createAccount(account, startingBalanceYen: 800, startingDate: day)
        let tomorrow = KMDate(rawValue: "2026-10-15")
        var current = account
        current.balanceYen = 800
        try await store.adjustBalance(account: current, to: 1200, on: tomorrow, close: false)
        await #expect(throws: KMDataError.self) {
            try await store.adjustBalance(account: current, to: 0, on: day, close: true)
        }
        #expect(try store.accountBalance(id: account.id, through: day) == 800)
        #expect(try store.accountBalance(id: account.id) == 1200)
    }

    @Test func previousStoresRemainReachableAfterSwitching() throws {
        let a = UUID(), b = UUID(), c = UUID()
        var state = KMStorageState.initial()
        state.swiftDataStoreId = a
        let old = try KMJSON.decoder().decode(KMStorageState.self, from: KMJSON.encoder().encode(state))
        let third = old.switchingSwiftDataStore(to: b).switchingSwiftDataStore(to: c)
        #expect(third.olderSwiftDataStoreIds == [a])
        let back = third.switchingSwiftDataStore(to: a)
        #expect(back.previousSwiftDataStoreId == c)
        #expect(back.olderSwiftDataStoreIds == [b])
    }

    @Test func maskingChangesInvalidateConsentAndLeavingClearsPhoto() {
        let model = KMPayrollModel()
        model.imageData = Data([1])
        model.reviewed = true
        model.addMaskPoint(.zero)
        model.addMaskPoint(CGPoint(x: 0.3, y: 0.2))
        #expect(!model.reviewed)
        #expect(model.masks.count == 1)
        model.reviewed = true
        model.changeMasks([])
        #expect(!model.reviewed)
        #expect(model.hasPhoto)
        model.cancel()
        #expect(!model.hasPhoto)
    }
}
