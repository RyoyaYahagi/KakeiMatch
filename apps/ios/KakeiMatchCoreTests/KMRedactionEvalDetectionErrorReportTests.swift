import CoreGraphics
import Foundation
import ImageIO
import Testing
@testable import KakeiMatchCore
@testable import KMReceiptRedactionEvalKit

/// The error a replaced detector throws, so a `detection_error` stop has a known cause to report.
enum KMSyntheticDetectionFailure: Error {
    case textRequest
    case barcodeRequest
}

struct KMRedactionEvalDetectionErrorReportTests {
    private static let groundTruth = #"""
    [{"file": "a.jpg",
      "fields": [{"kind": "total", "text": "1200"}, {"kind": "date", "text": "2026/11/24"},
                 {"kind": "merchant", "text": "Market"}, {"kind": "item", "text": "Apples"}],
      "sensitive": []}]
    """#

    /// A plain white JPEG. The detector is replaced in these tests, so the picture only has to decode.
    private static func blankJPEG() throws -> Data {
        let context = try #require(CGContext(
            data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try #require(context.makeImage()), nil)
        try #require(CGImageDestinationFinalize(destination))
        return data as Data
    }

    /// A detection error reaches the per-sample record with what the error was; the stop tally is what it was before.
    @Test
    func detectionErrorReachesThePerSampleReport() async throws {
        let error = KMSyntheticDetectionFailure.barcodeRequest
        let outcome = try await KMVisionRedactor.redactWithDiagnostics(try Self.blankJPEG()) { _ in throw error }
        let failure = try #require(EvalRunner.detectionFailure(outcome.diagnostics))
        #expect(failure.errorType.hasSuffix("KMSyntheticDetectionFailure"))
        #expect(failure.code == (error as NSError).code)
        #expect(failure.ocrPasses == 1)

        let samples = try EvalGroundTruth.decode(Data(Self.groundTruth.utf8))
        var accumulator = EvalAccumulator()
        accumulator.add(samples[0], EvalOutcome(stop: .detectionError, masks: [], finalText: [], seconds: 1,
                                                detectionFailure: failure))
        let report = accumulator.finish(includeSamples: true)
        #expect(report.stopReasons == ["detection_error": 1])
        #expect(report.perSample?.first?.detectionFailure == failure)
        let json = String(decoding: try JSONEncoder().encode(report), as: UTF8.self)
        #expect(json.contains("\"detectionFailure\""))
        #expect(json.contains("\"errorType\""))
    }
}
