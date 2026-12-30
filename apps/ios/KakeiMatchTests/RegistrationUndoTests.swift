import Foundation
import Testing
@testable import KakeiMatch

@MainActor struct RegistrationUndoTests {
    @Test(arguments: [true, false])
    func onlyNewRowsAreUndoable(existing: Bool) async throws {
        let date = KMDate(rawValue: "2026-10-14")
        let prior = KMTransaction(id: "existing", date: date, amountYen: -1200, kind: .expense,
                                  payeeName: "合成店", accountId: "cash", categoryId: "food")
        let store = KMInMemoryStore(transactions: existing ? [prior] : [],
                                    accounts: [.init(id: "cash", name: "合成現金", accountType: .cash)],
                                    categories: [.init(id: "food", name: "合成食費")])
        let form = KMEntryFormModel(kind: .expense)
        await form.load(KMRepositories(inMemory: store))
        form.amount = "1200"
        form.date = date.rawValue
        form.payee = "合成店"
        form.categoryId = "food"
        form.accountId = "cash"
        await form.save()
        let posting = try #require(form.posting)
        if existing {
            #expect(posting.inserted == nil)
            #expect(posting.receipt.registration.actualTransactionId == prior.id)
        } else {
            let row = try #require(posting.inserted)
            let retry = try await store.postReceipt(id: posting.receipt.id, at: Date())
            #expect(retry.inserted == nil)
            _ = try await store.deleteTransaction(id: row.id, expected: [row], at: Date())
        }
        let remaining = try await store.transactions(matching: .init(limit: nil))
        #expect(remaining.map(\.id) == (existing ? [prior.id] : []))
    }
}
