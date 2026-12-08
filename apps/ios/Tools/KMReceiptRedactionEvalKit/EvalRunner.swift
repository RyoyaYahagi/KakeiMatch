#if canImport(Vision)
import CoreGraphics
import Foundation
import KakeiMatchCore

/// Runs `KMVisionRedactor` over GT samples (macOS only: Vision is required).
public enum EvalRunner {
    /// Caps parallel Vision OCR tasks so CI runners do not oversubscribe CPU or memory.
    public static var defaultBatchConcurrency: Int {
        max(1, min(4, ProcessInfo.processInfo.activeProcessorCount))
    }

    /// Redacts every sample and scores it. A redactor stop is recorded with its reason; any other error propagates and aborts the run.
    /// Defaults to serial execution so CLI `p95Seconds` latency gates are unaffected by CPU contention.
    /// With `diagnostics`, each image also records acceptance pass counts and the pass 0 OCR confidences the redactor already read (no second OCR).
    /// With `cropsDirectory`, the sensitive regions of each masked image are written there as crops; the report is the same either way.
    public static func run(directory: URL, samples: [EvalSample], diagnostics: Bool,
                           cropsDirectory: URL? = nil, inkDelta: Int = EvalInk.delta,
                           maxConcurrency: Int = 1) async throws -> EvalAccumulator {
        try EvalInk.validateDelta(inkDelta)
        var accumulator = EvalAccumulator(inkDelta: inkDelta)
        try await redact(directory: directory, samples: samples, diagnostics: diagnostics, cropsDirectory: cropsDirectory,
                         maxConcurrency: maxConcurrency) { sample, outcome in
            accumulator.add(sample, outcome)
        }
        return accumulator
    }

    /// Calibrates Δ on the sets of `known` (design §1.5). Only the luminance counts of each sensitive region are kept, never the images.
    /// The result is a separate report from the scoring: it gates nothing.
    /// When `inkDelta` is provided, only that Δ is evaluated instead of the 16...64 step-4 sweep.
    public static func calibrate(directory: URL, samples: [EvalSample], known: EvalKnownRegions,
                                 knownSHA256: String, inkDelta: Int? = nil,
                                 maxConcurrency: Int = defaultBatchConcurrency) async throws -> EvalCalibrationReport {
        if let inkDelta {
            try EvalInk.validateDelta(inkDelta)
        }
        var regions: [EvalInkCalibration.Region] = []
        try await redact(directory: directory, samples: samples, diagnostics: false, maxConcurrency: maxConcurrency) { sample, outcome in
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
        return try EvalInkCalibration.calibrate(known: known, knownSHA256: knownSHA256, regions: regions, inkDelta: inkDelta)
    }

    /// Redacts samples with bounded concurrency and delivers outcomes in input order for deterministic reports.
    private static func redact(directory: URL, samples: [EvalSample], diagnostics: Bool, cropsDirectory: URL? = nil,
                               maxConcurrency: Int,
                               _ consume: (EvalSample, EvalOutcome) -> Void) async throws {
        let concurrency = max(1, maxConcurrency)
        if concurrency == 1 || samples.count <= 1 {
            for sample in samples {
                let outcome = try await evaluateSample(directory: directory, sample: sample, diagnostics: diagnostics, cropsDirectory: cropsDirectory)
                consume(sample, outcome)
            }
            return
        }

        var outcomes = Array<EvalOutcome?>(repeating: nil, count: samples.count)
        try await withThrowingTaskGroup(of: (Int, EvalOutcome).self) { group in
            var nextIndex = 0
            while nextIndex < min(concurrency, samples.count) {
                let index = nextIndex
                let sample = samples[index]
                group.addTask {
                    (index, try await Self.evaluateSample(directory: directory, sample: sample, diagnostics: diagnostics, cropsDirectory: cropsDirectory))
                }
                nextIndex += 1
            }
            while let (index, outcome) = try await group.next() {
                outcomes[index] = outcome
                if nextIndex < samples.count {
                    let index = nextIndex
                    let sample = samples[index]
                    group.addTask {
                        (index, try await Self.evaluateSample(directory: directory, sample: sample, diagnostics: diagnostics, cropsDirectory: cropsDirectory))
                    }
                    nextIndex += 1
                }
            }
        }
        for (index, outcome) in outcomes.enumerated() {
            if let outcome {
                consume(samples[index], outcome)
            }
        }
    }

    private static func evaluateSample(directory: URL, sample: EvalSample, diagnostics: Bool,
                                       cropsDirectory: URL?) async throws -> EvalOutcome {
        guard let file = URL(string: sample.file, relativeTo: directory),
              file.isFileURL, file.standardizedFileURL.path.hasPrefix(directory.standardizedFileURL.path + "/") else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let data = try Data(contentsOf: file)
        let luminance = EvalImageLuminance.read(data)
        let clock = ContinuousClock()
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
        return EvalOutcome(
            stop: stop,
            masks: outcome.result?.masks ?? [],
            finalText: outcome.result?.finalText ?? [],
            seconds: seconds,
            ocrConfidences: diagnostics ? outcome.diagnostics.initialOCRConfidences : [],
            acceptedPass: diagnostics ? outcome.diagnostics.acceptedPass : nil,
            luminance: luminance,
            maskRules: diagnostics ? Self.ruleIdentifiers(outcome.diagnostics.maskRules) : nil,
            renderedMasks: diagnostics ? outcome.diagnostics.renderedMasks : nil,
            detectionFailure: Self.detectionFailure(outcome.diagnostics)
        )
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
}
#endif
