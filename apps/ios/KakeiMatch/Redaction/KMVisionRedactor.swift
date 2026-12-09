import CoreGraphics
import Foundation
import ImageIO
import Vision

public enum KMVisionRedactor {
    static let maxUploadBytes = 6 * 1024 * 1024
    static let maxReceiptInputBytes = 20 * 1024 * 1024
    /// A 12 MP original only adds upload time, Vision passes and Worker memory without making print easier to read.
    static let receiptMaxLongEdge = 3200
    private static let maxReceiptPixelDimension = 20_000
    private static let maxReceiptPixelCount: Int64 = 100_000_000
    private static let receiptJPEGQuality: CGFloat = 0.9
    private static let maxResizeAttempts = 12
    private static let pixelGateDarkLumaThreshold: UInt8 = 24
    private static let pixelGateMinDarkFraction: Double = 0.95
    static let inkDelta = 36
    private static let inkMinDepth = 16
    private static let inkDepthShare = 0.5
    private static let inkPaperPercentile = 0.9
    private static let inkFloorPercentile = 0.05

    public struct Failure: Error {
        public let preview: Data?
    }

    public struct Result: Sendable {
        public let data: Data
        public let masks: [CGRect]
        public let finalText: [String]
    }

    public enum StopReason: String, Codable, CaseIterable, Sendable {
        case inputRejected = "input_rejected"
        case unreadable = "unreadable"
        case residualSensitive = "residual_sensitive"
        case pixelGateFailed = "pixel_gate_failed"
        case oversize = "oversize"
        case detectionError = "detection_error"
    }

    /// The error a detection stopped on, as the evaluation reports it. Only `detectionError` stops set it, and the masks never read it:
    /// it exists so that a report can say why a sample stopped.
    public struct DetectionFailure: Sendable, Equatable {
        /// The Swift type of the thrown error, qualified by its module.
        public let typeName: String
        public let domain: String
        public let code: Int
        public let localizedDescription: String

        init(_ error: Error) {
            let nsError = error as NSError
            typeName = String(reflecting: type(of: error))
            domain = nsError.domain
            code = nsError.code
            localizedDescription = nsError.localizedDescription
        }
    }

    public struct Diagnostics: Sendable, Equatable {
        public let acceptedPass: Int?
        public let ocrPasses: Int
        public let stopReason: StopReason?
        /// The rules behind each mask of the last rendered image (accepted or stopped), in the same order as those masks.
        /// Each entry is the set of rules that made the mask, so one mask can carry several rules.
        public let maskRules: [Set<KMRedactionRule>]
        /// The rectangles of the same masks, in the same order as `maskRules`. Geometry only: no text.
        public let renderedMasks: [CGRect]
        /// Pass 0 OCR confidences kept so evaluation diagnostics do not run Vision OCR twice per image.
        public let initialOCRConfidences: [Float]
        public let detectionFailure: DetectionFailure?

        public init(
            acceptedPass: Int?,
            ocrPasses: Int,
            stopReason: StopReason?,
            maskRules: [Set<KMRedactionRule>] = [],
            renderedMasks: [CGRect] = [],
            initialOCRConfidences: [Float] = [],
            detectionFailure: DetectionFailure? = nil
        ) {
            self.acceptedPass = acceptedPass
            self.ocrPasses = ocrPasses
            self.stopReason = stopReason
            self.maskRules = maskRules
            self.renderedMasks = renderedMasks
            self.initialOCRConfidences = initialOCRConfidences
            self.detectionFailure = detectionFailure
        }
    }

    public struct DiagnosticOutcome: Sendable {
        public let result: Result?
        public let preview: Data?
        public let diagnostics: Diagnostics

        public init(result: Result?, preview: Data?, diagnostics: Diagnostics) {
            self.result = result
            self.preview = preview
            self.diagnostics = diagnostics
        }
    }

    enum MaskKind: Sendable, Equatable {
        case text
        case barcode1D
        case barcode2D

        var isBarcode: Bool { self != .text }
    }

    struct Detection {
        let regions: [CGRect]
        let lines: [CGRect]
        let text: [String]
        let readable: Bool
        let protectedRegions: [CGRect]
        let regionObservationLines: [CGRect]
        let medianCharHeight: CGFloat?
        /// The rule behind each entry of `regions`. A detector that gives no rules leaves it empty.
        let regionRules: [KMRedactionRule]
        /// The text each region covers, in the same order as `regions`; empty when the detector gave none.
        let regionTexts: [String]
        /// The mask kind of each entry of `regions`; defaults to `.text` when omitted.
        let regionKinds: [MaskKind]
        let ocrConfidences: [Float]

        init(
            regions: [CGRect],
            lines: [CGRect],
            text: [String],
            readable: Bool,
            protectedRegions: [CGRect] = [],
            regionObservationLines: [CGRect] = [],
            medianCharHeight: CGFloat? = nil,
            regionRules: [KMRedactionRule] = [],
            regionTexts: [String] = [],
            regionKinds: [MaskKind] = [],
            ocrConfidences: [Float] = []
        ) {
            self.regionTexts = regionTexts
            self.regions = regions
            self.lines = lines
            self.text = text
            self.readable = readable
            self.protectedRegions = protectedRegions
            self.regionObservationLines = regionObservationLines
            self.medianCharHeight = medianCharHeight
            self.regionRules = regionRules
            self.regionKinds = regionKinds
            self.ocrConfidences = ocrConfidences
        }

        /// The rule set that made region `index`; empty when the detector gave no rule for it.
        func attribution(at index: Int) -> Set<KMRedactionRule> {
            regionRules.indices.contains(index) ? Set([regionRules[index]]) : Set<KMRedactionRule>()
        }

        /// The mask kind for region `index`; defaults to `.text` when the detector did not supply one.
        func kind(at index: Int) -> MaskKind {
            regionKinds.indices.contains(index) ? regionKinds[index] : .text
        }
    }

    public static func redact(_ data: Data) async throws -> Result {
        let outcome = try await redactWithDiagnostics(data)
        if let result = outcome.result {
            return result
        }
        throw Failure(preview: outcome.preview)
    }

    public static func redactWithDiagnostics(_ data: Data) async throws -> DiagnosticOutcome {
        let bytes = Array(data.prefix(12))
        let contentType: String
        if bytes.starts(with: [0xff, 0xd8, 0xff]) { contentType = "image/jpeg" }
        else if bytes.starts(with: [0x89, 0x50, 0x4e, 0x47]) { contentType = "image/png" }
        else { contentType = "image/webp" }
        let prepared: Data
        do {
            prepared = try prepareJPEG(data: data, contentType: contentType)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return DiagnosticOutcome(
                result: nil,
                preview: nil,
                diagnostics: Diagnostics(acceptedPass: nil, ocrPasses: 0, stopReason: .inputRejected)
            )
        }
        return try await redactWithDiagnostics(prepared) { image, allowRedetection in
            try await detect(image, allowRedetection: allowRedetection)
        }
    }

    static func redactPreparedJPEG(_ data: Data) async throws -> Result {
        let outcome = try await redactWithDiagnostics(data) { image, allowRedetection in
            try await detect(image, allowRedetection: allowRedetection)
        }
        if let result = outcome.result {
            return result
        }
        throw Failure(preview: outcome.preview)
    }

    static func redact(
        _ data: Data,
        detect: (CGImage) async throws -> Detection
    ) async throws -> Result {
        let outcome = try await redactWithDiagnostics(data, detect: detect)
        if let result = outcome.result {
            return result
        }
        throw Failure(preview: outcome.preview)
    }

    static func redactWithDiagnostics(
        _ data: Data,
        detect: (CGImage) async throws -> Detection
    ) async throws -> DiagnosticOutcome {
        try await redactWithDiagnostics(data) { image, _ in
            try await detect(image)
        }
    }

    static func redactWithDiagnostics(
        _ data: Data,
        detect: (_ image: CGImage, _ allowRedetection: Bool) async throws -> Detection
    ) async throws -> DiagnosticOutcome {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
              let width = properties[kCGImagePropertyPixelWidth as String] as? Int,
              let height = properties[kCGImagePropertyPixelHeight as String] as? Int,
              (1...maxReceiptPixelDimension).contains(width), (1...maxReceiptPixelDimension).contains(height),
              Int64(width) * Int64(height) <= maxReceiptPixelCount,
              let original = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: max(width, height),
              ] as CFDictionary) else {
            return DiagnosticOutcome(
                result: nil,
                preview: nil,
                diagnostics: Diagnostics(acceptedPass: nil, ocrPasses: 0, stopReason: .inputRejected)
            )
        }

        var ocrPasses = 0
        var lastRendered: CGImage?
        // The mask rules and rectangles of `lastRendered`, kept in step with it for the diagnostics.
        var attemptRules: [Set<KMRedactionRule>] = []
        var attemptMasks: [CGRect] = []
        var initialOCRConfidences: [Float] = []
        do {
            // Pass 0: initial OCR on original in-memory CGImage
            try Task.checkCancellation()
            ocrPasses = 1
            let initial = try await detect(original, true)
            initialOCRConfidences = initial.ocrConfidences
            guard initial.readable else {
                let preview = previewJPEG(for: original, preparedData: data)
                return DiagnosticOutcome(
                    result: nil,
                    preview: preview,
                    diagnostics: Diagnostics(acceptedPass: nil, ocrPasses: ocrPasses, stopReason: .unreadable, initialOCRConfidences: initialOCRConfidences)
                )
            }
            if initial.regions.isEmpty {
                guard data.count <= maxUploadBytes else {
                    let preview = previewJPEG(for: original, preparedData: data)
                    return DiagnosticOutcome(
                        result: nil,
                        preview: preview,
                        diagnostics: Diagnostics(acceptedPass: nil, ocrPasses: ocrPasses, stopReason: .oversize, initialOCRConfidences: initialOCRConfidences)
                    )
                }
                return DiagnosticOutcome(
                    result: Result(data: data, masks: [], finalText: initial.text),
                    preview: nil,
                    diagnostics: Diagnostics(acceptedPass: 0, ocrPasses: ocrPasses, stopReason: nil, initialOCRConfidences: initialOCRConfidences)
                )
            }

            let protected = initial.protectedRegions
            let defaultCharHeightPx = initial.medianCharHeight.map { $0 * CGFloat(original.height) }
            var masks: [CGRect] = []
            var maskRules: [Set<KMRedactionRule>] = []
            for index in initial.regions.indices {
                let shaped = try shapeMasks(
                    initial.regions[index],
                    for: original,
                    protected: protected,
                    defaultCharHeightPx: defaultCharHeightPx,
                    kind: initial.kind(at: index)
                )
                let rules = initial.attribution(at: index)
                for rect in shaped {
                    masks.append(rect)
                    maskRules.append(rules)
                }
            }

            // Pass 1: verify masked in-memory CGImage
            try Task.checkCancellation()
            let rendered1 = try renderImage(original, masks: masks)
            lastRendered = rendered1
            attemptRules = maskRules
            attemptMasks = masks
            ocrPasses = 2
            let pass1 = droppingCompleteDateTimes(try await detect(rendered1, false))
            if !pass1.readable {
                let preview = try? encodeCleanJPEG(rendered1, width: rendered1.width, height: rendered1.height, quality: receiptJPEGQuality)
                return DiagnosticOutcome(
                    result: nil,
                    preview: preview,
                    diagnostics: Diagnostics(acceptedPass: nil, ocrPasses: ocrPasses, stopReason: .unreadable, maskRules: attemptRules, renderedMasks: attemptMasks, initialOCRConfidences: initialOCRConfidences)
                )
            }
            if pass1.regions.isEmpty {
                return acceptRendered(rendered1, masks: masks, maskRules: attemptRules, finalText: pass1.text, acceptedPass: 1, ocrPasses: ocrPasses, initialOCRConfidences: initialOCRConfidences)
            }

            // Pass 2: locally expand nearby/overlapping masks or add new token regions (monotonic)
            try expandMasksLocally(
                &masks,
                &maskRules,
                residualRegions: pass1.regions,
                residualRules: pass1.regions.indices.map { pass1.attribution(at: $0) },
                residualKinds: pass1.regions.indices.map { pass1.kind(at: $0) },
                for: original,
                protected: protected,
                defaultCharHeightPx: defaultCharHeightPx
            )
            try Task.checkCancellation()
            let rendered2 = try renderImage(original, masks: masks)
            lastRendered = rendered2
            attemptRules = maskRules
            attemptMasks = masks
            ocrPasses = 3
            let pass2 = droppingCompleteDateTimes(try await detect(rendered2, false))
            if !pass2.readable {
                let preview = try? encodeCleanJPEG(rendered2, width: rendered2.width, height: rendered2.height, quality: receiptJPEGQuality)
                return DiagnosticOutcome(
                    result: nil,
                    preview: preview,
                    diagnostics: Diagnostics(acceptedPass: nil, ocrPasses: ocrPasses, stopReason: .unreadable, maskRules: attemptRules, renderedMasks: attemptMasks, initialOCRConfidences: initialOCRConfidences)
                )
            }
            if pass2.regions.isEmpty {
                return acceptRendered(rendered2, masks: masks, maskRules: attemptRules, finalText: pass2.text, acceptedPass: 2, ocrPasses: ocrPasses, initialOCRConfidences: initialOCRConfidences)
            }

            // Pass 3: mask only the observation lines belonging to Pass 2 residual regions (not all lines)
            let observationLines: [CGRect]
            if !pass2.regionObservationLines.isEmpty {
                observationLines = pass2.regionObservationLines
            } else if !pass2.lines.isEmpty {
                observationLines = pass2.lines
            } else {
                observationLines = pass2.regions
            }
            for (index, lineRect) in observationLines.enumerated() {
                let shaped = try shapeMasks(
                    lineRect,
                    for: original,
                    protected: protected,
                    defaultCharHeightPx: defaultCharHeightPx,
                    kind: pass2.kind(at: index)
                )
                let rules = pass2.attribution(at: index)
                for rect in shaped {
                    masks.append(rect)
                    maskRules.append(rules)
                }
            }
            try Task.checkCancellation()
            let rendered3 = try renderImage(original, masks: masks)
            lastRendered = rendered3
            attemptRules = maskRules
            attemptMasks = masks
            ocrPasses = 4
            let pass3 = droppingCompleteDateTimes(try await detect(rendered3, false))
            if !pass3.readable {
                let preview = try? encodeCleanJPEG(rendered3, width: rendered3.width, height: rendered3.height, quality: receiptJPEGQuality)
                return DiagnosticOutcome(
                    result: nil,
                    preview: preview,
                    diagnostics: Diagnostics(acceptedPass: nil, ocrPasses: ocrPasses, stopReason: .unreadable, maskRules: attemptRules, renderedMasks: attemptMasks, initialOCRConfidences: initialOCRConfidences)
                )
            }
            if pass3.regions.isEmpty {
                return acceptRendered(rendered3, masks: masks, maskRules: attemptRules, finalText: pass3.text, acceptedPass: 3, ocrPasses: ocrPasses, initialOCRConfidences: initialOCRConfidences)
            }

            let preview = try? encodeCleanJPEG(rendered3, width: rendered3.width, height: rendered3.height, quality: receiptJPEGQuality)
            return DiagnosticOutcome(
                result: nil,
                preview: preview,
                diagnostics: Diagnostics(acceptedPass: nil, ocrPasses: ocrPasses, stopReason: .residualSensitive, maskRules: attemptRules, renderedMasks: attemptMasks, initialOCRConfidences: initialOCRConfidences)
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            let preview: Data?
            if let lastRendered {
                preview = try? encodeCleanJPEG(lastRendered, width: lastRendered.width, height: lastRendered.height, quality: receiptJPEGQuality)
            } else if let blacked = try? renderImage(original, masks: [CGRect(x: 0, y: 0, width: 1, height: 1)]) {
                preview = try? encodeCleanJPEG(blacked, width: blacked.width, height: blacked.height, quality: receiptJPEGQuality)
            } else {
                preview = nil
            }
            return DiagnosticOutcome(
                result: nil,
                preview: preview,
                diagnostics: Diagnostics(acceptedPass: nil, ocrPasses: ocrPasses, stopReason: .detectionError, maskRules: attemptRules, renderedMasks: attemptMasks, initialOCRConfidences: initialOCRConfidences, detectionFailure: DetectionFailure(error))
            )
        }
    }

    private static func previewJPEG(for original: CGImage, preparedData: Data) -> Data? {
        if matches(preparedData, contentType: "image/jpeg") {
            return preparedData
        }
        return try? encodeCleanJPEG(original, width: original.width, height: original.height, quality: receiptJPEGQuality)
    }

    private static func acceptRendered(
        _ rendered: CGImage,
        masks: [CGRect],
        maskRules: [Set<KMRedactionRule>],
        finalText: [String],
        acceptedPass: Int,
        ocrPasses: Int,
        initialOCRConfidences: [Float]
    ) -> DiagnosticOutcome {
        let output: Data
        do {
            output = try encodeCleanJPEG(rendered, width: rendered.width, height: rendered.height, quality: receiptJPEGQuality)
        } catch {
            return DiagnosticOutcome(
                result: nil,
                preview: nil,
                diagnostics: Diagnostics(acceptedPass: nil, ocrPasses: ocrPasses, stopReason: .detectionError, maskRules: maskRules, renderedMasks: masks, initialOCRConfidences: initialOCRConfidences, detectionFailure: DetectionFailure(error))
            )
        }
        guard output.count <= maxUploadBytes else {
            return DiagnosticOutcome(
                result: nil,
                preview: output,
                diagnostics: Diagnostics(acceptedPass: nil, ocrPasses: ocrPasses, stopReason: .oversize, maskRules: maskRules, renderedMasks: masks, initialOCRConfidences: initialOCRConfidences)
            )
        }
        guard let encodedSource = CGImageSourceCreateWithData(output as CFData, nil),
              let decoded = CGImageSourceCreateImageAtIndex(encodedSource, 0, nil),
              verifyPixelGate(decoded, masks: masks) else {
            return DiagnosticOutcome(
                result: nil,
                preview: output,
                diagnostics: Diagnostics(acceptedPass: nil, ocrPasses: ocrPasses, stopReason: .pixelGateFailed, maskRules: maskRules, renderedMasks: masks, initialOCRConfidences: initialOCRConfidences)
            )
        }
        return DiagnosticOutcome(
            result: Result(data: output, masks: masks, finalText: finalText),
            preview: nil,
            diagnostics: Diagnostics(acceptedPass: acceptedPass, ocrPasses: ocrPasses, stopReason: nil, maskRules: maskRules, renderedMasks: masks, initialOCRConfidences: initialOCRConfidences)
        )
    }

    static func verifyPixelGate(_ image: CGImage, masks: [CGRect]) -> Bool {
        let width = CGFloat(image.width)
        let height = CGFloat(image.height)
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        for mask in masks {
            guard !mask.isEmpty, !mask.isNull, !mask.isInfinite else { return false }
            let pixelsRect = CGRect(
                x: mask.minX * width,
                y: mask.minY * height,
                width: mask.width * width,
                height: mask.height * height
            ).integral.intersection(bounds)
            guard !pixelsRect.isEmpty else { return false }
            let cropRect = CGRect(
                x: pixelsRect.minX,
                y: height - pixelsRect.maxY,
                width: pixelsRect.width,
                height: pixelsRect.height
            )
            guard let slice = image.cropping(to: cropRect),
                  slice.width > 0, slice.height > 0 else {
                return false
            }
            let count = slice.width * slice.height
            var pixels = [UInt8](repeating: 255, count: count)
            let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
                guard let context = CGContext(
                    data: buffer.baseAddress,
                    width: slice.width,
                    height: slice.height,
                    bitsPerComponent: 8,
                    bytesPerRow: slice.width,
                    space: CGColorSpaceCreateDeviceGray(),
                    bitmapInfo: CGImageAlphaInfo.none.rawValue
                ) else { return false }
                context.draw(slice, in: CGRect(x: 0, y: 0, width: slice.width, height: slice.height))
                return true
            }
            guard drawn else { return false }
            let darkCount = pixels.reduce(into: 0) { acc, luma in
                if luma < pixelGateDarkLumaThreshold { acc += 1 }
            }
            if Double(darkCount) / Double(count) < pixelGateMinDarkFraction {
                return false
            }
        }
        return true
    }

    /// The detection of a residual pass without the regions that read as a complete date (and time). A residual that is only a date
    /// is not sensitive: the same date, read again from the masked image, must not hide the line it sits on. The first detection
    /// keeps every region, so only the passes that re-read a masked image use this.
    private static func droppingCompleteDateTimes(_ detection: Detection) -> Detection {
        let count = detection.regions.count
        guard detection.regionTexts.count == count,
              detection.regionObservationLines.count == count,
              detection.regionRules.count == count else { return detection }
        let keep = detection.regions.indices.filter { !KMRedactionRules.isCompleteDateTime(detection.regionTexts[$0]) }
        return Detection(
            regions: keep.map { detection.regions[$0] },
            lines: detection.lines,
            text: detection.text,
            readable: detection.readable,
            protectedRegions: detection.protectedRegions,
            regionObservationLines: keep.map { detection.regionObservationLines[$0] },
            medianCharHeight: detection.medianCharHeight,
            regionRules: keep.map { detection.regionRules[$0] },
            regionTexts: keep.map { detection.regionTexts[$0] },
            regionKinds: detection.regionKinds.count == count ? keep.map { detection.regionKinds[$0] } : detection.regionKinds
        )
    }

    /// Adds each residual region as its own mask (padded as usual). A residual that an existing mask already covers adds nothing.
    /// The union with a nearby mask is not taken: a bounding box of two masks also covers what lies between them.
    private static func expandMasksLocally(
        _ masks: inout [CGRect],
        _ maskRules: inout [Set<KMRedactionRule>],
        residualRegions: [CGRect],
        residualRules: [Set<KMRedactionRule>],
        residualKinds: [MaskKind],
        for image: CGImage,
        protected: [CGRect],
        defaultCharHeightPx: CGFloat?
    ) throws {
        for (index, region) in residualRegions.enumerated() {
            let kind = residualKinds.indices.contains(index) ? residualKinds[index] : .text
            let shaped = try shapeMasks(
                region,
                for: image,
                protected: protected,
                defaultCharHeightPx: defaultCharHeightPx,
                kind: kind
            )
            for paddedRegion in shaped {
                if let idx = masks.firstIndex(where: { $0.contains(paddedRegion) }) {
                    maskRules[idx].formUnion(residualRules[index])
                } else {
                    masks.append(paddedRegion)
                    maskRules.append(residualRules[index])
                }
            }
        }
    }

    /// Vision misses small or fine-pitch 1D symbols at full resolution that it finds once the photo is reduced,
    /// so the detector also runs on reduced copies. Boxes are normalized, so no mapping back is needed.
    /// Only the full-size pass may throw: the extra passes cannot add a new failure.
    /// Unions overlapping detections from reduced-scale passes so a partial full-res box cannot discard a wider full-symbol box.
    static func mergeBarcodeBoxes<Tag>(
        _ primary: [(rect: CGRect, tag: Tag)],
        with extra: [(rect: CGRect, tag: Tag)]
    ) -> [(rect: CGRect, tag: Tag)] {
        var merged = primary
        for candidate in extra {
            if let idx = merged.firstIndex(where: { intersectionOverUnion($0.rect, candidate.rect) > 0.2 }) {
                merged[idx].rect = merged[idx].rect.union(candidate.rect)
            } else {
                merged.append(candidate)
            }
        }
        return merged
    }

    private static func detectBarcodes(
        on image: CGImage,
        allowTiledFallback: Bool = false
    ) async throws -> [(rect: CGRect, symbology: BarcodeSymbology)] {
        try await detectBarcodes(on: image, allowTiledFallback: allowTiledFallback) { target in
            try await DetectBarcodesRequest().perform(on: target).map {
                (rect: $0.boundingBox.cgRect, symbology: $0.symbology)
            }
        }
    }

    static let barcodeTileMaxCount = 4
    static let barcodeTileOverlapRatio: CGFloat = 0.20
    static let barcodeTileMinSidePx = 320

    struct GrayscaleRaster: Equatable, Sendable {
        let width: Int
        let height: Int
        let pixels: [UInt8]
    }

    struct BarcodeTile: Equatable, Sendable {
        let x: Int
        let y: Int
        let width: Int
        let height: Int

        var cropRect: CGRect {
            CGRect(x: x, y: y, width: width, height: height)
        }
    }

    static let inkBandMaxCount = 3
    static let inkBandMaxTotalHeightFraction: CGFloat = 0.30

    struct InkBandConfig: Sendable, Equatable {
        let maxBands: Int
        let maxTotalHeightFraction: CGFloat
        let maxRowDarkFraction: Double
        let minRowDarkFraction: Double
        let minRowDarkPixels: Int
        let minBandHeightRatio: CGFloat
        let minBandHeightPx: Int
        let maxBandHeightRatio: CGFloat
        let maxBandHeightImageFraction: CGFloat
        let minMaxBandHeightPx: Int
        let mergeGapRatio: CGFloat
        let padYRatio: CGFloat
        let minPadYPx: Int

        static let `default` = InkBandConfig()

        init(
            maxBands: Int = KMVisionRedactor.inkBandMaxCount,
            maxTotalHeightFraction: CGFloat = KMVisionRedactor.inkBandMaxTotalHeightFraction,
            maxRowDarkFraction: Double = 0.55,
            minRowDarkFraction: Double = 0.005,
            minRowDarkPixels: Int = 4,
            minBandHeightRatio: CGFloat = 0.35,
            minBandHeightPx: Int = 8,
            maxBandHeightRatio: CGFloat = 4.5,
            maxBandHeightImageFraction: CGFloat = 0.15,
            minMaxBandHeightPx: Int = 160,
            mergeGapRatio: CGFloat = 0.5,
            padYRatio: CGFloat = 0.75,
            minPadYPx: Int = 8
        ) {
            self.maxBands = maxBands
            self.maxTotalHeightFraction = maxTotalHeightFraction
            self.maxRowDarkFraction = maxRowDarkFraction
            self.minRowDarkFraction = minRowDarkFraction
            self.minRowDarkPixels = minRowDarkPixels
            self.minBandHeightRatio = minBandHeightRatio
            self.minBandHeightPx = minBandHeightPx
            self.maxBandHeightRatio = maxBandHeightRatio
            self.maxBandHeightImageFraction = maxBandHeightImageFraction
            self.minMaxBandHeightPx = minMaxBandHeightPx
            self.mergeGapRatio = mergeGapRatio
            self.padYRatio = padYRatio
            self.minPadYPx = minPadYPx
        }
    }

    struct InkBandCandidate: Equatable, Sendable {
        let cropRect: CGRect
        let normalizedRect: CGRect
        let score: Double
    }

    static func makeGrayscaleRaster(from image: CGImage) -> GrayscaleRaster? {
        nil
    }

    static func mapNormalizedRectFromCrop(
        _ rect: CGRect,
        cropRect: CGRect,
        imageWidth: Int,
        imageHeight: Int
    ) -> CGRect? {
        nil
    }

    static func barcodeTiles(
        imageWidth: Int,
        imageHeight: Int,
        overlapRatio: CGFloat = barcodeTileOverlapRatio,
        maxTiles: Int = barcodeTileMaxCount,
        minTileSidePx: Int = barcodeTileMinSidePx
    ) -> [BarcodeTile] {
        []
    }

    static func detectBarcodes(
        on image: CGImage,
        allowTiledFallback: Bool = true,
        runDetector: (CGImage) async throws -> [(rect: CGRect, symbology: BarcodeSymbology)]
    ) async throws -> [(rect: CGRect, symbology: BarcodeSymbology)] {
        var found = try await runDetector(image).map { (rect: $0.rect, tag: $0.symbology) }
        for scale in [0.5, 0.25] as [CGFloat] {
            guard let reduced = reducedCopy(of: image, scale: scale),
                  let extra = try? await runDetector(reduced) else { continue }
            found = mergeBarcodeBoxes(found, with: extra.map { (rect: $0.rect, tag: $0.symbology) })
        }
        return found.map { (rect: $0.rect, symbology: $0.tag) }
    }

    static func detectUncoveredInkBands(
        in raster: GrayscaleRaster,
        coveredBoxes: [CGRect],
        scanXRangeNormalized: ClosedRange<CGFloat>? = nil,
        medianCharHeight: CGFloat? = nil,
        config: InkBandConfig = .default
    ) -> [InkBandCandidate] {
        []
    }

    static func filterNovelReOCRObservations(
        _ extra: [KMOCRLineObservation],
        existing: [KMOCRLineObservation],
        iouThreshold: CGFloat = 0.5
    ) -> [KMOCRLineObservation] {
        []
    }

    static func mergeAdditiveTextRegions(
        primary: KMRedactionDetection,
        combined: KMRedactionDetection
    ) -> KMRedactionDetection {
        primary
    }

    static func reducedCopy(of image: CGImage, scale: CGFloat) -> CGImage? {
        let width = Int(CGFloat(image.width) * scale), height = Int(CGFloat(image.height) * scale)
        guard width >= 64, height >= 64,
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }

    static func intersectionOverUnion(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let inter = a.intersection(b)
        guard !inter.isNull, !inter.isEmpty else { return 0 }
        let area = inter.width * inter.height
        return area / (a.width * a.height + b.width * b.height - area)
    }

    private static func recognizeTextObservations(on image: CGImage) async throws -> [KMOCRLineObservation] {
        var textRequest = RecognizeTextRequest()
        textRequest.recognitionLevel = .accurate
        textRequest.recognitionLanguages = [Locale.Language(identifier: "ja-JP"), Locale.Language(identifier: "en-US")]
        textRequest.usesLanguageCorrection = false
        let observations = try await textRequest.perform(on: image)
        return observations.compactMap { observation -> KMOCRLineObservation? in
            guard let candidate = observation.topCandidates(1).first else { return nil }
            return KMOCRLineObservation(
                text: candidate.string,
                confidence: candidate.confidence,
                boundingBox: observation.boundingBox.cgRect,
                boxForRange: { range in candidate.boundingBox(for: range)?.boundingBox.cgRect }
            )
        }
    }

    private static func detect(_ image: CGImage, allowRedetection: Bool = false) async throws -> Detection {
        try await detect(
            image,
            allowRedetection: allowRedetection,
            recognizeText: { try await recognizeTextObservations(on: $0) },
            detectBarcodes: { target, allowTiled in
                try await detectBarcodes(on: target, allowTiledFallback: allowTiled)
            }
        )
    }

    static func detect(
        _ image: CGImage,
        allowRedetection: Bool,
        recognizeText: (CGImage) async throws -> [KMOCRLineObservation],
        detectBarcodes: (CGImage, Bool) async throws -> [(rect: CGRect, symbology: BarcodeSymbology)]
    ) async throws -> Detection {
        let ocrLines = try await recognizeText(image)
        let barcodes = try await detectBarcodes(image, allowRedetection)
        var regions = barcodes.map(\.rect)
        var regionObservationLines = regions
        var lines = regions
        var regionRules = barcodes.map { _ in KMRedactionRule.barcode }
        var regionTexts = barcodes.map { _ in "" }
        var regionKinds = barcodes.map { maskKind(for: $0.symbology) }
        let linearBarcodes = zip(regions, regionKinds).compactMap { rect, kind in
            kind == .barcode1D ? rect : nil
        }
        let detected = KMRedactionRules.detectRegions(
            in: ocrLines,
            imageSize: CGSize(width: image.width, height: image.height),
            linearBarcodes: linearBarcodes
        )
        regions.append(contentsOf: detected.regions)
        regionObservationLines.append(contentsOf: detected.regionObservationLines)
        lines.append(contentsOf: detected.lines)
        regionRules.append(contentsOf: detected.regionRules)
        regionTexts.append(contentsOf: detected.regionTexts)
        regionKinds.append(contentsOf: Array(repeating: MaskKind.text, count: detected.regions.count))

        // Fallback for masked PANs whose leading mask symbols (e.g. ●●●● or low-contrast ****)
        // were dropped by Vision OCR, leaving only the trailing 4-6 digits.
        let maskedPanPrefixes = detectMaskedPanInkPrefixes(in: image, candidates: detected.unmaskedDigitCandidates)
        for prefix in maskedPanPrefixes {
            regions.append(prefix.region)
            regionObservationLines.append(prefix.observationLine)
            lines.append(prefix.observationLine)
            regionRules.append(.maskedPanInkPrefix)
            regionTexts.append("")
            regionKinds.append(.text)
        }

        let protectedRegions = detected.protectedRegions.filter { rect in
            !maskedPanPrefixes.contains { $0.region.intersects(rect) }
        }
        let text = detected.lineTexts
        return Detection(
            regions: regions,
            lines: lines,
            text: text,
            readable: text.joined().filter { $0.isLetter || $0.isNumber }.count >= 16,
            protectedRegions: protectedRegions,
            regionObservationLines: regionObservationLines,
            medianCharHeight: detected.medianCharHeight,
            regionRules: regionRules,
            regionTexts: regionTexts,
            regionKinds: regionKinds,
            ocrConfidences: ocrLines.map(\.confidence)
        )
    }

    /// Detects unrecognized repetitive mask symbols (such as ●●●● or degraded ****) immediately to the left
    /// of an unmasked 4-6 digit token on the same line, where Vision OCR omitted the symbols.
    private static func detectMaskedPanInkPrefixes(
        in image: CGImage,
        candidates: [KMUnmaskedDigitCandidate]
    ) -> [(region: CGRect, observationLine: CGRect)] {
        guard !candidates.isEmpty else { return [] }
        let width = CGFloat(image.width)
        let height = CGFloat(image.height)
        var results: [(region: CGRect, observationLine: CGRect)] = []

        for candidate in candidates {
            let tRect = CGRect(
                x: candidate.rect.minX * width,
                y: candidate.rect.minY * height,
                width: candidate.rect.width * width,
                height: candidate.rect.height * height
            )
            let h = tRect.height
            guard h >= 6 else { continue }

            let scanMaxX = Int(floor(tRect.minX))
            let digitMaxX = min(image.width, Int(ceil(tRect.maxX)))
            let limitX = candidate.lineMinXLimit > 0 ? (candidate.lineMinXLimit * width + 0.2 * h) : 0
            let scanMinX = max(0, Int(floor(max(limitX, tRect.minX - 30.0 * h))))
            let scanWidth = scanMaxX - scanMinX
            guard scanWidth >= Int(ceil(2.5 * h)), digitMaxX > scanMaxX else { continue }

            let bandMinY = max(0, Int(floor(tRect.minY - 0.5 * h)))
            let bandMaxY = min(image.height, Int(ceil(tRect.maxY + 0.5 * h)))
            let bandHeight = bandMaxY - bandMinY
            guard bandHeight >= 4 else { continue }

            let totalWidth = digitMaxX - scanMinX
            let cropRect = CGRect(
                x: CGFloat(scanMinX),
                y: height - CGFloat(bandMaxY),
                width: CGFloat(totalWidth),
                height: CGFloat(bandHeight)
            )
            guard let slice = image.cropping(to: cropRect),
                  slice.width == totalWidth, slice.height == bandHeight else {
                continue
            }

            var pixels = [UInt8](repeating: 255, count: totalWidth * bandHeight)
            let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
                guard let context = CGContext(
                    data: buffer.baseAddress,
                    width: totalWidth,
                    height: bandHeight,
                    bitsPerComponent: 8,
                    bytesPerRow: totalWidth,
                    space: CGColorSpaceCreateDeviceGray(),
                    bitmapInfo: CGImageAlphaInfo.none.rawValue
                ) else { return false }
                context.draw(slice, in: CGRect(x: 0, y: 0, width: totalWidth, height: bandHeight))
                return true
            }
            guard drawn else { continue }

            var digitPixels: [UInt8] = []
            digitPixels.reserveCapacity((totalWidth - scanWidth) * bandHeight)
            for row in 0..<bandHeight {
                let rowOffset = row * totalWidth
                for col in scanWidth..<totalWidth {
                    digitPixels.append(pixels[rowOffset + col])
                }
            }
            guard !digitPixels.isEmpty else { continue }
            digitPixels.sort()
            let sortedAll = pixels.sorted()
            let bg = Double(sortedAll[min(sortedAll.count - 1, Int(Double(sortedAll.count) * 0.90))])
            let fg = Double(digitPixels[min(digitPixels.count - 1, Int(Double(digitPixels.count) * 0.05))])
            guard bg - fg >= 30.0 else { continue }
            let threshold = UInt8(max(0, min(255, Int((bg - max(25.0, (bg - fg) * 0.45)).rounded()))))

            var colHasInk = [Bool](repeating: false, count: scanWidth)
            var colMinRow = [Int](repeating: bandHeight, count: scanWidth)
            var colMaxRow = [Int](repeating: -1, count: scanWidth)
            for col in 0..<scanWidth {
                var inkCount = 0
                var minR = bandHeight
                var maxR = -1
                for row in 0..<bandHeight {
                    if pixels[row * totalWidth + col] < threshold {
                        inkCount += 1
                        if row < minR { minR = row }
                        if row > maxR { maxR = row }
                    }
                }
                if inkCount >= 2 {
                    colHasInk[col] = true
                    colMinRow[col] = minR
                    colMaxRow[col] = maxR
                }
            }

            struct Blob {
                let startCol: Int
                let endCol: Int
                let minRow: Int
                let maxRow: Int
                var width: CGFloat { CGFloat(endCol - startCol) }
                var height: CGFloat { CGFloat(maxRow - minRow + 1) }
            }

            var blobs: [Blob] = []
            var cursor = scanWidth - 1
            var rightAnchor = scanWidth
            while cursor >= 0 {
                while cursor >= 0 && !colHasInk[cursor] {
                    cursor -= 1
                }
                guard cursor >= 0 else { break }
                let runEnd = cursor + 1
                let gap = CGFloat(rightAnchor - runEnd)
                let maxAllowedGap = blobs.isEmpty ? (2.5 * h) : (2.2 * h)
                if gap > maxAllowedGap { break }

                var minR = bandHeight
                var maxR = -1
                while cursor >= 0 && colHasInk[cursor] {
                    if colMinRow[cursor] < minR { minR = colMinRow[cursor] }
                    if colMaxRow[cursor] > maxR { maxR = colMaxRow[cursor] }
                    cursor -= 1
                }
                let runStart = cursor + 1
                let blob = Blob(startCol: runStart, endCol: runEnd, minRow: minR, maxRow: maxR)

                if blob.width < max(2.0, 0.15 * h) || blob.width > 1.8 * h { break }
                if blob.height < max(3.0, 0.20 * h) || blob.height > 1.8 * h { break }

                blobs.append(blob)
                rightAnchor = runStart
            }

            guard blobs.count >= 4 else { continue }
            let widths = blobs.map(\.width).sorted()
            let heights = blobs.map(\.height).sorted()
            let medW = widths[widths.count / 2]
            let medH = heights[heights.count / 2]
            let consistentCount = blobs.filter {
                $0.width >= 0.5 * medW && $0.width <= 1.6 * medW
                    && $0.height >= 0.5 * medH && $0.height <= 1.6 * medH
            }.count
            guard consistentCount * 4 >= blobs.count * 3 else { continue }

            guard let leftmost = blobs.map(\.startCol).min(),
                  let topRow = blobs.map(\.minRow).min(),
                  let bottomRow = blobs.map(\.maxRow).max() else {
                continue
            }
            let prefixMinX = CGFloat(scanMinX + leftmost)
            // Convert top-origin band rows back to bottom-origin pixel Y
            let inkMinY = CGFloat(bandMaxY - (bottomRow + 1))
            let inkMaxY = CGFloat(bandMaxY - topRow)
            let combinedMinY = min(tRect.minY, inkMinY)
            let combinedMaxY = max(tRect.maxY, inkMaxY)

            let normalizedRegion = CGRect(
                x: prefixMinX / width,
                y: combinedMinY / height,
                width: (tRect.maxX - prefixMinX) / width,
                height: (combinedMaxY - combinedMinY) / height
            )
            results.append((
                region: normalizedRegion,
                observationLine: normalizedRegion.union(candidate.observationBox)
            ))
        }

        return results
    }

    private static func effectiveCharHeightPx(
        for mask: CGRect,
        imageHeight: CGFloat,
        defaultCharHeightPx: CGFloat?
    ) -> CGFloat {
        let maskHeightPx = mask.height * imageHeight
        if let defaultCharHeightPx, defaultCharHeightPx > 0, maskHeightPx > 2.5 * defaultCharHeightPx {
            return defaultCharHeightPx
        }
        return maskHeightPx
    }

    private static let twoDimensionalSymbologies: Set<BarcodeSymbology> = [
        .qr, .aztec, .dataMatrix, .pdf417, .microQR, .microPDF417,
    ]

    private static func maskKind(for symbology: BarcodeSymbology) -> MaskKind {
        twoDimensionalSymbologies.contains(symbology) ? .barcode2D : .barcode1D
    }

    static func padded(
        _ mask: CGRect,
        for image: CGImage,
        protected: [CGRect] = [],
        defaultCharHeightPx: CGFloat? = nil,
        kind: MaskKind = .text
    ) throws -> CGRect {
        guard !mask.isEmpty, !mask.isNull, !mask.isInfinite else { throw Failure(preview: nil) }
        let width = CGFloat(image.width)
        let height = CGFloat(image.height)
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        let basePx = CGRect(
            x: mask.minX * width,
            y: mask.minY * height,
            width: mask.width * width,
            height: mask.height * height
        ).intersection(bounds)
        guard !basePx.isEmpty, !basePx.isNull else { throw Failure(preview: nil) }

        let h = effectiveCharHeightPx(for: mask, imageHeight: height, defaultCharHeightPx: defaultCharHeightPx)
        // A barcode box from the detector is tight to the decoded bars/modules, so its margin follows the symbol orientation and size.
        let symbolPadX: CGFloat
        let symbolPadY: CGFloat
        switch kind {
        case .barcode1D:
            let barsVertical = basePx.width >= basePx.height
            symbolPadX = (barsVertical ? 0.25 : 0.35) * basePx.width
            symbolPadY = (barsVertical ? 0.35 : 0.25) * basePx.height
        case .barcode2D:
            // Without a symbol-relative margin, effectiveCharHeightPx clamps 2D codes down to a few pixels.
            symbolPadX = 0.08 * basePx.width
            symbolPadY = 0.08 * basePx.height
        case .text:
            symbolPadX = 0
            symbolPadY = 0
        }
        let rawPadLeft = max(2.0, 0.25 * h, symbolPadX)
        let rawPadRight = max(2.0, 0.25 * h, symbolPadX)
        let rawPadBottom = max(2.0, 0.15 * h, symbolPadY)
        let rawPadTop = max(2.0, 0.15 * h, symbolPadY)
        var padLeft = rawPadLeft
        var padRight = rawPadRight
        var padBottom = rawPadBottom
        var padTop = rawPadTop

        let protectedPx = protected.compactMap { rect -> CGRect? in
            guard !rect.isEmpty, !rect.isNull, !rect.isInfinite else { return nil }
            let px = CGRect(
                x: rect.minX * width,
                y: rect.minY * height,
                width: rect.width * width,
                height: rect.height * height
            ).intersection(bounds)
            guard !px.isEmpty, !basePx.contains(px) else { return nil }
            return px
        }

        // Shrink horizontal padding only on edges where padding would actually overlap a protected region.
        for p in protectedPx where p.maxY > basePx.minY && p.minY < basePx.maxY {
            if p.maxX <= basePx.minX {
                padLeft = min(padLeft, max(0, basePx.minX - p.maxX))
            } else if p.minX < basePx.minX && p.maxX > basePx.minX {
                padLeft = 0
            }
            if p.minX >= basePx.maxX {
                padRight = min(padRight, max(0, p.minX - basePx.maxX))
            } else if p.minX < basePx.maxX && p.maxX > basePx.maxX {
                padRight = 0
            }
        }

        // Shrink vertical padding only on edges where padding would actually overlap a protected region.
        let expandedMinX = basePx.minX - padLeft
        let expandedMaxX = basePx.maxX + padRight
        for p in protectedPx where p.maxX > expandedMinX && p.minX < expandedMaxX {
            if p.maxY <= basePx.minY {
                padBottom = min(padBottom, max(0, basePx.minY - p.maxY))
            } else if p.minY < basePx.minY && p.maxY > basePx.minY {
                padBottom = 0
            }
            if p.minY >= basePx.maxY {
                padTop = min(padTop, max(0, p.minY - basePx.maxY))
            } else if p.minY < basePx.maxY && p.maxY > basePx.maxY {
                padTop = 0
            }
        }

        // Preserve the target box itself (never shrink inside basePx), while clamping padded edges to integer pixels.
        let eps: CGFloat = 1e-6
        var finalMinX: CGFloat
        var finalMaxX: CGFloat
        var finalMinY: CGFloat
        var finalMaxY: CGFloat
        if kind.isBarcode {
            finalMinX = padLeft < rawPadLeft
                ? max(0, min(floor(basePx.minX + eps), ceil(basePx.minX - padLeft - eps)))
                : max(0, floor(basePx.minX - padLeft + eps))
            finalMaxX = padRight < rawPadRight
                ? min(width, max(ceil(basePx.maxX - eps), floor(basePx.maxX + padRight + eps)))
                : min(width, ceil(basePx.maxX + padRight - eps))
            finalMinY = padBottom < rawPadBottom
                ? max(0, min(floor(basePx.minY + eps), ceil(basePx.minY - padBottom - eps)))
                : max(0, floor(basePx.minY - padBottom + eps))
            finalMaxY = padTop < rawPadTop
                ? min(height, max(ceil(basePx.maxY - eps), floor(basePx.maxY + padTop + eps)))
                : min(height, ceil(basePx.maxY + padTop - eps))

            // Clamp outward-rounded barcode edges so rounding never crosses into a protected region.
            let baseMinXFloor = floor(basePx.minX + eps)
            let baseMaxXCeil = ceil(basePx.maxX - eps)
            let baseMinYFloor = floor(basePx.minY + eps)
            let baseMaxYCeil = ceil(basePx.maxY - eps)
            for p in protectedPx where p.maxY > basePx.minY && p.minY < basePx.maxY {
                if p.maxX <= basePx.minX && finalMinX < p.maxX - eps {
                    finalMinX = min(baseMinXFloor, ceil(p.maxX - eps))
                }
                if p.minX >= basePx.maxX && finalMaxX > p.minX + eps {
                    finalMaxX = max(baseMaxXCeil, floor(p.minX + eps))
                }
            }
            for p in protectedPx where p.maxX > finalMinX + eps && p.minX < finalMaxX - eps {
                if p.maxY <= basePx.minY && finalMinY < p.maxY - eps {
                    finalMinY = min(baseMinYFloor, ceil(p.maxY - eps))
                }
                if p.minY >= basePx.maxY && finalMaxY > p.minY + eps {
                    finalMaxY = max(baseMaxYCeil, floor(p.minY + eps))
                }
            }
        } else {
            finalMinX = max(0, min(floor(basePx.minX + eps), ceil(basePx.minX - padLeft - eps)))
            finalMaxX = min(width, max(ceil(basePx.maxX - eps), floor(basePx.maxX + padRight + eps)))
            finalMinY = max(0, min(floor(basePx.minY + eps), ceil(basePx.minY - padBottom - eps)))
            finalMaxY = min(height, max(ceil(basePx.maxY - eps), floor(basePx.maxY + padTop + eps)))
        }
        let rect = CGRect(
            x: finalMinX,
            y: finalMinY,
            width: finalMaxX - finalMinX,
            height: finalMaxY - finalMinY
        ).intersection(bounds)
        guard !rect.isEmpty, !rect.isNull else { throw Failure(preview: nil) }
        let normMinX = rect.minX / width
        let normMaxX = rect.maxX / width
        var normW = normMaxX - normMinX
        if normMinX + normW > normMaxX { normW = normW.nextDown }
        let normMinY = rect.minY / height
        let normMaxY = rect.maxY / height
        var normH = normMaxY - normMinY
        if normMinY + normH > normMaxY { normH = normH.nextDown }
        return CGRect(x: normMinX, y: normMinY, width: normW, height: normH)
    }

    /// Expands `mask` to surrounding ink and applies padding, never shrinking relative to `padded(mask)`.
    /// Keeps `paddedBase` and `paddedExpanded` separate if their bounding union would newly cover any protected region.
    static func shapeMasks(
        _ mask: CGRect,
        for image: CGImage,
        protected: [CGRect] = [],
        defaultCharHeightPx: CGFloat? = nil,
        kind: MaskKind = .text
    ) throws -> [CGRect] {
        let paddedBase = try padded(
            mask,
            for: image,
            protected: protected,
            defaultCharHeightPx: defaultCharHeightPx,
            kind: kind
        )
        let inkExpanded = expandToInk(
            mask,
            for: image,
            protected: protected,
            defaultCharHeightPx: defaultCharHeightPx,
            kind: kind
        )
        if inkExpanded == mask {
            return [paddedBase]
        }
        let paddedExpanded = try padded(
            inkExpanded,
            for: image,
            protected: protected,
            defaultCharHeightPx: defaultCharHeightPx,
            kind: kind
        )
        let combined = paddedBase.union(paddedExpanded)
        let unionCoversProtectedCorner = protected.contains { rect in
            guard !rect.isEmpty, !rect.isNull, !rect.isInfinite else { return false }
            let unionOverlap = combined.intersection(rect)
            guard !unionOverlap.isEmpty, unionOverlap.width > 1e-6, unionOverlap.height > 1e-6 else { return false }
            let baseOverlap = paddedBase.intersection(rect)
            let expOverlap = paddedExpanded.intersection(rect)
            let baseArea = baseOverlap.isEmpty ? 0 : baseOverlap.width * baseOverlap.height
            let expArea = expOverlap.isEmpty ? 0 : expOverlap.width * expOverlap.height
            let bothOverlap = baseOverlap.intersection(expOverlap)
            let bothArea = bothOverlap.isEmpty ? 0 : bothOverlap.width * bothOverlap.height
            let unionArea = unionOverlap.width * unionOverlap.height
            return unionArea > (baseArea + expArea - bothArea) + 1e-9
        }
        if unionCoversProtectedCorner {
            return [paddedBase, paddedExpanded]
        }
        return [combined]
    }

    /// Expands `mask` outward while ink continues around its edges. Never shrinks `mask`, and stops before protected regions.
    /// - Text: stops vertically on a blank row and horizontally on a gap >= 0.3h (up to 1h).
    /// - Barcodes: 1D expands up to symbol height along bars and stops at quiet space along width.
    static func expandToInk(
        _ mask: CGRect,
        for image: CGImage,
        protected: [CGRect] = [],
        defaultCharHeightPx: CGFloat? = nil,
        kind: MaskKind = .text
    ) -> CGRect {
        guard !mask.isEmpty, !mask.isNull, !mask.isInfinite else { return mask }
        let imgW = image.width
        let imgH = image.height
        guard imgW > 0, imgH > 0 else { return mask }
        let width = CGFloat(imgW)
        let height = CGFloat(imgH)
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        let basePx = CGRect(
            x: mask.minX * width,
            y: mask.minY * height,
            width: mask.width * width,
            height: mask.height * height
        ).intersection(bounds)
        guard !basePx.isEmpty, !basePx.isNull else { return mask }

        let eps: CGFloat = 1e-6
        let baseMinX = max(0, min(imgW - 1, Int(floor(basePx.minX + eps))))
        let baseMaxX = max(baseMinX + 1, min(imgW, Int(ceil(basePx.maxX - eps))))
        let baseMinY = max(0, min(imgH - 1, Int(floor(basePx.minY + eps))))
        let baseMaxY = max(baseMinY + 1, min(imgH, Int(ceil(basePx.maxY - eps))))

        let maxLeft: Int
        let maxRight: Int
        let maxDown: Int
        let maxUp: Int
        let horizGapStop: Int
        let vertGapStop: Int

        switch kind {
        case .text:
            let h = effectiveCharHeightPx(for: mask, imageHeight: height, defaultCharHeightPx: defaultCharHeightPx)
            let horizMax = max(1, Int(ceil(1.0 * h)))
            let vertMax = max(2, Int(ceil(1.0 * h)))
            maxLeft = horizMax
            maxRight = horizMax
            maxDown = vertMax
            maxUp = vertMax
            horizGapStop = max(1, Int(ceil(0.3 * h)))
            vertGapStop = 1
        case .barcode1D:
            let barsVertical = basePx.width >= basePx.height
            let symbolHeight = barsVertical ? basePx.height : basePx.width
            let barMax = max(1, Int(ceil(symbolHeight)))
            let widthMax = max(1, Int(ceil(symbolHeight)))
            // Bridge inter-bar white spaces along the bar-array axis while stopping at quiet zones.
            let barGapStop = max(2, min(12, Int(ceil(0.12 * symbolHeight))))
            if barsVertical {
                maxUp = barMax
                maxDown = barMax
                maxLeft = widthMax
                maxRight = widthMax
                horizGapStop = barGapStop
                vertGapStop = 1
            } else {
                maxLeft = barMax
                maxRight = barMax
                maxUp = widthMax
                maxDown = widthMax
                horizGapStop = 1
                vertGapStop = barGapStop
            }
        case .barcode2D:
            let symbolHeight = min(basePx.width, basePx.height)
            let sideMax = max(1, Int(ceil(symbolHeight)))
            maxLeft = sideMax
            maxRight = sideMax
            maxUp = sideMax
            maxDown = sideMax
            horizGapStop = 1
            vertGapStop = 1
        }

        var limitMinX = max(0, baseMinX - maxLeft)
        var limitMaxX = min(imgW, baseMaxX + maxRight)
        var limitMinY = max(0, baseMinY - maxDown)
        var limitMaxY = min(imgH, baseMaxY + maxUp)

        let protectedPx = protected.compactMap { rect -> CGRect? in
            guard !rect.isEmpty, !rect.isNull, !rect.isInfinite else { return nil }
            let px = CGRect(
                x: rect.minX * width,
                y: rect.minY * height,
                width: rect.width * width,
                height: rect.height * height
            ).intersection(bounds)
            guard !px.isEmpty, !basePx.contains(px) else { return nil }
            return px
        }
        for p in protectedPx where p.maxY > CGFloat(baseMinY) && p.minY < CGFloat(baseMaxY) {
            if p.maxX <= CGFloat(baseMinX) {
                limitMinX = max(limitMinX, Int(ceil(p.maxX)))
            } else if p.minX < CGFloat(baseMinX) && p.maxX > CGFloat(baseMinX) {
                limitMinX = baseMinX
            }
            if p.minX >= CGFloat(baseMaxX) {
                limitMaxX = min(limitMaxX, Int(floor(p.minX)))
            } else if p.minX < CGFloat(baseMaxX) && p.maxX > CGFloat(baseMaxX) {
                limitMaxX = baseMaxX
            }
        }
        for p in protectedPx where p.maxX > CGFloat(baseMinX) && p.minX < CGFloat(baseMaxX) {
            if p.maxY <= CGFloat(baseMinY) {
                limitMinY = max(limitMinY, Int(ceil(p.maxY)))
            } else if p.minY < CGFloat(baseMinY) && p.maxY > CGFloat(baseMinY) {
                limitMinY = baseMinY
            }
            if p.minY >= CGFloat(baseMaxY) {
                limitMaxY = min(limitMaxY, Int(floor(p.minY)))
            } else if p.minY < CGFloat(baseMaxY) && p.maxY > CGFloat(baseMaxY) {
                limitMaxY = baseMaxY
            }
        }
        limitMinX = min(limitMinX, baseMinX)
        limitMaxX = max(limitMaxX, baseMaxX)
        limitMinY = min(limitMinY, baseMinY)
        limitMaxY = max(limitMaxY, baseMaxY)

        let winMinX = max(0, limitMinX - 4)
        let winMaxX = min(imgW, limitMaxX + 4)
        let winMinY = max(0, limitMinY - 4)
        let winMaxY = min(imgH, limitMaxY + 4)
        let winW = winMaxX - winMinX
        let winH = winMaxY - winMinY
        guard winW > 0, winH > 0 else { return mask }

        let cropRect = CGRect(
            x: CGFloat(winMinX),
            y: CGFloat(imgH - winMaxY),
            width: CGFloat(winW),
            height: CGFloat(winH)
        )
        guard let slice = image.cropping(to: cropRect),
              slice.width == winW, slice.height == winH else {
            return mask
        }

        var pixels = [UInt8](repeating: 255, count: winW * winH)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress,
                width: winW,
                height: winH,
                bitsPerComponent: 8,
                bytesPerRow: winW,
                space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGImageAlphaInfo.none.rawValue
            ) else { return false }
            context.draw(slice, in: CGRect(x: 0, y: 0, width: winW, height: winH))
            return true
        }
        guard drawn else { return mask }

        var allHist = [Int](repeating: 0, count: 256)
        var baseHist = [Int](repeating: 0, count: 256)
        let baseColStart = baseMinX - winMinX
        let baseColEnd = baseMaxX - winMinX
        let baseRowStart = winMaxY - baseMaxY
        let baseRowEnd = winMaxY - baseMinY
        for row in 0..<winH {
            let rowOffset = row * winW
            let inBaseRow = row >= baseRowStart && row < baseRowEnd
            for col in 0..<winW {
                let level = Int(pixels[rowOffset + col])
                allHist[level] += 1
                if inBaseRow && col >= baseColStart && col < baseColEnd {
                    baseHist[level] += 1
                }
            }
        }

        let paper = histogramLevel(allHist, fraction: inkPaperPercentile)
        let inkFloor = histogramLevel(baseHist, fraction: inkFloorPercentile)
        let contrast = max(0, paper - inkFloor)
        let depth = min(inkDelta, Int(Double(contrast) * inkDepthShare))
        guard depth >= inkMinDepth else { return mask }
        let inkThreshold = UInt8(max(0, min(255, paper - depth)))

        func rowHasInk(_ y: Int, xRange: Range<Int>) -> Bool {
            let row = winMaxY - 1 - y
            let rowOffset = row * winW
            for x in xRange {
                if pixels[rowOffset + (x - winMinX)] <= inkThreshold {
                    return true
                }
            }
            return false
        }

        func colHasInk(_ x: Int, yRange: Range<Int>) -> Bool {
            let col = x - winMinX
            for y in yRange {
                let row = winMaxY - 1 - y
                if pixels[row * winW + col] <= inkThreshold {
                    return true
                }
            }
            return false
        }

        var inkMinX = baseMinX
        var inkMaxX = baseMaxX
        var inkMinY = baseMinY
        var inkMaxY = baseMaxY

        // 1. Vertical expansion over the original horizontal span
        if baseMaxY < limitMaxY {
            var blankRun = 0
            for y in baseMaxY..<limitMaxY {
                if rowHasInk(y, xRange: baseMinX..<baseMaxX) {
                    inkMaxY = y + 1
                    blankRun = 0
                } else {
                    blankRun += 1
                    if blankRun >= vertGapStop { break }
                }
            }
        }
        if baseMinY > limitMinY {
            var blankRun = 0
            for y in stride(from: baseMinY - 1, through: limitMinY, by: -1) {
                if rowHasInk(y, xRange: baseMinX..<baseMaxX) {
                    inkMinY = y
                    blankRun = 0
                } else {
                    blankRun += 1
                    if blankRun >= vertGapStop { break }
                }
            }
        }

        // 2. Horizontal expansion over the vertically-expanded span, clamped to any protected region overlapping it
        var horizLimitMinX = limitMinX
        var horizLimitMaxX = limitMaxX
        for p in protectedPx where p.maxY > CGFloat(inkMinY) && p.minY < CGFloat(inkMaxY) {
            if p.maxX <= CGFloat(baseMinX) {
                horizLimitMinX = max(horizLimitMinX, Int(ceil(p.maxX)))
            } else if p.minX < CGFloat(baseMinX) && p.maxX > CGFloat(baseMinX) {
                horizLimitMinX = baseMinX
            }
            if p.minX >= CGFloat(baseMaxX) {
                horizLimitMaxX = min(horizLimitMaxX, Int(floor(p.minX)))
            } else if p.minX < CGFloat(baseMaxX) && p.maxX > CGFloat(baseMaxX) {
                horizLimitMaxX = baseMaxX
            }
        }
        horizLimitMinX = min(horizLimitMinX, baseMinX)
        horizLimitMaxX = max(horizLimitMaxX, baseMaxX)

        if baseMinX > horizLimitMinX {
            var blankRun = 0
            for x in stride(from: baseMinX - 1, through: horizLimitMinX, by: -1) {
                if colHasInk(x, yRange: inkMinY..<inkMaxY) {
                    inkMinX = x
                    blankRun = 0
                } else {
                    blankRun += 1
                    if blankRun >= horizGapStop { break }
                }
            }
        }
        if baseMaxX < horizLimitMaxX {
            var blankRun = 0
            for x in baseMaxX..<horizLimitMaxX {
                if colHasInk(x, yRange: inkMinY..<inkMaxY) {
                    inkMaxX = x + 1
                    blankRun = 0
                } else {
                    blankRun += 1
                    if blankRun >= horizGapStop { break }
                }
            }
        }

        // 3. Re-check vertical edges over the newly widened horizontal span
        if inkMinX < baseMinX || inkMaxX > baseMaxX {
            var wideLimitMinY = limitMinY
            var wideLimitMaxY = limitMaxY
            for p in protectedPx where p.maxX > CGFloat(inkMinX) && p.minX < CGFloat(inkMaxX) {
                if p.maxY <= CGFloat(inkMinY) {
                    wideLimitMinY = max(wideLimitMinY, Int(ceil(p.maxY)))
                } else if p.minY < CGFloat(inkMinY) && p.maxY > CGFloat(inkMinY) {
                    wideLimitMinY = inkMinY
                }
                if p.minY >= CGFloat(inkMaxY) {
                    wideLimitMaxY = min(wideLimitMaxY, Int(floor(p.minY)))
                } else if p.minY < CGFloat(inkMaxY) && p.maxY > CGFloat(inkMaxY) {
                    wideLimitMaxY = inkMaxY
                }
            }
            wideLimitMinY = min(wideLimitMinY, inkMinY)
            wideLimitMaxY = max(wideLimitMaxY, inkMaxY)
            if inkMaxY < wideLimitMaxY {
                var blankRun = 0
                for y in inkMaxY..<wideLimitMaxY {
                    if rowHasInk(y, xRange: inkMinX..<inkMaxX) {
                        inkMaxY = y + 1
                        blankRun = 0
                    } else {
                        blankRun += 1
                        if blankRun >= vertGapStop { break }
                    }
                }
            }
            if inkMinY > wideLimitMinY {
                var blankRun = 0
                for y in stride(from: inkMinY - 1, through: wideLimitMinY, by: -1) {
                    if rowHasInk(y, xRange: inkMinX..<inkMaxX) {
                        inkMinY = y
                        blankRun = 0
                    } else {
                        blankRun += 1
                        if blankRun >= vertGapStop { break }
                    }
                }
            }
        }

        let finalMinX = min(mask.minX, CGFloat(inkMinX) / width)
        let finalMaxX = max(mask.maxX, CGFloat(inkMaxX) / width)
        let finalMinY = min(mask.minY, CGFloat(inkMinY) / height)
        let finalMaxY = max(mask.maxY, CGFloat(inkMaxY) / height)
        return CGRect(
            x: finalMinX,
            y: finalMinY,
            width: finalMaxX - finalMinX,
            height: finalMaxY - finalMinY
        )
    }

    private static func histogramLevel(_ histogram: [Int], fraction: Double) -> Int {
        let total = histogram.reduce(0, +)
        guard total > 0 else { return 0 }
        let rank = max(1, Int((Double(total) * fraction).rounded(.up)))
        var seen = 0
        for (level, count) in histogram.enumerated() {
            seen += count
            if seen >= rank { return level }
        }
        return histogram.count - 1
    }

    private static func renderImage(_ image: CGImage, masks: [CGRect]) throws -> CGImage {
        let width = CGFloat(image.width)
        let height = CGFloat(image.height)
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        guard let context = CGContext(data: nil, width: image.width, height: image.height,
                                      bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
            throw Failure(preview: nil)
        }
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(bounds)
        context.draw(image, in: bounds)
        context.setFillColor(gray: 0, alpha: 1)
        for mask in masks {
            guard !mask.isEmpty, !mask.isNull, !mask.isInfinite else { throw Failure(preview: nil) }
            let pixels = CGRect(x: mask.minX * width, y: mask.minY * height,
                                width: mask.width * width, height: mask.height * height)
            context.fill(pixels.integral.intersection(bounds))
        }
        guard let raster = context.makeImage() else {
            throw Failure(preview: nil)
        }
        return raster
    }

    /// Redraws receipt JPEG/PNG/WebP into an upright JPEG raster without metadata, capped at `receiptMaxLongEdge`
    /// and downscaled further only if the result is still > maxBytes.
    static func prepareJPEG(data: Data, contentType: String, maxBytes: Int = maxUploadBytes) throws -> Data {
        guard maxBytes > 0, maxBytes <= Self.maxUploadBytes,
              !data.isEmpty, data.count <= Self.maxReceiptInputBytes,
              Self.matches(data, contentType: contentType) else {
            throw Failure(preview: nil)
        }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) > 0,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
              let rawWidth = (properties[kCGImagePropertyPixelWidth as String] as? NSNumber)?.intValue,
              let rawHeight = (properties[kCGImagePropertyPixelHeight as String] as? NSNumber)?.intValue,
              (1...Self.maxReceiptPixelDimension).contains(rawWidth),
              (1...Self.maxReceiptPixelDimension).contains(rawHeight),
              Int64(rawWidth) * Int64(rawHeight) <= Self.maxReceiptPixelCount else {
            throw Failure(preview: nil)
        }
        guard let upright = CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            // ImageIO downsamples while decoding, so the full-size bitmap is never held; it never enlarges.
            kCGImageSourceThumbnailMaxPixelSize: min(max(rawWidth, rawHeight), Self.receiptMaxLongEdge),
            kCGImageSourceShouldCacheImmediately: true
        ] as CFDictionary),
              upright.width > 0, upright.height > 0 else {
            throw Failure(preview: nil)
        }

        var width = upright.width
        var height = upright.height
        var output = try Self.encodeCleanJPEG(upright, width: width, height: height, quality: Self.receiptJPEGQuality)

        for _ in 0..<Self.maxResizeAttempts where output.count > maxBytes && (width > 1 || height > 1) {
            let ratio = sqrt(Double(maxBytes) / Double(output.count)) * 0.9
            let scale = min(0.85, max(0.5, ratio))
            var nextWidth = max(1, Int((Double(width) * scale).rounded(.down)))
            var nextHeight = max(1, Int((Double(height) * scale).rounded(.down)))
            if nextWidth == width && width > 1 { nextWidth = width - 1 }
            if nextHeight == height && height > 1 { nextHeight = height - 1 }
            width = nextWidth
            height = nextHeight
            output = try Self.encodeCleanJPEG(upright, width: width, height: height, quality: Self.receiptJPEGQuality)
        }

        guard output.count <= maxBytes else {
            throw Failure(preview: nil)
        }
        return output
    }

    private static func encodeCleanJPEG(_ image: CGImage, width: Int, height: Int, quality: CGFloat) throws -> Data {
        try autoreleasepool {
            let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
            guard let context = CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            ) else {
                throw Failure(preview: nil)
            }
            context.interpolationQuality = .high
            let bounds = CGRect(x: 0, y: 0, width: width, height: height)
            context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
            context.fill(bounds)
            context.draw(image, in: bounds)
            guard let flattened = context.makeImage() else {
                throw Failure(preview: nil)
            }
            let destinationData = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(
                destinationData,
                "public.jpeg" as CFString,
                1,
                nil
            ) else {
                throw Failure(preview: nil)
            }
            let options: [CFString: Any] = [
                kCGImageDestinationLossyCompressionQuality: quality
            ]
            CGImageDestinationAddImage(destination, flattened, options as CFDictionary)
            guard CGImageDestinationFinalize(destination) else {
                throw Failure(preview: nil)
            }
            return try stripJPEGMetadata(destinationData as Data)
        }
    }

    static func matches(_ data: Data, contentType: String) -> Bool {
        let bytes = Array(data.prefix(12))
        switch contentType {
        case "image/jpeg": return bytes.starts(with: [0xff, 0xd8, 0xff])
        case "image/png": return bytes.starts(with: [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a])
        case "image/webp": return bytes.count >= 12 && String(bytes: bytes[0..<4], encoding: .ascii) == "RIFF" && String(bytes: bytes[8..<12], encoding: .ascii) == "WEBP"
        default: return false
        }
    }

    /// Removes APP1 (EXIF/XMP), APP3-13, APP15, and COM segments (including ImageIO's minimal sRGB APP1) before SOS.
    private static func stripJPEGMetadata(_ data: Data) throws -> Data {
        try data.withUnsafeBytes { rawBuffer in
            let bytes = rawBuffer.bindMemory(to: UInt8.self)
            guard bytes.count >= 4, bytes[0] == 0xff, bytes[1] == 0xd8 else {
                throw Failure(preview: nil)
            }
            var output = Data()
            output.reserveCapacity(bytes.count)
            output.append(contentsOf: [0xff, 0xd8])

            var index = 2
            var sawStartOfScan = false
            while index < bytes.count {
                guard bytes[index] == 0xff else { throw Failure(preview: nil) }
                while index < bytes.count, bytes[index] == 0xff { index += 1 }
                guard index < bytes.count else { throw Failure(preview: nil) }
                let marker = bytes[index]
                index += 1

                if marker == 0x00 { throw Failure(preview: nil) }
                if marker == 0xd9 {
                    output.append(contentsOf: [0xff, 0xd9])
                    break
                }
                if marker == 0xda {
                    sawStartOfScan = true
                    output.append(contentsOf: [0xff, 0xda])
                    if let base = bytes.baseAddress, index < bytes.count {
                        output.append(base.advanced(by: index), count: bytes.count - index)
                    }
                    break
                }
                if (0xd0...0xd7).contains(marker) || marker == 0x01 || marker == 0xd8 {
                    output.append(contentsOf: [0xff, marker])
                    continue
                }

                guard index + 2 <= bytes.count else { throw Failure(preview: nil) }
                let length = (Int(bytes[index]) << 8) | Int(bytes[index + 1])
                guard length >= 2, index + length <= bytes.count else { throw Failure(preview: nil) }

                let isMetadata = marker == 0xe1 || (0xe3...0xed).contains(marker) || marker == 0xef || marker == 0xfe
                if !isMetadata, let base = bytes.baseAddress {
                    output.append(contentsOf: [0xff, marker])
                    output.append(base.advanced(by: index), count: length)
                }
                index += length
            }

            guard sawStartOfScan else { throw Failure(preview: nil) }
            return output
        }
    }

}
