import CoreGraphics
import Foundation
import Testing
@testable import KakeiMatchCore

/// Coverage of the masks that real receipts left partly uncovered: the margin of a 1D barcode, a phone number that is most
/// of its line (no longer masked), and the duplicate check of the extra reduced-size barcode pass.
struct KMMaskCoverageTests {
    private func whiteImage(side: Int = 1000) throws -> CGImage {
        let context = try #require(CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: side, height: side))
        return try #require(context.makeImage())
    }

    @Test func barcodeMarginFollowsTheSymbolNotTheCharacterHeight() throws {
        let image = try whiteImage()
        // 400 x 100 px symbol: the character-height margin is 25 px, a quarter of the width is 100 px.
        let mask = CGRect(x: 0.3, y: 0.4, width: 0.4, height: 0.1)
        let barcode = try KMVisionRedactor.padded(mask, for: image, kind: .barcode1D)
        #expect(barcode.minX <= 0.2 + 0.002)
        #expect(barcode.maxX >= 0.8 - 0.002)
        #expect(barcode.minY <= 0.4 - 0.035 + 0.002)
        #expect(barcode.maxY >= 0.5 + 0.035 - 0.002)
    }

    @Test func textAndTwoDimensionalMarginsAreNotWidened() throws {
        let image = try whiteImage()
        let mask = CGRect(x: 0.3, y: 0.4, width: 0.4, height: 0.1)
        for kind in [KMVisionRedactor.MaskKind.text, .barcode2D] {
            let padded = try KMVisionRedactor.padded(mask, for: image, kind: kind)
            #expect(padded.minX > 0.26, "\(kind)")
            #expect(padded.maxX < 0.74, "\(kind)")
        }
    }

    private func detection(text: String, rangeBox: CGRect, lineBox: CGRect) -> KMRedactionDetection {
        let observation = KMOCRLineObservation(text: text, confidence: 0.98, boundingBox: lineBox, boxForRange: { _ in rangeBox })
        return KMRedactionRules.detectRegions(in: [observation], imageSize: CGSize(width: 1000, height: 1000))
    }

    /// A phone number is not masked, so a line that is mostly one is no longer covered whole: only the digit-count rule
    /// covers its digits, in the box Vision gives them.
    @Test func aPhoneNumberThatIsMostOfTheLineIsNotCoveredWholeLine() throws {
        let line = CGRect(x: 0.1, y: 0.5, width: 0.3, height: 0.04)
        let trimmed = CGRect(x: 0.18, y: 0.5, width: 0.2, height: 0.04)
        let found = detection(text: "TEL 03-1234-5678", rangeBox: trimmed, lineBox: line)
        #expect(found.regionRules == [.digitsLeadingZero10To11])
        #expect(found.regions.allSatisfy { !$0.contains(line) })
    }

    @Test func aPhoneNumberInsideALongLineIsLeftToTheDigitCountRule() throws {
        let line = CGRect(x: 0.05, y: 0.5, width: 0.9, height: 0.04)
        let own = CGRect(x: 0.5, y: 0.5, width: 0.2, height: 0.04)
        let found = detection(text: "ご来店ありがとうございました お問い合わせ 03-1234-5678 までどうぞ", rangeBox: own, lineBox: line)
        #expect(found.regionRules == [.digitsLeadingZero10To11])
        #expect(found.regions.allSatisfy { $0.minX > 0.3 })
    }

    @Test(arguments: ["登録番号 T0312-3456-7890-1", "登録番号 T123-4567-8901-23"])
    func aKeptRegistrationNumberIsNotMaskedAsAPhoneOrPostalCode(text: String) {
        let line = CGRect(x: 0.1, y: 0.5, width: 0.5, height: 0.04)
        let observation = KMOCRLineObservation(text: text, confidence: 0.98, boundingBox: line, boxForRange: { _ in line })
        let detection = KMRedactionRules.detectRegions(in: [observation], imageSize: CGSize(width: 1000, height: 1000))
        #expect(detection.regions.isEmpty)
        #expect(!detection.regionRules.contains(.postal))
    }

    @Test func overlappingBarcodeBoxesAreTheSameSymbol() {
        let a = CGRect(x: 0.2, y: 0.4, width: 0.4, height: 0.1)
        #expect(abs(KMVisionRedactor.intersectionOverUnion(a, a) - 1) < 1e-9)
        #expect(KMVisionRedactor.intersectionOverUnion(a, a.offsetBy(dx: 0.05, dy: 0)) > 0.2)
        #expect(KMVisionRedactor.intersectionOverUnion(a, CGRect(x: 0.7, y: 0.1, width: 0.1, height: 0.1)) == 0)
    }

    @Test func reducedCopyKeepsTheAspectAndRefusesTinyImages() throws {
        let image = try whiteImage(side: 800)
        let half = try #require(KMVisionRedactor.reducedCopy(of: image, scale: 0.5))
        #expect(half.width == 400 && half.height == 400)
        #expect(KMVisionRedactor.reducedCopy(of: try whiteImage(side: 100), scale: 0.5) == nil)
    }
}
