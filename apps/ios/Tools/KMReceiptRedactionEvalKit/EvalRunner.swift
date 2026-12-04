#if canImport(Vision)
import CoreGraphics
import Foundation
import ImageIO
import KakeiMatchCore
import Vision

/// Runs `KMVisionRedactor` over GT samples (macOS only: Vision is required).
public enum EvalRunner {
    /// Redacts every sample and scores it. A redactor stop is recorded with its reason; any other error propagates and aborts the run.
    /// With `diagnostics`, each image also records acceptance pass counts and goes through an OCR pass of its own (not timed) for confidences.
    public static func run(directory: URL, samples: [EvalSample], diagnostics: Bool) async throws -> EvalAccumulator {
        var accumulator = EvalAccumulator()
        let clock = ContinuousClock()
        for sample in samples {
            guard let file = URL(string: sample.file, relativeTo: directory),
                  file.isFileURL, file.standardizedFileURL.path.hasPrefix(directory.standardizedFileURL.path + "/") else {
                throw CocoaError(.fileReadCorruptFile)
            }
            let data = try Data(contentsOf: file)
            let luminance = EvalImageLuminance.read(data)
            let start = clock.now
            let outcome = try await KMVisionRedactor.redactWithDiagnostics(data)
            let elapsed = (clock.now - start).components
            let seconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18

            let stop = outcome.diagnostics.stopReason.map(Self.mapStopReason)
            // A sample that was not stopped must be measured by ink, so an unreadable input is an error, not a silent fallback.
            if stop == nil, luminance == nil { throw CocoaError(.fileReadCorruptFile) }
            var lines: [(text: String, confidence: Float)] = []
            if diagnostics {
                lines = try await recognize(data)
            }
            accumulator.add(
                sample,
                EvalOutcome(
                    stop: stop,
                    masks: outcome.result?.masks ?? [],
                    finalText: outcome.result?.finalText ?? [],
                    seconds: seconds,
                    ocrConfidences: lines.map { $0.confidence },
                    acceptedPass: diagnostics ? outcome.diagnostics.acceptedPass : nil,
                    luminance: luminance
                )
            )
        }
        return accumulator
    }

    private static func mapStopReason(_ reason: KMVisionRedactor.StopReason) -> EvalStopReason {
        switch reason {
        case .inputRejected: return .inputRejected
        case .unreadable: return .unreadable
        case .residualSensitive: return .residualSensitive
        case .pixelGateFailed: return .pixelGateFailed
        case .oversize: return .oversize
        case .detectionError: return .detectionError
        }
    }

    /// Recognizes text the way the redactor does, on the image as given (the redactor re-encodes it first).
    private static func recognize(_ data: Data) async throws -> [(text: String, confidence: Float)] {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
              let width = properties[kCGImagePropertyPixelWidth as String] as? Int,
              let height = properties[kCGImagePropertyPixelHeight as String] as? Int,
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: max(width, height),
              ] as CFDictionary) else { return [] }
        var request = RecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = [Locale.Language(identifier: "ja-JP"), Locale.Language(identifier: "en-US")]
        request.usesLanguageCorrection = false
        let observations = try await request.perform(on: image)
        return observations.compactMap { $0.topCandidates(1).first }.map { (text: $0.string, confidence: $0.confidence) }
    }
}
#endif
