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
    /// With `cropsDirectory`, the sensitive regions of each masked image are written there as crops; the report is the same either way.
    public static func run(directory: URL, samples: [EvalSample], diagnostics: Bool,
                           cropsDirectory: URL? = nil) async throws -> EvalAccumulator {
        var accumulator = EvalAccumulator()
        try await redact(directory: directory, samples: samples, diagnostics: diagnostics, cropsDirectory: cropsDirectory) { sample, outcome in
            accumulator.add(sample, outcome)
        }
        return accumulator
    }

    /// Calibrates Δ on the sets of `known` (design §1.5). Only the luminance counts of each sensitive region are kept, never the images.
    /// The result is a separate report from the scoring: it gates nothing.
    public static func calibrate(directory: URL, samples: [EvalSample], known: EvalKnownRegions,
                                 knownSHA256: String) async throws -> EvalCalibrationReport {
        var regions: [EvalInkCalibration.Region] = []
        try await redact(directory: directory, samples: samples, diagnostics: false) { sample, outcome in
            // A stopped sample has no sensitive region that leaks, so it has nothing to calibrate.
            guard outcome.stop == nil, let luminance = outcome.luminance else { return }
            let map = EvalInkMap(luminance: luminance, masks: outcome.masks)
            for (index, region) in sample.sensitive.enumerated() {
                let box = region.orientedBox
                let range = EvalInkMap.rangePixelRegion(of: box, in: luminance)
                let profile = range.map { map.profile(of: $0) } ?? .empty
                let strict = box.isRotated
                    ? profile.allMasked
                    : EvalGeometry.covered(box.rect, by: outcome.masks)
                regions.append(EvalInkCalibration.Region(
                    id: EvalRegionID(file: sample.file, index: index),
                    strictlyCovered: strict,
                    ink: profile
                ))
            }
        }
        return try EvalInkCalibration.calibrate(known: known, knownSHA256: knownSHA256, regions: regions)
    }

    /// Redacts each sample in order and hands its outcome to `consume`.
    private static func redact(directory: URL, samples: [EvalSample], diagnostics: Bool, cropsDirectory: URL? = nil,
                               _ consume: (EvalSample, EvalOutcome) -> Void) async throws {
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
            // Written after the timing, so the crops do not count as redaction time. A stopped sample has no masked image.
            if let cropsDirectory, let masked = outcome.result?.data {
                let boxes = sample.sensitive.enumerated().map { (index: $0.offset, box: $0.element.orientedBox) }
                let failed = EvalCrops.write(masked: masked, file: sample.file, boxes: boxes, into: cropsDirectory)
                if !failed.isEmpty {
                    // Not part of the report (its format does not change); the operator sees it on standard error.
                    FileHandle.standardError.write(Data("crops not written: \(failed.joined(separator: " "))\n".utf8))
                }
            }

            let stop = outcome.diagnostics.stopReason.map(Self.mapStopReason)
            // A sample that was not stopped must be measured by ink, so an unreadable input is an error, not a silent fallback.
            if stop == nil, luminance == nil { throw CocoaError(.fileReadCorruptFile) }
            var lines: [(text: String, confidence: Float)] = []
            if diagnostics {
                lines = try await recognize(data)
            }
            consume(
                sample,
                EvalOutcome(
                    stop: stop,
                    masks: outcome.result?.masks ?? [],
                    finalText: outcome.result?.finalText ?? [],
                    seconds: seconds,
                    ocrConfidences: lines.map { $0.confidence },
                    acceptedPass: diagnostics ? outcome.diagnostics.acceptedPass : nil,
                    luminance: luminance,
                    maskRules: diagnostics ? Self.ruleIdentifiers(outcome.diagnostics.maskRules) : nil,
                    renderedMasks: diagnostics ? outcome.diagnostics.renderedMasks : nil,
                    detectionFailure: Self.detectionFailure(outcome.diagnostics)
                )
            )
        }
    }

    /// Keeps only the rule identifiers (their raw values), so the scoring never sees a receipt string.
    private static func ruleIdentifiers(_ masks: [Set<KMRedactionRule>]) -> [Set<String>] {
        masks.map { rules in Set(rules.map { $0.rawValue }) }
    }

    /// The error the redactor kept for a `detection_error` stop, in the report's form. Nil for any other stop.
    static func detectionFailure(_ diagnostics: KMVisionRedactor.Diagnostics) -> EvalDetectionFailure? {
        guard let failure = diagnostics.detectionFailure else { return nil }
        return EvalDetectionFailure(
            errorType: failure.typeName,
            domain: failure.domain,
            code: failure.code,
            description: failure.localizedDescription,
            ocrPasses: diagnostics.ocrPasses
        )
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
