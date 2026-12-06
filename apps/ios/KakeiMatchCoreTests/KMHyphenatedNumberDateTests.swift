import Foundation
import Testing
@testable import KakeiMatchCore

/// A hyphen-joined number that contains something shaped like a date is still that number: taking the date out of it would
/// leave a short remainder that no digit rule masks, so the rest of the number would stay readable.
struct KMHyphenatedNumberDateTests {
    @Test(arguments: [
        "1234-12-31-5678",
        "5678-1234-12-31",
        "1234-5678-12-31",
        "1234-12-31-56",
        "5678-1234-12-31-01",
    ])
    func masksTheWholeNumber(_ text: String) {
        let ranges = KMRedactionRules.ranges(in: text, confidence: 0.98, afterLabel: false)
        let covered = ranges.contains { $0.lowerBound == text.startIndex && $0.upperBound == text.endIndex }
        #expect(covered, "\(text) was masked as \(ranges.map { String(text[$0]) })")
    }

    @Test(arguments: ["2026-12-01", "2026-12-01(火)", "2026/12/01", "26-12-01"])
    func aDateOnItsOwnIsStillKept(_ text: String) {
        #expect(KMRedactionRules.ranges(in: text, confidence: 0.98, afterLabel: false).isEmpty)
    }
}
