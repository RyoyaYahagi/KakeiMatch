import CoreGraphics
import Foundation
import Testing
@testable import KakeiMatchCore

/// Vision reads the hyphens of thermal-printed numbers as the dashes and the minus sign below as often as it reads `-`.
/// A number joined by any of them is the same number; before this, none of the card, phone, postal and digit-count rules saw it
/// (Issue #548). The numbers are made up.
struct KMUnicodeSeparatorTests {
    /// ‐ ‑ ‒ – — ― − ﹣ ー ｰ
    static let separators = ["\u{2010}", "\u{2011}", "\u{2012}", "\u{2013}", "\u{2014}", "\u{2015}", "\u{2212}", "\u{FE63}", "\u{30FC}", "\u{FF70}"]
    static let numbers = ["4111-2222-3333-4444", "090-1234-5678", "03-1234-5678", "123-4567"]

    struct Case: Sendable, CustomTestStringConvertible {
        let text: String
        var testDescription: String { text.unicodeScalars.map { String($0.value, radix: 16) }.joined(separator: " ") }
    }

    static let cases: [Case] = separators.flatMap { separator in
        numbers.map { Case(text: $0.replacingOccurrences(of: "-", with: separator)) }
    }

    @Test(arguments: KMUnicodeSeparatorTests.numbers)
    func theAsciiNumberIsMaskedAsAControl(_ text: String) {
        #expect(Self.coversAll(text))
    }

    @Test(arguments: KMUnicodeSeparatorTests.cases)
    func masksTheNumberWholeInRanges(_ entry: Case) {
        let ranges = KMRedactionRules.ranges(in: entry.text, confidence: 0.98, afterLabel: false)
        let covered = ranges.contains { $0.lowerBound == entry.text.startIndex && $0.upperBound == entry.text.endIndex }
        #expect(covered, "\(entry.text) was masked as \(ranges.map { String(entry.text[$0]) })")
    }

    @Test(arguments: KMUnicodeSeparatorTests.cases)
    func masksTheNumberWholeInDetectRegions(_ entry: Case) {
        let width = CGFloat(entry.text.count) * 0.02
        let observation = KMOCRLineObservation(text: entry.text, confidence: 0.98, boundingBox: CGRect(x: 0.02, y: 0.5, width: width, height: 0.04))
        let detection = KMRedactionRules.detectRegions(in: [observation], imageSize: CGSize(width: 1000, height: 1000))
        #expect(detection.regions.contains { $0.minX <= 0.021 && $0.maxX >= 0.02 + width - 0.001 }, "\(entry.text) is not covered")
    }

    /// A long-vowel mark is a hyphen only between digits; in a word it must stay a letter.
    @Test(arguments: ["コーヒー", "ソーセージ 298", "スーパー", "カード払い", "ミルクティー 2個"])
    func keepsAWordWithALongVowelMark(_ text: String) {
        let ranges = KMRedactionRules.ranges(in: text, confidence: 0.98, afterLabel: false)
        #expect(ranges.isEmpty, "\(text) was masked as \(ranges.map { String(text[$0]) })")
    }

    @Test(arguments: ["2026\u{2010}12\u{2010}01", "2026\u{2212}12\u{2212}01 12:34", "2026\u{2014}12\u{2014}01(火)"])
    func keepsADateWrittenWithADash(_ text: String) {
        let ranges = KMRedactionRules.ranges(in: text, confidence: 0.98, afterLabel: false)
        #expect(ranges.isEmpty, "\(text) was masked as \(ranges.map { String(text[$0]) })")
    }

    /// A minus sign or dash with a digit on one side only is a discount or a note, not the hyphen of a number.
    @Test(arguments: ["割引 \u{2212}100", "値引 \u{2212}1,000", "5ー", "\u{2014}1234"])
    func keepsADashWithADigitOnOneSideOnly(_ text: String) {
        let ranges = KMRedactionRules.ranges(in: text, confidence: 0.98, afterLabel: false)
        #expect(ranges.isEmpty, "\(text) was masked as \(ranges.map { String(text[$0]) })")
    }

    private static func coversAll(_ text: String) -> Bool {
        KMRedactionRules.ranges(in: text, confidence: 0.98, afterLabel: false)
            .contains { $0.lowerBound == text.startIndex && $0.upperBound == text.endIndex }
    }
}
