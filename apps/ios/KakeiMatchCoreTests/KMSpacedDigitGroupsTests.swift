import CoreGraphics
import Foundation
import Testing
@testable import KakeiMatchCore

/// A number printed in space-separated digit groups is one number: two 4-digit groups, then at most one short group
/// (8 to 11 digits in all). Each group is shorter than the 8 digits the single-word rule needs, so before this rule a
/// membership number written that way, with no label the rules know, was left readable (Issue #548, set C').
/// The numbers below are made up; they only share the shape of the leaked ones.
struct KMSpacedDigitGroupsTests {
    @Test(arguments: [
        "5123 4567",
        "9876 5432 1",
        "1357 2468 02",
        "2468 1357 024",
        "５１２３ ４５６７",
    ])
    func masksTheWholeRun(_ text: String) {
        let ranges = KMRedactionRules.ranges(in: text, confidence: 0.98, afterLabel: false)
        let masked = Self.maskedOffsets(ranges, in: text)
        let detected = Self.detectedOffsets(in: text)
        for (name, offsets) in [("ranges", masked), ("detectRegions", detected)] {
            #expect((0..<text.count).allSatisfy(offsets.contains), "\(name) left part of \(text) readable")
        }
    }

    /// A word that is not a label the rules know stays readable; only the digits are taken.
    @Test
    func leavesAnUnknownWordBesideTheRun() {
        let text = "会員 5123 4567"
        let ranges = KMRedactionRules.ranges(in: text, confidence: 0.98, afterLabel: false)
        let masked = Self.maskedOffsets(ranges, in: text)
        let detected = Self.detectedOffsets(in: text)
        for (name, offsets) in [("ranges", masked), ("detectRegions", detected)] {
            #expect(Self.offsets(of: "5123 4567", in: text).allSatisfy(offsets.contains), "\(name) leaks the digits in \(text)")
            #expect(Self.offsets(of: "会員", in: text).allSatisfy { !offsets.contains($0) }, "\(name) masks the word in \(text)")
        }
    }

    /// Shapes that are not one number, and lines the other rules keep on purpose, stay unmasked.
    @Test(arguments: [
        ("2026 12 06", KMRedactionLineKind.plain),
        ("1 234 567", KMRedactionLineKind.plain),
        ("123 456 789", KMRedactionLineKind.plain),
        ("12 34 56 78", KMRedactionLineKind.plain),
        ("1234 567", KMRedactionLineKind.plain),
        ("1234 56", KMRedactionLineKind.plain),
        ("5123 456", KMRedactionLineKind.plain),
    ])
    func keepsWhatIsNotOneNumber(_ text: String, _ lineKind: KMRedactionLineKind) {
        let ranges = KMRedactionRules.ranges(in: text, confidence: 0.98, afterLabel: false, lineKind: lineKind)
        #expect(ranges.isEmpty, "ranges masked \(ranges.map { String(text[$0]) }) in \(text)")
        #expect(Self.detectedOffsets(in: text).isEmpty, "detectRegions masked part of \(text)")
    }

    /// A number written in the margin of an item row shares the row with it, and its last group then reads as the row's price.
    /// The row is an item line, where the digit rules stand down, so the number stayed readable (set C').
    @Test
    func masksARunOnAnItemLineAndKeepsTheItem() {
        let text = "牛乳 198 5123 4567"
        let ranges = KMRedactionRules.ranges(in: text, confidence: 0.98, afterLabel: false, lineKind: .item)
        let masked = Self.maskedOffsets(ranges, in: text)
        #expect(Self.offsets(of: "5123 4567", in: text).allSatisfy(masked.contains), "ranges leaks the number")
        #expect(Self.offsets(of: "牛乳 198", in: text).allSatisfy { !masked.contains($0) }, "ranges masks the item")

        let width = CGFloat(text.count) * 0.02
        let observations = [
            KMOCRLineObservation(text: text, confidence: 0.98, boundingBox: CGRect(x: 0.02, y: 0.5, width: width, height: 0.04)),
            KMOCRLineObservation(text: "合計 ¥198", confidence: 0.98, boundingBox: CGRect(x: 0.02, y: 0.4, width: 0.2, height: 0.04)),
        ]
        let detection = KMRedactionRules.detectRegions(in: observations, imageSize: CGSize(width: 1000, height: 1000))
        func covers(_ part: String) -> Bool {
            Self.offsets(of: part, in: text).allSatisfy { offset in
                let x = 0.02 + width * (CGFloat(offset) + 0.5) / CGFloat(text.count)
                return detection.regions.contains { $0.minX <= x && x <= $0.maxX }
            }
        }
        #expect(covers("5123 4567"), "detectRegions leaks the number")
        #expect(!Self.offsets(of: "牛乳 198", in: text).contains { offset in
            let x = 0.02 + width * (CGFloat(offset) + 0.5) / CGFloat(text.count)
            return detection.regions.contains { $0.minX <= x && x <= $0.maxX }
        }, "detectRegions masks the item")
    }

    /// The registration number's own digit groups are not a membership number.
    @Test
    func keepsARegistrationNumber() {
        let text = "登録番号 T1234 5678 9012 3"
        #expect(KMRedactionRules.ranges(in: text, confidence: 0.98, afterLabel: false).isEmpty)
    }

    /// A column break ends the run: digits in another column are not part of it.
    @Test
    func aColumnBreakEndsTheRun() {
        let observations = [
            KMOCRLineObservation(text: "5123", confidence: 0.98, boundingBox: CGRect(x: 0.02, y: 0.5, width: 0.08, height: 0.04)),
            KMOCRLineObservation(text: "4567", confidence: 0.98, boundingBox: CGRect(x: 0.7, y: 0.5, width: 0.08, height: 0.04)),
        ]
        let detection = KMRedactionRules.detectRegions(in: observations, imageSize: CGSize(width: 1000, height: 1000))
        #expect(detection.regions.isEmpty)
    }

    /// The mask is recorded under its own rule identifier, so a report can tell it from the single-word digit rule.
    @Test
    func recordsItsOwnRule() {
        let observation = KMOCRLineObservation(text: "5123 4567", confidence: 0.98, boundingBox: CGRect(x: 0.02, y: 0.5, width: 0.2, height: 0.04))
        let detection = KMRedactionRules.detectRegions(in: [observation], imageSize: CGSize(width: 1000, height: 1000))
        #expect(detection.regionRules.map(\.rawValue) == ["digit_groups_8_11"])
    }

    private static func offsets(of part: String, in text: String) -> Range<Int> {
        guard let range = text.range(of: part) else { return 0..<0 }
        let start = text.distance(from: text.startIndex, to: range.lowerBound)
        return start..<start + part.count
    }

    private static func maskedOffsets(_ ranges: [Range<String.Index>], in text: String) -> Set<Int> {
        ranges.reduce(into: Set<Int>()) { acc, range in
            let start = text.distance(from: text.startIndex, to: range.lowerBound)
            acc.formUnion(start..<start + text.distance(from: range.lowerBound, to: range.upperBound))
        }
    }

    /// One OCR observation per line, with a box as wide as its characters, so the character offsets map to x positions.
    private static func detectedOffsets(in text: String) -> Set<Int> {
        let width = CGFloat(text.count) * 0.02
        let observation = KMOCRLineObservation(text: text, confidence: 0.98, boundingBox: CGRect(x: 0.02, y: 0.5, width: width, height: 0.04))
        let detection = KMRedactionRules.detectRegions(in: [observation], imageSize: CGSize(width: 1000, height: 1000))
        return Set(text.indices.compactMap { index in
            let offset = text.distance(from: text.startIndex, to: index)
            let x = 0.02 + width * (CGFloat(offset) + 0.5) / CGFloat(text.count)
            return detection.regions.contains { $0.minX <= x && x <= $0.maxX } ? offset : nil
        })
    }
}
