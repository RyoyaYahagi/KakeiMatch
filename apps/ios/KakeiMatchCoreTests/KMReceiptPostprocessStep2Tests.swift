import CoreGraphics
import CoreImage
import CoreText
import Foundation
import ImageIO
import Testing
import Vision
@testable import KakeiMatchCore

/// Red-first test suite for Issue #548 Step 2 (post-processing improvements):
/// 1. 4-corner quadrilateral barcode masking + asymmetric perpendicular ink-band expansion for collapsed 1D slits
/// 2. Second-pass `usesLanguageCorrection = false` OCR on phone-anchor regions + same-line token concatenation
///    with character-range (`boundingBox(for:)`) masking that preserves adjacent kept fields
struct KMReceiptPostprocessStep2Tests {

    // MARK: - 1. Barcode 4-Corner Quad & Asymmetric Slit Expansion

    @Test
    func tilted1DBarcodeMaskedAlongQuadWithoutCoveringCornerKeptField() async throws {
        let width = 900
        let height = 1100
        let headerPx = CGRect(x: 60, y: 980, width: 520, height: 32)
        // Rotated Code128 barcode centered at (450, 440), tilted +18 degrees.
        let barcodeCenter = CGPoint(x: 450, y: 440)
        let barcodeWidth: CGFloat = 460
        let barcodeHeight: CGFloat = 96
        let angleRad: CGFloat = 18.0 * .pi / 180.0

        // Kept item text placed inside the upper-left dead corner of the tilted barcode's AABB,
        // clearly outside the tilted barcode quad itself.
        let cornerKeptPx = CGRect(x: 225, y: 505, width: 150, height: 28)

        let code128Image = try Self.makeCode128CGImage(payload: "4901234567894")
        let jpegData = try Self.makeSyntheticJPEG(width: width, height: height) { context in
            context.setFillColor(gray: 1.0, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))

            Self.drawTextLine(in: context, text: "Market Sample 2026/12/09 12:34", rect: headerPx, gray: 0.08)
            Self.drawTextLine(in: context, text: "Apple 150 yen", rect: cornerKeptPx, gray: 0.08)

            context.saveGState()
            context.translateBy(x: barcodeCenter.x, y: barcodeCenter.y)
            context.rotate(by: angleRad)
            context.interpolationQuality = .none
            context.draw(
                code128Image,
                in: CGRect(x: -barcodeWidth / 2, y: -barcodeHeight / 2, width: barcodeWidth, height: barcodeHeight)
            )
            context.restoreGState()
        }

        // Confirm real Vision decodes the tilted barcode on this fixture.
        let source = try #require(CGImageSourceCreateWithData(jpegData as CFData, nil))
        let cgImage = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let visionBarcodes = try await DetectBarcodesRequest().perform(on: cgImage)
        #expect(!visionBarcodes.isEmpty, "Fixture tilted Code128 should be decoded by Vision")

        let outcome = try await KMVisionRedactor.redactWithDiagnostics(jpegData)
        #expect(outcome.diagnostics.stopReason == nil)
        let result = try #require(outcome.result)
        let outSource = try #require(CGImageSourceCreateWithData(result.data as CFData, nil))
        let rendered = try #require(CGImageSourceCreateImageAtIndex(outSource, 0, nil))

        // Sample points along the rotated barcode centerline and near top/bottom edges must be masked.
        let cosA = cos(angleRad)
        let sinA = sin(angleRad)
        var maskedSamples = 0
        var totalSamples = 0
        for uFrac in stride(from: -0.44, through: 0.44, by: 0.08) {
            for vFrac in [-0.35, 0.0, 0.35] as [CGFloat] {
                let px = barcodeCenter.x + CGFloat(uFrac) * barcodeWidth * cosA - vFrac * barcodeHeight * sinA
                let py = barcodeCenter.y + CGFloat(uFrac) * barcodeWidth * sinA + vFrac * barcodeHeight * cosA
                let sampleBox = CGRect(x: px - 2, y: py - 2, width: 4, height: 4)
                if try Self.darkFraction(rendered, region: sampleBox) >= 0.90 {
                    maskedSamples += 1
                }
                totalSamples += 1
            }
        }
        #expect(Double(maskedSamples) / Double(totalSamples) >= 0.95, "Expected full tilted barcode coverage")

        // The kept item in the AABB corner must NOT be covered by any mask rect.
        let cornerKeptNorm = Self.pixelRectToVisionNormalized(cornerKeptPx, imageWidth: width, imageHeight: height)
        #expect(
            result.masks.allSatisfy { $0.intersection(cornerKeptNorm).isEmpty },
            "Tilted barcode mask must follow 4-corner quad and not invade kept field in AABB corner"
        )
    }

    @Test
    func collapsedSlit1DBarcodeExpandsAsymmetricallyAcrossBarInkBandOnly() async throws {
        let width = 800
        let height = 1000
        let barcodePx = CGRect(x: 160, y: 260, width: 440, height: 80)
        // Kept text sits just 14px above the top of the barcode.
        let aboveKeptPx = CGRect(x: 160, y: 354, width: 260, height: 28)
        // Simulated Vision collapsed 1D slit: only 6px tall near the top edge (2px from top, 72px from bottom).
        let collapsedSlitPx = CGRect(x: 164, y: 332, width: 432, height: 6)

        let jpegData = try Self.makeSyntheticJPEG(width: width, height: height) { context in
            context.setFillColor(gray: 1.0, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            Self.drawTextLine(in: context, text: "Price 500 yen", rect: aboveKeptPx, gray: 0.08)
            Self.drawStriped1DBarcode(in: context, rect: barcodePx, barGray: 0.05)
        }

        let slitNorm = Self.pixelRectToVisionNormalized(collapsedSlitPx, imageWidth: width, imageHeight: height)
        let keptNorm = Self.pixelRectToVisionNormalized(aboveKeptPx, imageWidth: width, imageHeight: height)

        let passCounter = CounterBox()
        let outcome = try await KMVisionRedactor.redactWithDiagnostics(jpegData) { _, _ in
            let current = passCounter.increment()
            if current == 1 {
                return KMVisionRedactor.Detection(
                    regions: [slitNorm],
                    lines: [slitNorm],
                    text: ["Synthetic Store 2026/12/09 Price 500 yen"],
                    readable: true,
                    protectedRegions: [keptNorm],
                    regionObservationLines: [slitNorm],
                    medianCharHeight: 0.028,
                    regionRules: [.barcode],
                    regionTexts: [""],
                    regionKinds: [.barcode1D]
                )
            }
            return KMVisionRedactor.Detection(
                regions: [],
                lines: [],
                text: ["Synthetic Store 2026/12/09 Price 500 yen"],
                readable: true
            )
        }

        #expect(outcome.diagnostics.stopReason == nil)
        let result = try #require(outcome.result)
        let outSource = try #require(CGImageSourceCreateWithData(result.data as CFData, nil))
        let rendered = try #require(CGImageSourceCreateImageAtIndex(outSource, 0, nil))

        // Bottom half of the 80px barcode (far below the 6px slit) must be fully masked.
        let bottomHalfPx = CGRect(x: 164, y: 262, width: 432, height: 40)
        #expect(
            try Self.darkFraction(rendered, region: bottomHalfPx) >= 0.95,
            "Collapsed 1D barcode slit must expand asymmetrically downward across the full bar ink band"
        )
        // Kept text 14px above the top edge must stay completely unmasked.
        #expect(
            result.masks.allSatisfy { $0.intersection(keptNorm).isEmpty },
            "Asymmetric barcode expansion must stop at the bar ink edge and protect text above"
        )
    }

    // MARK: - 2. Phone Anchor Second-Pass OCR & Character-Range Masking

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
        let truncatedNorm = CGRect(
            x: phoneLineNorm.minX,
            y: phoneLineNorm.minY,
            width: phoneLineNorm.width * CGFloat(truncatedText.count) / CGFloat(fullLineText.count),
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
                let cropBox = CGRect(
                    x: phoneLinePx.minX / CGFloat(target.width),
                    y: 0.35,
                    width: phoneLinePx.width / CGFloat(target.width),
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

    @Test
    func phoneAnchorSecondPassDoesNotTriggerOrOvermaskPlainReceiptLines() async throws {
        let width = 800
        let height = 1000
        let lines: [(String, CGRect)] = [
            ("Shibuya Mart", CGRect(x: 60, y: 880, width: 320, height: 30)),
            ("2026/12/09 14:20", CGRect(x: 60, y: 820, width: 360, height: 28)),
            ("Milk 240 yen", CGRect(x: 60, y: 740, width: 300, height: 28)),
            ("Total 240 yen", CGRect(x: 60, y: 660, width: 300, height: 28)),
            ("登録番号 T1234567890123", CGRect(x: 60, y: 580, width: 460, height: 28)),
        ]

        let image = try Self.makeSyntheticImage(width: width, height: height) { context in
            for (text, rect) in lines {
                Self.drawTextLine(in: context, text: text, rect: rect, gray: 0.08)
            }
        }

        let observations = lines.map { text, rect in
            Self.makeProportionalObservation(
                text: text,
                boundingBox: Self.pixelRectToVisionNormalized(rect, imageWidth: width, imageHeight: height)
            )
        }

        let callCounter = CounterBox()
        let detection = try await KMVisionRedactor.detect(
            image,
            allowRedetection: true,
            recognizeText: { _ in
                _ = callCounter.increment()
                return observations
            },
            detectBarcodes: { _, _ in [] }
        )

        #expect(callCounter.value == 1, "No second-pass phone anchor OCR should run when no phone anchor exists")
        #expect(detection.regions.isEmpty, "Plain receipt with merchant/date/item/total/regNo must produce zero masks")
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
            boxForRange: { range in
                let total = max(1, text.count)
                let start = text.distance(from: text.startIndex, to: range.lowerBound)
                let end = text.distance(from: text.startIndex, to: range.upperBound)
                guard end > start else { return nil }
                return CGRect(
                    x: boundingBox.minX + boundingBox.width * CGFloat(start) / CGFloat(total),
                    y: boundingBox.minY,
                    width: boundingBox.width * CGFloat(end - start) / CGFloat(total),
                    height: boundingBox.height
                )
            }
        )
    }

    private static func proportionalSubRect(of box: CGRect, text: String, substring: String) -> CGRect {
        guard let range = text.range(of: substring) else { return .zero }
        let total = max(1, text.count)
        let start = text.distance(from: text.startIndex, to: range.lowerBound)
        let end = text.distance(from: text.startIndex, to: range.upperBound)
        return CGRect(
            x: box.minX + box.width * CGFloat(start) / CGFloat(total),
            y: box.minY,
            width: box.width * CGFloat(end - start) / CGFloat(total),
            height: box.height
        )
    }

    private static func makeCode128CGImage(payload: String) throws -> CGImage {
        let filter = try #require(CIFilter(name: "CICode128BarcodeGenerator"))
        filter.setValue(Data(payload.utf8), forKey: "inputMessage")
        filter.setValue(7.0, forKey: "inputQuietSpace")
        let output = try #require(filter.outputImage)
        let ciContext = CIContext(options: nil)
        return try #require(ciContext.createCGImage(output, from: output.extent))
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

    private static func makeSyntheticJPEG(
        width: Int,
        height: Int,
        draw: (CGContext) -> Void
    ) throws -> Data {
        let image = try makeSyntheticImage(width: width, height: height, draw: draw)
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(
            destination,
            image,
            [kCGImageDestinationLossyCompressionQuality: 0.95] as CFDictionary
        )
        try #require(CGImageDestinationFinalize(destination))
        return data as Data
    }

    private static func drawStriped1DBarcode(in context: CGContext, rect: CGRect, barGray: CGFloat) {
        context.setFillColor(gray: barGray, alpha: 1)
        let pattern = [3, 2, 5, 2, 2, 4, 3, 6, 2, 3]
        var x = Int(rect.minX)
        var idx = 0
        while x < Int(rect.maxX) {
            let barW = pattern[idx % pattern.count]
            let spaceW = pattern[(idx + 3) % pattern.count]
            if x + barW <= Int(rect.maxX) {
                context.fill(CGRect(x: x, y: Int(rect.minY), width: barW, height: Int(rect.height)))
            }
            x += barW + spaceW
            idx += 1
        }
    }

    private static func drawTextLine(in context: CGContext, text: String, rect: CGRect, gray: CGFloat) {
        let font = CTFontCreateWithName("Helvetica" as CFString, max(12, rect.height * 0.8), nil)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: CGColor(gray: gray, alpha: 1),
        ]
        let attrStr = NSAttributedString(string: text, attributes: attrs)
        let line = CTLineCreateWithAttributedString(attrStr)
        context.saveGState()
        context.textPosition = CGPoint(x: rect.minX, y: rect.minY + rect.height * 0.2)
        CTLineDraw(line, context)
        context.restoreGState()
    }

    private static func pixelRectToVisionNormalized(_ rect: CGRect, imageWidth: Int, imageHeight: Int) -> CGRect {
        CGRect(
            x: rect.minX / CGFloat(imageWidth),
            y: rect.minY / CGFloat(imageHeight),
            width: rect.width / CGFloat(imageWidth),
            height: rect.height / CGFloat(imageHeight)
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
        var covered = 0
        let total = samplesX * samplesY
        for ix in 0..<samplesX {
            let x = target.minX + (CGFloat(ix) + 0.5) / CGFloat(samplesX) * target.width
            for iy in 0..<samplesY {
                let y = target.minY + (CGFloat(iy) + 0.5) / CGFloat(samplesY) * target.height
                let pt = CGPoint(x: x, y: y)
                if masks.contains(where: { $0.contains(pt) }) {
                    covered += 1
                }
            }
        }
        return CGFloat(covered) / CGFloat(total)
    }

    private static func darkFraction(_ image: CGImage, region: CGRect) throws -> Double {
        let slice = try #require(image.cropping(to: CGRect(
            x: region.minX,
            y: CGFloat(image.height) - region.maxY,
            width: region.width,
            height: region.height
        )))
        let count = slice.width * slice.height
        var pixels = [UInt8](repeating: 0, count: count)
        try pixels.withUnsafeMutableBytes { buffer in
            let context = try #require(CGContext(
                data: buffer.baseAddress,
                width: slice.width,
                height: slice.height,
                bitsPerComponent: 8,
                bytesPerRow: slice.width,
                space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGImageAlphaInfo.none.rawValue
            ))
            context.draw(slice, in: CGRect(x: 0, y: 0, width: slice.width, height: slice.height))
        }
        return Double(pixels.filter { $0 < 24 }.count) / Double(count)
    }
}
