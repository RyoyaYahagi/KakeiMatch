import CoreGraphics
import CoreText
import Foundation
import ImageIO
import Testing
import Vision
@testable import KakeiMatchCore

/// Unit test suite for PR-6 (画素ベースのバーコード検出フォールバック):
/// - Low-contrast / stripes-only 1D barcode detection when Vision returns no barcodes
/// - QR code 3-corner finder pattern detection when Vision returns no barcodes
/// - False-positive suppression on text-only receipts, horizontal rules, and solid black bars
/// - Non-duplication against existing Vision barcode/OCR detections and Pass 1+ skip (`allowRedetection: false`)
struct KMPixelBarcodeFallbackTests {

    @Test
    func detectFindsLowContrastStriped1DBarcodeWhenVisionFindsNone() async throws {
        let width = 800
        let height = 1000
        let headerPx = CGRect(x: 60, y: 880, width: 420, height: 28)
        let barcodePx = CGRect(x: 160, y: 240, width: 440, height: 90)

        let image = try Self.makeSyntheticImage(width: width, height: height) { context in
            // Paper background slightly off-white (0.86), barcode bars faint gray (0.74) -> contrast ~30 gray levels.
            context.setFillColor(gray: 0.86, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            Self.drawTextLikeInkLine(in: context, rect: headerPx)
            Self.drawStriped1DBarcode(in: context, rect: barcodePx, barGray: 0.74)
        }

        let headerObs = KMOCRLineObservation(
            text: "Synthetic Store 2026/12/09 TEL 03-0000-0000",
            confidence: 0.99,
            boundingBox: Self.pixelRectToVisionNormalized(headerPx, imageWidth: width, imageHeight: height)
        )

        let detection = try await KMVisionRedactor.detect(
            image,
            allowRedetection: true,
            recognizeText: { _ in [headerObs] },
            detectBarcodes: { _, _ in [] }
        )

        let barcodeNorm = Self.pixelRectToVisionNormalized(barcodePx, imageWidth: width, imageHeight: height)
        let barcodeRegions = zip(detection.regions, detection.regionRules).compactMap { rect, rule in
            rule == .barcode ? rect : nil
        }
        #expect(!barcodeRegions.isEmpty, "Expected pixel barcode fallback to detect low-contrast 1D stripes")
        #expect(barcodeRegions.contains { Self.coverageRatio(mask: $0, target: barcodeNorm) >= 0.80 })
    }

    @Test
    func detectFindsStripesOnly1DBarcodeWithoutHRIWhenVisionFindsNone() async throws {
        let width = 800
        let height = 800
        let barcodePx = CGRect(x: 180, y: 300, width: 420, height: 80)

        let image = try Self.makeSyntheticImage(width: width, height: height) { context in
            Self.drawStriped1DBarcode(in: context, rect: barcodePx, barGray: 0.15)
        }

        let detection = try await KMVisionRedactor.detect(
            image,
            allowRedetection: true,
            recognizeText: { _ in [] },
            detectBarcodes: { _, _ in [] }
        )

        let barcodeNorm = Self.pixelRectToVisionNormalized(barcodePx, imageWidth: width, imageHeight: height)
        let barcodeRegions = zip(detection.regions, detection.regionRules).compactMap { rect, rule in
            rule == .barcode ? rect : nil
        }
        #expect(!barcodeRegions.isEmpty, "Expected pixel barcode fallback to detect stripes-only 1D barcode")
        #expect(barcodeRegions.contains { Self.coverageRatio(mask: $0, target: barcodeNorm) >= 0.80 })
    }

    @Test
    func detectFindsLowContrastQRCodeFinderPatternsWhenVisionFindsNone() async throws {
        let width = 800
        let height = 900
        let headerPx = CGRect(x: 60, y: 780, width: 420, height: 28)
        let qrSize: CGFloat = 180
        let qrPx = CGRect(x: 310, y: 180, width: qrSize, height: qrSize)

        let image = try Self.makeSyntheticImage(width: width, height: height) { context in
            context.setFillColor(gray: 0.88, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            Self.drawTextLikeInkLine(in: context, rect: headerPx)
            Self.drawSyntheticQRCode(in: context, rect: qrPx, moduleGray: 0.72)
        }

        let headerObs = KMOCRLineObservation(
            text: "Synthetic Store 2026/12/09",
            confidence: 0.99,
            boundingBox: Self.pixelRectToVisionNormalized(headerPx, imageWidth: width, imageHeight: height)
        )

        let detection = try await KMVisionRedactor.detect(
            image,
            allowRedetection: true,
            recognizeText: { _ in [headerObs] },
            detectBarcodes: { _, _ in [] }
        )

        let qrNorm = Self.pixelRectToVisionNormalized(qrPx, imageWidth: width, imageHeight: height)
        let barcodeRegions = zip(detection.regions, detection.regionRules).compactMap { rect, rule in
            rule == .barcode ? rect : nil
        }
        #expect(!barcodeRegions.isEmpty, "Expected pixel barcode fallback to detect QR finder patterns")
        #expect(barcodeRegions.contains { Self.coverageRatio(mask: $0, target: qrNorm) >= 0.80 })
    }

    @Test
    func redactWithDiagnosticsMasksStripesOnlyBarcodeThatRealVisionMisses() async throws {
        let width = 800
        let height = 1000
        let headerPx = CGRect(x: 60, y: 880, width: 520, height: 32)
        let itemPx = CGRect(x: 60, y: 760, width: 420, height: 32)
        let barcodePx = CGRect(x: 160, y: 240, width: 440, height: 84)

        let jpegData = try Self.makeSyntheticJPEG(width: width, height: height) { context in
            // Faint gray stripes without quiet-zone/start-stop patterns so Apple Vision cannot decode it.
            context.setFillColor(gray: 0.90, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            Self.drawTextLine(
                in: context,
                text: "Synthetic Receipt 2026/12/09 12:34",
                rect: headerPx,
                gray: 0.1
            )
            Self.drawTextLine(
                in: context,
                text: "Apple Juice 150 yen",
                rect: itemPx,
                gray: 0.1
            )
            Self.drawStriped1DBarcode(in: context, rect: barcodePx, barGray: 0.78)
        }

        // Confirm real Vision barcode detector finds nothing on this synthetic image.
        let source = try #require(CGImageSourceCreateWithData(jpegData as CFData, nil))
        let cgImage = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let visionBarcodes = try await DetectBarcodesRequest().perform(on: cgImage)
        #expect(visionBarcodes.isEmpty, "Fixture should not be decoded by Vision itself")

        let outcome = try await KMVisionRedactor.redactWithDiagnostics(jpegData)
        #expect(outcome.diagnostics.stopReason == nil)
        #expect(outcome.diagnostics.maskRules.contains { $0.contains(.barcode) })

        let result = try #require(outcome.result)
        let outSource = try #require(CGImageSourceCreateWithData(result.data as CFData, nil))
        let rendered = try #require(CGImageSourceCreateImageAtIndex(outSource, 0, nil))
        #expect(try Self.darkFraction(rendered, region: barcodePx) >= 0.95)
    }

    @Test
    func detectDoesNotFalsePositiveOnTextLinesHorizontalRulesOrSolidBars() async throws {
        let width = 800
        let height = 1000
        let line1Px = CGRect(x: 60, y: 840, width: 520, height: 28)
        let line2Px = CGRect(x: 60, y: 760, width: 480, height: 28)
        let line3Px = CGRect(x: 60, y: 680, width: 500, height: 28)
        let rulePx = CGRect(x: 40, y: 600, width: 720, height: 6)
        let dashedRulePx = CGRect(x: 40, y: 540, width: 720, height: 4)
        let solidBarPx = CGRect(x: 60, y: 420, width: 560, height: 36)
        let smallDigitsPx = CGRect(x: 60, y: 300, width: 360, height: 22)

        let image = try Self.makeSyntheticImage(width: width, height: height) { context in
            Self.drawTextLine(in: context, text: "SYNTHETIC MARKET TOKYO", rect: line1Px, gray: 0.1)
            Self.drawTextLine(in: context, text: "COFFEE BEANS 580 YEN", rect: line2Px, gray: 0.1)
            Self.drawTextLine(in: context, text: "MILK 220 YEN SUBTOTAL 800", rect: line3Px, gray: 0.1)
            context.setFillColor(gray: 0.1, alpha: 1)
            context.fill(rulePx)
            for x in stride(from: Int(dashedRulePx.minX), to: Int(dashedRulePx.maxX), by: 16) {
                context.fill(CGRect(x: x, y: Int(dashedRulePx.minY), width: 10, height: Int(dashedRulePx.height)))
            }
            context.fill(solidBarPx)
            Self.drawTextLikeInkLine(in: context, rect: smallDigitsPx)
        }

        // Simulate OCR missing some lines (empty OCR) to ensure pixel detector itself rejects text/rules/bars.
        let detection = try await KMVisionRedactor.detect(
            image,
            allowRedetection: true,
            recognizeText: { _ in [] },
            detectBarcodes: { _, _ in [] }
        )

        let barcodeRegions = zip(detection.regions, detection.regionRules).compactMap { rect, rule in
            rule == .barcode ? rect : nil
        }
        #expect(barcodeRegions.isEmpty, "Expected no barcode false positives on text-only / ruled image, got \(barcodeRegions)")
    }

    @Test
    func detectSkipsPixelBarcodeFallbackWhenAllowRedetectionIsFalse() async throws {
        let width = 800
        let height = 800
        let barcodePx = CGRect(x: 180, y: 300, width: 420, height: 80)

        let image = try Self.makeSyntheticImage(width: width, height: height) { context in
            Self.drawStriped1DBarcode(in: context, rect: barcodePx, barGray: 0.15)
        }

        let detection = try await KMVisionRedactor.detect(
            image,
            allowRedetection: false,
            recognizeText: { _ in [] },
            detectBarcodes: { _, _ in [] }
        )

        #expect(detection.regions.isEmpty)
    }

    @Test
    func detectDoesNotDuplicateVisionDetectedBarcode() async throws {
        let width = 800
        let height = 800
        let barcodePx = CGRect(x: 180, y: 300, width: 420, height: 80)
        let barcodeNorm = Self.pixelRectToVisionNormalized(barcodePx, imageWidth: width, imageHeight: height)

        let image = try Self.makeSyntheticImage(width: width, height: height) { context in
            Self.drawStriped1DBarcode(in: context, rect: barcodePx, barGray: 0.15)
        }

        let detection = try await KMVisionRedactor.detect(
            image,
            allowRedetection: true,
            recognizeText: { _ in [] },
            detectBarcodes: { _, _ in [(rect: barcodeNorm, symbology: .code128)] }
        )

        let barcodeRegions = zip(detection.regions, detection.regionRules).compactMap { rect, rule in
            rule == .barcode ? rect : nil
        }
        #expect(barcodeRegions.count == 1)
    }

    // MARK: - Helpers

    private static func makeSyntheticImage(width: Int, height: Int, draw: (CGContext) -> Void) throws -> CGImage {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let context = try #require(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        draw(context)
        return try #require(context.makeImage())
    }

    private static func makeSyntheticJPEG(width: Int, height: Int, draw: (CGContext) -> Void) throws -> Data {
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

    /// Draws alternating vertical stripes of varying bar widths (2..6px) inside `rect`.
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

    /// Draws a synthetic QR-like symbol with 3 7x7-module 1:1:3:1:1 finder patterns and interior data modules.
    private static func drawSyntheticQRCode(in context: CGContext, rect: CGRect, moduleGray: CGFloat) {
        let modules = 21
        let m = rect.width / CGFloat(modules)
        let bgGray: CGFloat = 0.88

        func drawFinder(originCol: Int, originRowFromBottom: Int) {
            let ox = rect.minX + CGFloat(originCol) * m
            let oy = rect.minY + CGFloat(originRowFromBottom) * m
            context.setFillColor(gray: moduleGray, alpha: 1)
            context.fill(CGRect(x: ox, y: oy, width: 7 * m, height: 7 * m))
            context.setFillColor(gray: bgGray, alpha: 1)
            context.fill(CGRect(x: ox + m, y: oy + m, width: 5 * m, height: 5 * m))
            context.setFillColor(gray: moduleGray, alpha: 1)
            context.fill(CGRect(x: ox + 2 * m, y: oy + 2 * m, width: 3 * m, height: 3 * m))
        }

        // Top-left, top-right, bottom-left in bottom-left origin coordinates.
        drawFinder(originCol: 0, originRowFromBottom: modules - 7)
        drawFinder(originCol: modules - 7, originRowFromBottom: modules - 7)
        drawFinder(originCol: 0, originRowFromBottom: 0)

        // Interior pseudo-random data modules.
        context.setFillColor(gray: moduleGray, alpha: 1)
        for row in 0..<modules {
            for col in 0..<modules {
                let inTopLeft = col < 8 && row >= modules - 8
                let inTopRight = col >= modules - 8 && row >= modules - 8
                let inBottomLeft = col < 8 && row < 8
                if inTopLeft || inTopRight || inBottomLeft { continue }
                if (row * 7 + col * 11) % 3 == 0 {
                    context.fill(CGRect(
                        x: rect.minX + CGFloat(col) * m,
                        y: rect.minY + CGFloat(row) * m,
                        width: m,
                        height: m
                    ))
                }
            }
        }
    }

    private static func drawTextLikeInkLine(in context: CGContext, rect: CGRect) {
        context.setFillColor(gray: 0.08, alpha: 1)
        let glyphWidth: CGFloat = 12
        let strideStep: CGFloat = 22
        var x = rect.minX
        while x + glyphWidth <= rect.maxX {
            context.fill(CGRect(x: x, y: rect.minY, width: glyphWidth, height: rect.height))
            x += strideStep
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
