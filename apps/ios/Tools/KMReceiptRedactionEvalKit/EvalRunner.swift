#if canImport(Vision)
import CoreGraphics
import Foundation
import ImageIO
import KakeiMatchCore
import Vision

/// Runs `KMVisionRedactor` over GT samples (macOS only: Vision is required).
public enum EvalRunner {
    /// Same readability bar the redactor applies before it accepts a result.
    private static let minReadableCharacters = 16

    /// Redacts every sample and scores it. A redactor `Failure` is a stop; any other error propagates and aborts the run.
    /// With `diagnostics`, each image also goes through an OCR pass of its own (not timed) to explain stops and record confidences.
    public static func run(directory: URL, samples: [EvalSample], diagnostics: Bool) async throws -> EvalAccumulator {
        var accumulator = EvalAccumulator()
        let clock = ContinuousClock()
        for sample in samples {
            guard let file = URL(string: sample.file, relativeTo: directory),
                  file.isFileURL, file.standardizedFileURL.path.hasPrefix(directory.standardizedFileURL.path + "/") else {
                throw CocoaError(.fileReadCorruptFile)
            }
            let data = try Data(contentsOf: file)
            let start = clock.now
            var result: KMVisionRedactor.Result?
            var stop: EvalStopReason?
            do {
                result = try await KMVisionRedactor.redact(data)
            } catch let failure as KMVisionRedactor.Failure {
                stop = failure.preview == nil ? .inputRejected : .verificationFailed
            }
            let elapsed = (clock.now - start).components
            let seconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
            var lines: [(text: String, confidence: Float)] = []
            if diagnostics {
                lines = try await recognize(data)
                let readable = lines.map { $0.text }.joined().filter { $0.isLetter || $0.isNumber }.count
                if stop == .verificationFailed, readable < minReadableCharacters { stop = .unreadable }
            }
            accumulator.add(sample, EvalOutcome(stop: stop, masks: result?.masks ?? [], finalText: result?.finalText ?? [],
                                                seconds: seconds, ocrConfidences: lines.map { $0.confidence }))
        }
        return accumulator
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
