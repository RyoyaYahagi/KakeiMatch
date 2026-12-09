import CoreGraphics
import CoreText
import Foundation
import Testing
@testable import KakeiMatchCore

/// Red-first test suite for Issue #548 (isolated phone number masking retry):
/// 1. Second-pass `usesLanguageCorrection = false` OCR on phone-anchor regions to recover truncated digits
/// 2. Same-line fragmented phone token concatenation with lookalikes and gap handling,
///    masking only character ranges (`boundingBox(for:)`) so adjacent kept fields stay untouched
struct KMReceiptPostprocessPhoneTests {

    @Test
    func phoneAnchorSecondPassRecoversTruncatedDigitsAndMasksCharacterRangeOnly() async throws {
        let width = 900
        let height = 1000
        let phoneLinePx = CGRect(x: 60, y: 820, width: 760, height: 30)
        let itemLinePx = CGRect(x: 60, y: 620, width: 400, height: 30)

        let image = try Self.makeSyntheticImage(width: width, height: height) { context in
            Self.drawTextLine(in: context, text: "ShopAlpha TEL 03-1234-5678 2026/12/09", rect: phoneLinePx, gray: 0.08)
            Self.drawTextLine(in: context, text: "Coffee 380 yen", rect: itemLinePx, gray: 0.08)
        }

        let fullLineText = "ShopAlpha TEL 03-1234-5678 2026/12/09"
        let truncatedText = "ShopAlpha TEL 03-1234"
        let phoneLineNorm = Self.pixelRectToVisionNormalized(phoneLinePx, imageWidth: width, imageHeight: height)
        let itemLineNorm = Self.pixelRectToVisionNormalized(itemLinePx, imageWidth: width, imageHeight: height)

        // Expected character-level sub-boxes on the full line (proportional to character offsets).
        let merchantNorm = Self.proportionalSubRect(of: phoneLineNorm, text: fullLineText, substring: "ShopAlpha")
        let fullPhoneNorm = Self.proportionalSubRect(of: phoneLineNorm, text: fullLineText, substring: "03-1234-5678")
        let trailingDigitsNorm = Self.proportionalSubRect(of: phoneLineNorm, text: fullLineText, substring: "-5678")
        let dateNorm = Self.proportionalSubRect(of: phoneLineNorm, text: fullLineText, substring: "2026/12/09")

        // Truncated Pass 0 box covers only the left portion of the line.
        let truncatedWidth: CGFloat = phoneLineNorm.width * CGFloat(truncatedText.count) / CGFloat(fullLineText.count)
        let truncatedNorm = CGRect(
            x: phoneLineNorm.minX,
            y: phoneLineNorm.minY,
            width: truncatedWidth,
            height: phoneLineNorm.height
        )

        let callCounter = CounterBox()
        let detection = try await KMVisionRedactor.detect(
            image,
            allowRedetection: true,
            recognizeText: { target in
                let call = callCounter.increment()
                if call == 1 {
                    // Pass 0 full-page OCR: truncates "-5678" on the TEL line.
                    return [
                        Self.makeProportionalObservation(text: truncatedText, boundingBox: truncatedNorm),
                        Self.makeProportionalObservation(text: "Coffee 380 yen", boundingBox: itemLineNorm),
                    ]
                }
                // Second-pass OCR on the cropped anchor strip recovers the full phone line.
                let targetW = CGFloat(target.width)
                let cropBox = CGRect(
                    x: phoneLinePx.minX / targetW,
                    y: 0.35,
                    width: phoneLinePx.width / targetW,
                    height: 0.30
                )
                return [
                    Self.makeProportionalObservation(text: fullLineText, boundingBox: cropBox),
                ]
            },
            detectBarcodes: { _, _ in [] }
        )

        #expect(callCounter.value >= 2, "Expected second-pass OCR to run on the TEL anchor region")

        let phoneRuleSet: Set<KMRedactionRule> = [.phone, .labelInline, .labelSameLine]
        let phoneMasks: [CGRect] = zip(detection.regions, detection.regionRules).compactMap { rect, rule in
            phoneRuleSet.contains(rule) ? rect : nil
        }
        // The previously truncated "-5678" digits must now be covered.
        let tailCovered = phoneMasks.contains { Self.coverageRatio(mask: $0, target: trailingDigitsNorm) >= 0.80 }
        let fullCovered = Self.unionCoverageRatio(masks: phoneMasks, target: fullPhoneNorm) >= 0.90
        #expect(
            tailCovered || fullCovered,
            "Second-pass OCR must recover and mask the truncated trailing phone digits"
        )
        // Merchant name and date on the same line must remain untouched (character-range masking, not whole-line).
        #expect(
            detection.regions.allSatisfy { $0.intersection(merchantNorm).isEmpty },
            "Character-range phone mask must not cover merchant name on the same line"
        )
        #expect(
            detection.regions.allSatisfy { $0.intersection(dateNorm).isEmpty },
            "Character-range phone mask must not cover date on the same line"
        )
    }

    @Test
    func fragmentedSameLinePhoneWithLookalikesAndGapMasksCharacterRangesOnly() throws {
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

        // Both "O3-1234" and "5678" must be masked.
        #expect(
            Self.unionCoverageRatio(masks: detected.regions, target: obs1Box) >= 0.90,
            "Expected area-code+exchange fragment 'O3-1234' to be masked"
        )
        #expect(
            Self.unionCoverageRatio(masks: detected.regions, target: digits5678Norm) >= 0.90,
            "Expected trailing phone fragment '5678' across gap to be masked by character range"
        )
        // Merchant name on left and registration number on right must stay completely unmasked.
        #expect(
            detected.regions.allSatisfy { $0.intersection(merchantNorm).isEmpty },
            "Phone mask must not cover merchant name on the same line"
        )
        #expect(
            detected.regions.allSatisfy { $0.intersection(regNoNorm).isEmpty },
            "Phone mask must not cover registration number on the same line"
        )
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

    private static func coverageRatio(mask: CGRect, target: CGRect) -> CGFloat {
        let inter = mask.intersection(target)
        guard !inter.isNull, !inter.isEmpty, target.width > 0, target.height > 0 else { return 0 }
        return (inter.width * inter.height) / (target.width * target.height)
    }

    private static func unionCoverageRatio(masks: [CGRect], target: CGRect) -> CGFloat {
        guard target.width > 0, target.height > 0 else { return 0 }
        let samplesX = 20
        let samplesY = 6
        let stepX: CGFloat = target.width / CGFloat(samplesX)
        let stepY: CGFloat = target.height / CGFloat(samplesY)
        var covered = 0
        let total = samplesX * samplesY
        for ix in 0..<samplesX {
            let x: CGFloat = target.minX + (CGFloat(ix) + 0.5) * stepX
            for iy in 0..<samplesY {
                let y: CGFloat = target.minY + (CGFloat(iy) + 0.5) * stepY
                let pt = CGPoint(x: x, y: y)
                if masks.contains(where: { $0.contains(pt) }) {
                    covered += 1
                }
            }
        }
        return CGFloat(covered) / CGFloat(total)
    }
}
