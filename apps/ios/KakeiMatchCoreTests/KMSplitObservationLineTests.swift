import CoreGraphics
import Foundation
import Testing
@testable import KakeiMatchCore

/// Vision may cut one printed line into several observations. The regex rules that read a name, a postal code or a phone
/// number have to read the line, not one piece of it (Issue #548). The names and numbers are made up.
struct KMSplitObservationLineTests {
    static let imageSize = CGSize(width: 1000, height: 1000)
    static let y: CGFloat = 0.5
    static let height: CGFloat = 0.04

    /// A piece that is as wide as its characters (0.02 each), starting at `x`.
    private static func piece(_ text: String, x: CGFloat) -> KMOCRLineObservation {
        KMOCRLineObservation(text: text, confidence: 0.98, boundingBox: CGRect(x: x, y: y, width: CGFloat(text.count) * 0.02, height: height))
    }

    private static func regions(_ pieces: [KMOCRLineObservation]) -> [CGRect] {
        KMRedactionRules.detectRegions(in: pieces, imageSize: imageSize).regions
    }

    private static func covers(_ regions: [CGRect], _ box: CGRect) -> Bool {
        regions.contains { $0.minX <= box.minX + 0.001 && $0.maxX >= box.maxX - 0.001 }
    }

    /// A name is read inside one observation only: joining pieces masked words that are not a name (a transport receipt).
    /// This replaces a test that expected a name cut from its honorific to be joined.
    @Test
    func masksANameWithItsHonorificInOneObservation() {
        let observation = Self.piece("山田 太郎 様", x: 0.02)
        #expect(Self.covers(Self.regions([observation]), observation.boundingBox), "the name stays readable")
    }

    @Test
    func masksAPostalCodeWhoseSymbolIsAnotherPiece() {
        let symbol = Self.piece("〒", x: 0.02)
        let digits = Self.piece("1234567", x: symbol.boundingBox.maxX + 0.005)
        #expect(Self.covers(Self.regions([symbol, digits]), digits.boundingBox), "the postal code stays readable")
    }

    @Test
    func masksAPhoneNumberCutAtTheHyphen() {
        let head = Self.piece("090-1234", x: 0.02)
        let tail = Self.piece("-5678", x: head.boundingBox.maxX + 0.002)
        let found = Self.regions([head, tail])
        #expect(Self.covers(found, head.boundingBox), "the head stays readable")
        #expect(Self.covers(found, tail.boundingBox), "the tail stays readable")
    }

    @Test
    func masksAPhoneNumberCutAtTheHyphenWithADash() {
        let head = Self.piece("090\u{2212}1234", x: 0.02)
        let tail = Self.piece("\u{2212}5678", x: head.boundingBox.maxX + 0.002)
        let found = Self.regions([head, tail])
        #expect(Self.covers(found, head.boundingBox), "the head stays readable")
        #expect(Self.covers(found, tail.boundingBox), "the tail stays readable")
    }

    /// Pieces that sit in different columns are not one line of text: nothing joins them.
    @Test
    func keepsPiecesInSeparateColumns() {
        let left = Self.piece("090", x: 0.02)
        let right = Self.piece("-5678", x: 0.7)
        #expect(Self.regions([left, right]).isEmpty)
        let item = Self.piece("牛乳", x: 0.02)
        let honorific = Self.piece("様", x: 0.7)
        #expect(Self.regions([item, honorific]).isEmpty)
    }

    @Test
    func keepsAnItemRowWhosePricesAreSeparatePieces() {
        let name = Self.piece("牛乳", x: 0.02)
        let quantity = Self.piece("2", x: 0.3)
        let price = Self.piece("¥198", x: 0.6)
        #expect(Self.regions([name, quantity, price]).isEmpty)
    }
}
