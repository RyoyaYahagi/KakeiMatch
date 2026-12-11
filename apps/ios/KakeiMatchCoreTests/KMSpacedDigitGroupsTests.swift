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
    /// The number sits in its own column: digits that touch the price without a gap are read as one longer run, and a part of
    /// a longer run is never taken.
    @Test
    func masksARunOnAnItemLineAndKeepsTheItem() {
        let text = "牛乳 198  5123 4567"
        let ranges = KMRedactionRules.ranges(in: text, confidence: 0.98, afterLabel: false, lineKind: .item)
        let masked = Self.maskedOffsets(ranges, in: text)
        #expect(Self.offsets(of: "5123 4567", in: text).allSatisfy(masked.contains), "ranges leaks the number")
        #expect(Self.offsets(of: "牛乳 198", in: text).allSatisfy { !masked.contains($0) }, "ranges masks the item")

        let observations = [
            KMOCRLineObservation(text: "牛乳 198", confidence: 0.98, boundingBox: CGRect(x: 0.02, y: 0.5, width: 0.16, height: 0.04)),
            KMOCRLineObservation(text: "5123 4567", confidence: 0.98, boundingBox: CGRect(x: 0.5, y: 0.5, width: 0.18, height: 0.04)),
            KMOCRLineObservation(text: "合計 ¥198", confidence: 0.98, boundingBox: CGRect(x: 0.02, y: 0.4, width: 0.2, height: 0.04)),
        ]
        let detection = KMRedactionRules.detectRegions(in: observations, imageSize: CGSize(width: 1000, height: 1000))
        #expect(detection.regions.contains { $0.minX <= 0.501 && $0.maxX >= 0.679 }, "detectRegions leaks the number")
        #expect(detection.regions.allSatisfy { $0.minX >= 0.18 }, "detectRegions masks the item")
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

    /// Wide intra-number spaces on thermal receipts (between 1.35x and 2.5x char height) still belong to one number.
    @Test
    func masksWideSpacedGroupsWithinIntraNumberGap() {
        let b1 = KMOCRLineObservation(text: "5123", confidence: 0.98, boundingBox: CGRect(x: 0.05, y: 0.5, width: 0.10, height: 0.04))
        let b2 = KMOCRLineObservation(text: "4567", confidence: 0.98, boundingBox: CGRect(x: 0.222, y: 0.5, width: 0.10, height: 0.04)) // gap 0.072 = 1.8 * height
        let b3 = KMOCRLineObservation(text: "89", confidence: 0.98, boundingBox: CGRect(x: 0.394, y: 0.5, width: 0.05, height: 0.04)) // gap 0.072 = 1.8 * height
        let detection = KMRedactionRules.detectRegions(in: [b1, b2, b3], imageSize: CGSize(width: 1000, height: 1000))
        #expect(detection.regionRules.map(\.rawValue) == ["digit_groups_8_11"])
        #expect(detection.regions.contains { $0.minX <= 0.051 && $0.maxX >= 0.443 })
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
