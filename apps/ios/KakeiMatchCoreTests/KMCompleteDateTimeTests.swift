import Foundation
import Testing
@testable import KakeiMatchCore

/// `KMRedactionRules.isCompleteDateTime`: a residual region is kept (not masked) only when its whole text is a complete date or
/// date and time with the values in range. A run of digits without separators is never one: a transaction number reads the same.
struct KMCompleteDateTimeTests {
    @Test(arguments: ["2026-12-0118:02", "2026/12/01(火)12:34", "2026年12月1日 12時34分", "2026-12-01"])
    func acceptsACompleteDateOrDateTime(_ text: String) {
        #expect(KMRedactionRules.isCompleteDateTime(text))
    }

    @Test(arguments: ["20261301", "202612321802", "2026-13-0118:02", "202612011899", "2026-12-0118:99", "12345678901", "4111111111111111", "", "20261201 0001", "20261201", "202612011802"])
    func rejectsAnythingElse(_ text: String) {
        #expect(!KMRedactionRules.isCompleteDateTime(text))
    }
}
