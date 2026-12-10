import CoreGraphics
import CoreText
import Foundation
import Testing
@testable import KakeiMatchCore

/// Issue #548: phone numbers are no longer masked (the owner's decision on 2026-12-10: a store's number is public).
/// A TEL line gets no extra OCR pass of its own, and a phone number cut into pieces is not joined to be masked.
struct KMReceiptPostprocessPhoneTests {

    @Test
    func telLineGetsNoSecondPassAndItsNumberStaysReadable() async throws {
        let width = 900
        let height = 1000
        let phoneLinePx = CGRect(x: 60, y: 820, width: 760, height: 30)
        let itemLinePx = CGRect(x: 60, y: 620, width: 400, height: 30)
        let lineText = "ShopAlpha TEL 03 1234 5678 2026/12/09"

        let image = try Self.makeSyntheticImage(width: width, height: height) { context in
            Self.drawTextLine(in: context, text: lineText, rect: phoneLinePx, gray: 0.08)
            Self.drawTextLine(in: context, text: "Coffee 380 yen", rect: itemLinePx, gray: 0.08)
        }

        let phoneLineNorm = Self.pixelRectToVisionNormalized(phoneLinePx, imageWidth: width, imageHeight: height)
        let itemLineNorm = Self.pixelRectToVisionNormalized(itemLinePx, imageWidth: width, imageHeight: height)
        let phoneNorm = Self.proportionalSubRect(of: phoneLineNorm, text: lineText, substring: "03 1234 5678")

        let callCounter = CounterBox()
        let detection = try await KMVisionRedactor.detect(
            image,
            allowRedetection: true,
            recognizeText: { _ in
                callCounter.increment()
                return [
                    Self.makeProportionalObservation(text: lineText, boundingBox: phoneLineNorm),
                    Self.makeProportionalObservation(text: "Coffee 380 yen", boundingBox: itemLineNorm),
                ]
            },
            detectBarcodes: { _, _ in [] }
        )

        #expect(callCounter.value == 1, "A TEL line must not start an OCR pass of its own")
        #expect(detection.regions.allSatisfy { $0.intersection(phoneNorm).isEmpty }, "The phone number must stay readable")
    }

    @Test
    func fragmentedTelLineWithLookalikesIsNotJoinedIntoAMask() throws {
        let imageSize = CGSize(width: 900, height: 1200)
        // Single visual line: y in [0.80, 0.825] (charHeight = 30px).
        // Obs 0: "渋谷商店 TEL:"
        // Obs 1: "O3-1234" (letter 'O' instead of '0')
        // Obs 2: "5678 登録番号T1234567890123" (gap = 0.06 * 900 = 54px = 1.8 * charHeight)
        let obs0Box = CGRect(x: 0.05, y: 0.80, width: 0.22, height: 0.025)
        let obs1Box = CGRect(x: 0.29, y: 0.80, width: 0.14, height: 0.025)
        let obs2Box = CGRect(x: 0.49, y: 0.80, width: 0.44, height: 0.025)

        let obs0 = Self.makeProportionalObservation(text: "渋谷商店 TEL:", boundingBox: obs0Box)
        let obs1 = Self.makeProportionalObservation(text: "O3-1234", boundingBox: obs1Box)
        let obs2 = Self.makeProportionalObservation(text: "5678 登録番号T1234567890123", boundingBox: obs2Box)

        let detected = KMRedactionRules.detectRegions(in: [obs0, obs1, obs2], imageSize: imageSize)

        let digits5678Norm = Self.proportionalSubRect(of: obs2Box, text: obs2.text, substring: "5678")
        let merchantNorm = Self.proportionalSubRect(of: obs0Box, text: obs0.text, substring: "渋谷商店")
        let regNoNorm = Self.proportionalSubRect(of: obs2Box, text: obs2.text, substring: "T1234567890123")

        for (name, box) in [("O3-1234", obs1Box), ("5678", digits5678Norm), ("渋谷商店", merchantNorm), ("T1234567890123", regNoNorm)] {
            #expect(detected.regions.allSatisfy { $0.intersection(box).isEmpty }, "\(name) must stay readable")
        }
    }

    // MARK: - Helpers

    private final class CounterBox: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0

        @discardableResult
        func increment() -> Int {
            lock.lock()
            defer { lock.unlock() }
            count += 1
            return count
        }

        var value: Int {
            lock.lock()
            defer { lock.unlock() }
            return count
        }
    }

    private static func makeProportionalObservation(text: String, boundingBox: CGRect) -> KMOCRLineObservation {
        KMOCRLineObservation(
            text: text,
            confidence: 0.99,
            boundingBox: boundingBox,
            boxForRange: { (range: Range<String.Index>) -> CGRect? in
                let total = CGFloat(max(1, text.count))
                let start = CGFloat(text.distance(from: text.startIndex, to: range.lowerBound))
                let end = CGFloat(text.distance(from: text.startIndex, to: range.upperBound))
                guard end > start else { return nil }
                let originX: CGFloat = boundingBox.minX + boundingBox.width * (start / total)
                let subWidth: CGFloat = boundingBox.width * ((end - start) / total)
                return CGRect(x: originX, y: boundingBox.minY, width: subWidth, height: boundingBox.height)
            }
        )
    }

    private static func proportionalSubRect(of box: CGRect, text: String, substring: String) -> CGRect {
        guard let range = text.range(of: substring) else { return .zero }
        let total = CGFloat(max(1, text.count))
        let start = CGFloat(text.distance(from: text.startIndex, to: range.lowerBound))
        let end = CGFloat(text.distance(from: text.startIndex, to: range.upperBound))
        let originX: CGFloat = box.minX + box.width * (start / total)
        let subWidth: CGFloat = box.width * ((end - start) / total)
        return CGRect(x: originX, y: box.minY, width: subWidth, height: box.height)
    }

    private static func makeSyntheticImage(
        width: Int,
        height: Int,
        draw: (CGContext) -> Void
    ) throws -> CGImage {
        let context = try #require(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        draw(context)
        return try #require(context.makeImage())
    }

    private static func drawTextLine(in context: CGContext, text: String, rect: CGRect, gray: CGFloat) {
        let font = CTFontCreateWithName("Helvetica" as CFString, max(12, rect.height * 0.8), nil)
        let attrs: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: gray, alpha: 1),
        ]
        let attrStr = NSAttributedString(string: text, attributes: attrs)
        let line = CTLineCreateWithAttributedString(attrStr)
        context.saveGState()
        context.textPosition = CGPoint(x: rect.minX, y: rect.minY + rect.height * 0.2)
        CTLineDraw(line, context)
        context.restoreGState()
    }

    private static func pixelRectToVisionNormalized(_ rect: CGRect, imageWidth: Int, imageHeight: Int) -> CGRect {
        let imgW = CGFloat(imageWidth)
        let imgH = CGFloat(imageHeight)
        return CGRect(
            x: rect.minX / imgW,
            y: rect.minY / imgH,
            width: rect.width / imgW,
            height: rect.height / imgH
        )
    }
}
