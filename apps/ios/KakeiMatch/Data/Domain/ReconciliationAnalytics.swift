import Foundation

struct KMReconciliationAnalysis: Codable, Equatable, Sendable {
    struct Item: Codable, Equatable, Sendable {
        var id: String
        var merchant: String
        var date: String
        var amountYen: Int
        var paymentSource: String
    }
    struct Event: Codable, Equatable, Sendable {
        var id: String = UUID().uuidString
        var at: Date
        var statementId: String
        var receiptId: String?
        var kind: String
        var source: String
        var resolution: String?
        var status: String?
        var errorCode: String?
    }
    var statements: [Item]
    var candidates: [Item]
    var events: [Event] = []
}
