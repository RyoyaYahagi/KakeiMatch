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
        /// Optional 4-corner quadrilateral for barcode regions, in the same order as `regions`.
        let regionQuads: [KMBarcodeQuad?]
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
            regionQuads: [KMBarcodeQuad?] = [],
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
            self.regionQuads = regionQuads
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

        /// The 4-corner quad for region `index`, when available.
        func quad(at index: Int) -> KMBarcodeQuad? {
            regionQuads.indices.contains(index) ? regionQuads[index] : nil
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
                    kind: initial.kind(at: index),
                    quad: initial.quad(at: index)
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
                residualQuads: pass1.regions.indices.map { pass1.quad(at: $0) },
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
                    kind: pass2.kind(at: index),
                    quad: pass2.quad(at: index)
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
            regionKinds: detection.regionKinds.count == count ? keep.map { detection.regionKinds[$0] } : detection.regionKinds,
            regionQuads: detection.regionQuads.count == count ? keep.map { detection.regionQuads[$0] } : detection.regionQuads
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
        residualQuads: [KMBarcodeQuad?] = [],
        for image: CGImage,
        protected: [CGRect],
        defaultCharHeightPx: CGFloat?
    ) throws {
        for (index, region) in residualRegions.enumerated() {
            let kind = residualKinds.indices.contains(index) ? residualKinds[index] : .text
            let quad = residualQuads.indices.contains(index) ? residualQuads[index] : nil
            let shaped = try shapeMasks(
                region,
                for: image,
                protected: protected,
                defaultCharHeightPx: defaultCharHeightPx,
                kind: kind,
                quad: quad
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

    private struct BarcodeDetection: Sendable {
        var rect: CGRect
        let symbology: BarcodeSymbology
        var quad: KMBarcodeQuad?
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

    private static func mergeBarcodeDetections(
        _ primary: [BarcodeDetection],
        with extra: [BarcodeDetection]
    ) -> [BarcodeDetection] {
        var merged = primary
        for candidate in extra {
            if let idx = merged.firstIndex(where: { intersectionOverUnion($0.rect, candidate.rect) > 0.2 }) {
                merged[idx].rect = merged[idx].rect.union(candidate.rect)
                if let existingQuad = merged[idx].quad, let candidateQuad = candidate.quad {
                    merged[idx].quad = mergeQuads(existingQuad, candidateQuad)
                } else if merged[idx].quad == nil {
                    merged[idx].quad = candidate.quad
                }
            } else {
                merged.append(candidate)
            }
        }
        return merged
    }

    private static func mergeQuads(_ a: KMBarcodeQuad, _ b: KMBarcodeQuad) -> KMBarcodeQuad {
        let pTL = a.topLeft
        let pTR = a.topRight
        let pBR = a.bottomRight
        let pBL = a.bottomLeft
        let avgHX = 0.5 * ((pTR.x - pTL.x) + (pBR.x - pBL.x))
        let avgHY = 0.5 * ((pTR.y - pTL.y) + (pBR.y - pBL.y))
        let avgVX = 0.5 * ((pTL.x - pBL.x) + (pTR.x - pBR.x))
        let avgVY = 0.5 * ((pTL.y - pBL.y) + (pTR.y - pBR.y))
        let lenH = hypot(avgHX, avgHY)
        let lenV = hypot(avgVX, avgVY)
        let axisX = lenH >= lenV ? avgHX : avgVX
        let axisY = lenH >= lenV ? avgHY : avgVY
        let axisLen = hypot(axisX, axisY)
        guard axisLen > 1e-6 else { return a }
        let ux = axisX / axisLen
        let uy = axisY / axisLen
        let vx = -uy
        let vy = ux
        let allPoints = a.points + b.points
        var uMin = CGFloat.greatestFiniteMagnitude
        var uMax = -CGFloat.greatestFiniteMagnitude
        var vMin = CGFloat.greatestFiniteMagnitude
        var vMax = -CGFloat.greatestFiniteMagnitude
        for pt in allPoints {
            let u = pt.x * ux + pt.y * uy
            let v = pt.x * vx + pt.y * vy
            if u < uMin { uMin = u }
            if u > uMax { uMax = u }
            if v < vMin { vMin = v }
            if v > vMax { vMax = v }
        }
        func toPoint(_ u: CGFloat, _ v: CGFloat) -> CGPoint {
            CGPoint(
                x: min(1.0, max(0.0, u * ux + v * vx)),
                y: min(1.0, max(0.0, u * uy + v * vy))
            )
        }
        return KMBarcodeQuad(
            topLeft: toPoint(uMin, vMax),
            topRight: toPoint(uMax, vMax),
            bottomRight: toPoint(uMax, vMin),
            bottomLeft: toPoint(uMin, vMin)
        )
    }

    private static func mapNormalizedPointFromCrop(
        _ point: CGPoint,
        cropRect: CGRect,
        imageWidth: Int,
        imageHeight: Int
    ) -> CGPoint {
        let fullW = CGFloat(imageWidth)
        let fullH = CGFloat(imageHeight)
        let cropMinYVision = fullH - cropRect.maxY
        let px = cropRect.minX + point.x * cropRect.width
        let py = cropMinYVision + point.y * cropRect.height
        return CGPoint(
            x: min(1.0, max(0.0, px / fullW)),
            y: min(1.0, max(0.0, py / fullH))
        )
    }

    private static func detectBarcodesWithQuads(
        on image: CGImage,
        allowTiledFallback: Bool = true
    ) async throws -> [BarcodeDetection] {
        func runVision(on target: CGImage) async throws -> [BarcodeDetection] {
            let observations = try await DetectBarcodesRequest().perform(on: target)
            return observations.map { obs in
                let quad = KMBarcodeQuad(
                    topLeft: obs.topLeft.cgPoint,
                    topRight: obs.topRight.cgPoint,
                    bottomRight: obs.bottomRight.cgPoint,
                    bottomLeft: obs.bottomLeft.cgPoint
                )
                return BarcodeDetection(
                    rect: obs.boundingBox.cgRect,
                    symbology: obs.symbology,
                    quad: quad
                )
            }
        }

        try Task.checkCancellation()
        var found = try await runVision(on: image)

        for scale in [0.5, 0.25] as [CGFloat] {
            try Task.checkCancellation()
            guard let reduced = reducedCopy(of: image, scale: scale) else { continue }
            let extra: [BarcodeDetection]
            do {
                extra = try await runVision(on: reduced)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                continue
            }
            found = mergeBarcodeDetections(found, with: extra)
        }

        if allowTiledFallback && found.isEmpty {
            let tiles = barcodeTiles(imageWidth: image.width, imageHeight: image.height)
            for tile in tiles {
                try Task.checkCancellation()
                guard let cropped = image.cropping(to: tile.cropRect),
                      cropped.width > 0, cropped.height > 0 else {
                    continue
                }
                let tileDetections: [BarcodeDetection]
                do {
                    tileDetections = try await runVision(on: cropped)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    continue
                }
                let mapped: [BarcodeDetection] = tileDetections.compactMap { item in
                    guard let mappedRect = mapNormalizedRectFromCrop(
                        item.rect,
                        cropRect: tile.cropRect,
                        imageWidth: image.width,
                        imageHeight: image.height
                    ) else {
                        return nil
                    }
                    let mappedQuad: KMBarcodeQuad? = item.quad.map { q in
                        KMBarcodeQuad(
                            topLeft: mapNormalizedPointFromCrop(q.topLeft, cropRect: tile.cropRect, imageWidth: image.width, imageHeight: image.height),
                            topRight: mapNormalizedPointFromCrop(q.topRight, cropRect: tile.cropRect, imageWidth: image.width, imageHeight: image.height),
                            bottomRight: mapNormalizedPointFromCrop(q.bottomRight, cropRect: tile.cropRect, imageWidth: image.width, imageHeight: image.height),
                            bottomLeft: mapNormalizedPointFromCrop(q.bottomLeft, cropRect: tile.cropRect, imageWidth: image.width, imageHeight: image.height)
                        )
                    }
                    return BarcodeDetection(rect: mappedRect, symbology: item.symbology, quad: mappedQuad)
                }
                if !mapped.isEmpty {
                    found = mergeBarcodeDetections(found, with: mapped)
                }
            }
        }

        return found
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

    static let pixelBarcodeMaxCount = 6

    struct PixelBarcodeConfig: Sendable, Equatable {
        let maxCandidates: Int
        let minLocalContrast: Int
        let localWindowWidthPx: Int
        let minStripeWidthPx: Int
        let minStripeHeightPx: Int
        let maxStripeHeightImageFraction: CGFloat
        let minStripeAspectRatio: CGFloat
        let minRowTransitions: Int
        let minTransitionDensity: Double
        let maxTransitionDensity: Double
        let minDarkFraction: Double
        let maxDarkFraction: Double
        let maxBarWidthPx: Int
        let maxVerticalGapPx: Int
        let minColumnConsistency: Double
        let maxColumnVerticalTransitions: Double
        let minProjectionContrast: Double
        let minProjectionTransitions: Int
        let maxMedianRunWidthPx: Double
        let minQRModulePx: Double
        let maxQRModulePx: Double
        let qrFinderRatioTolerance: Double
        let qrFinderCenterTolerance: Double
        let qrFinderSizeRatioMax: Double
        let qrMinLegToFinderRatio: Double
        let qrMaxLegAspectRatio: Double
        let qrMaxRightAngleCosine: Double
        let qrMaxSideImageFraction: CGFloat
        let overlapExclusionIoU: CGFloat
        let ocrOverlapExclusionFraction: CGFloat

        static let `default` = PixelBarcodeConfig()

        init(
            maxCandidates: Int = KMVisionRedactor.pixelBarcodeMaxCount,
            minLocalContrast: Int = 16,
            localWindowWidthPx: Int = 64,
            minStripeWidthPx: Int = 60,
            minStripeHeightPx: Int = 18,
            maxStripeHeightImageFraction: CGFloat = 0.25,
            minStripeAspectRatio: CGFloat = 1.2,
            minRowTransitions: Int = 36,
            minTransitionDensity: Double = 0.11,
            maxTransitionDensity: Double = 0.90,
            minDarkFraction: Double = 0.15,
            maxDarkFraction: Double = 0.85,
            maxBarWidthPx: Int = 18,
            maxVerticalGapPx: Int = 4,
            minColumnConsistency: Double = 0.70,
            maxColumnVerticalTransitions: Double = 2.5,
            minProjectionContrast: Double = 14.0,
            minProjectionTransitions: Int = 36,
            maxMedianRunWidthPx: Double = 9.0,
            minQRModulePx: Double = 1.5,
            maxQRModulePx: Double = 40.0,
            qrFinderRatioTolerance: Double = 0.55,
            qrFinderCenterTolerance: Double = 1.2,
            qrFinderSizeRatioMax: Double = 1.8,
            qrMinLegToFinderRatio: Double = 2.0,
            qrMaxLegAspectRatio: Double = 1.35,
            qrMaxRightAngleCosine: Double = 0.35,
            qrMaxSideImageFraction: CGFloat = 0.70,
            overlapExclusionIoU: CGFloat = 0.15,
            ocrOverlapExclusionFraction: CGFloat = 0.25
        ) {
            self.maxCandidates = maxCandidates
            self.minLocalContrast = minLocalContrast
            self.localWindowWidthPx = localWindowWidthPx
            self.minStripeWidthPx = minStripeWidthPx
            self.minStripeHeightPx = minStripeHeightPx
            self.maxStripeHeightImageFraction = maxStripeHeightImageFraction
            self.minStripeAspectRatio = minStripeAspectRatio
            self.minRowTransitions = minRowTransitions
            self.minTransitionDensity = minTransitionDensity
            self.maxTransitionDensity = maxTransitionDensity
            self.minDarkFraction = minDarkFraction
            self.maxDarkFraction = maxDarkFraction
            self.maxBarWidthPx = maxBarWidthPx
            self.maxVerticalGapPx = maxVerticalGapPx
            self.minColumnConsistency = minColumnConsistency
            self.maxColumnVerticalTransitions = maxColumnVerticalTransitions
            self.minProjectionContrast = minProjectionContrast
            self.minProjectionTransitions = minProjectionTransitions
            self.maxMedianRunWidthPx = maxMedianRunWidthPx
            self.minQRModulePx = minQRModulePx
            self.maxQRModulePx = maxQRModulePx
            self.qrFinderRatioTolerance = qrFinderRatioTolerance
            self.qrFinderCenterTolerance = qrFinderCenterTolerance
            self.qrFinderSizeRatioMax = qrFinderSizeRatioMax
            self.qrMinLegToFinderRatio = qrMinLegToFinderRatio
            self.qrMaxLegAspectRatio = qrMaxLegAspectRatio
            self.qrMaxRightAngleCosine = qrMaxRightAngleCosine
            self.qrMaxSideImageFraction = qrMaxSideImageFraction
            self.overlapExclusionIoU = overlapExclusionIoU
            self.ocrOverlapExclusionFraction = ocrOverlapExclusionFraction
        }
    }

    struct PixelBarcodeCandidate: Equatable, Sendable {
        let rect: CGRect
        let kind: MaskKind
    }

    /// Renders `image` into an 8-bit DeviceGray buffer with row 0 at the top edge
    /// so pixel-level redetection fallbacks share a single orientation-invariant layout.
    static func makeGrayscaleRaster(from image: CGImage) -> GrayscaleRaster? {
        let width = image.width
        let height = image.height
        guard width > 0, height > 0 else { return nil }
        let (pixelCount, overflow) = width.multipliedReportingOverflow(by: height)
        guard !overflow else { return nil }

        // Pre-fill white so transparent regions do not read as dark ink on a matte DeviceGray context.
        var pixels = [UInt8](repeating: 255, count: pixelCount)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width,
                space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGImageAlphaInfo.none.rawValue
            ) else {
                return false
            }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return nil }
        return GrayscaleRaster(width: width, height: height, pixels: pixels)
    }

    /// Maps a Vision normalized box (bottom-left origin inside `cropRect`) back to full-image
    /// Vision normalized coordinates, accounting for `CGImage.cropping(to:)` using top-left coordinates.
    static func mapNormalizedRectFromCrop(
        _ rect: CGRect,
        cropRect: CGRect,
        imageWidth: Int,
        imageHeight: Int
    ) -> CGRect? {
        guard imageWidth > 0, imageHeight > 0,
              !rect.isNull, !rect.isEmpty, !rect.isInfinite,
              !cropRect.isNull, !cropRect.isEmpty, !cropRect.isInfinite,
              rect.minX.isFinite, rect.minY.isFinite, rect.width.isFinite, rect.height.isFinite,
              cropRect.minX.isFinite, cropRect.minY.isFinite, cropRect.width.isFinite, cropRect.height.isFinite else {
            return nil
        }

        let fullWidth = CGFloat(imageWidth)
        let fullHeight = CGFloat(imageHeight)

        let minX = (cropRect.minX + rect.minX * cropRect.width) / fullWidth
        let maxX = (cropRect.minX + rect.maxX * cropRect.width) / fullWidth
        // Convert crop bottom edge from CGImage top-left Y to Vision bottom-left Y before scaling.
        let cropBottomFromFullBottom = fullHeight - cropRect.maxY
        let minY = (cropBottomFromFullBottom + rect.minY * cropRect.height) / fullHeight
        let maxY = (cropBottomFromFullBottom + rect.maxY * cropRect.height) / fullHeight

        let mapped = CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
        let clamped = mapped.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        guard !clamped.isNull, !clamped.isEmpty else { return nil }
        return clamped
    }

    /// Computes overlapping tiles so Vision can re-scan small or long-receipt barcodes at higher
    /// effective resolution without slicing a barcode cleanly along a boundary.
    static func barcodeTiles(
        imageWidth: Int,
        imageHeight: Int,
        overlapRatio: CGFloat = barcodeTileOverlapRatio,
        maxTiles: Int = barcodeTileMaxCount,
        minTileSidePx: Int = barcodeTileMinSidePx
    ) -> [BarcodeTile] {
        guard imageWidth > 0, imageHeight > 0, maxTiles >= 2 else { return [] }

        // Cap overlap below 1.0 to avoid degenerate zero-stride tiling.
        let overlap = min(max(overlapRatio, 0), 0.5)
        let minSide = max(1, minTileSidePx)
        guard imageWidth >= minSide, imageHeight >= minSide else { return [] }
        let aspectHOverW = CGFloat(imageHeight) / CGFloat(imageWidth)
        let aspectWOverH = CGFloat(imageWidth) / CGFloat(imageHeight)

        var cols = 1
        var rows = 1

        if aspectHOverW >= 1.25 {
            rows = min(maxTiles, max(2, Int(aspectHOverW.rounded())))
            while rows > 1 {
                let tileLen = barcodeTileLength(total: imageHeight, count: rows, overlapRatio: overlap)
                if tileLen >= minSide && tileLen < imageHeight { break }
                rows -= 1
            }
        } else if aspectWOverH >= 1.25 {
            cols = min(maxTiles, max(2, Int(aspectWOverH.rounded())))
            while cols > 1 {
                let tileLen = barcodeTileLength(total: imageWidth, count: cols, overlapRatio: overlap)
                if tileLen >= minSide && tileLen < imageWidth { break }
                cols -= 1
            }
        } else {
            let halfW = barcodeTileLength(total: imageWidth, count: 2, overlapRatio: overlap)
            let halfH = barcodeTileLength(total: imageHeight, count: 2, overlapRatio: overlap)
            cols = (halfW >= minSide && halfW < imageWidth) ? 2 : 1
            rows = (halfH >= minSide && halfH < imageHeight) ? 2 : 1
            if cols * rows > maxTiles {
                if imageWidth >= imageHeight {
                    rows = 1
                } else {
                    cols = 1
                }
            }
        }

        guard cols * rows > 1 else { return [] }

        let tileWidth = barcodeTileLength(total: imageWidth, count: cols, overlapRatio: overlap)
        let tileHeight = barcodeTileLength(total: imageHeight, count: rows, overlapRatio: overlap)
        let xOrigins = barcodeTileOrigins(total: imageWidth, count: cols, tileLength: tileWidth)
        let yOrigins = barcodeTileOrigins(total: imageHeight, count: rows, tileLength: tileHeight)

        var tiles: [BarcodeTile] = []
        tiles.reserveCapacity(cols * rows)
        for y in yOrigins {
            for x in xOrigins {
                tiles.append(BarcodeTile(x: x, y: y, width: tileWidth, height: tileHeight))
            }
        }
        return tiles
    }

    private static func barcodeTileLength(total: Int, count: Int, overlapRatio: CGFloat) -> Int {
        guard count > 1 else { return total }
        // Solve L + (count - 1) * (1 - overlap) * L >= total so consecutive tiles never leave a gap.
        let spanFactor = 1 + CGFloat(count - 1) * (1 - overlapRatio)
        return min(total, max(1, Int(ceil(CGFloat(total) / spanFactor))))
    }

    private static func barcodeTileOrigins(total: Int, count: Int, tileLength: Int) -> [Int] {
        guard count > 1 else { return [0] }
        let maxOrigin = max(0, total - tileLength)
        return (0..<count).map { index in
            // Anchor the final tile to the exact image edge to prevent rounding gaps or out-of-bounds crops.
            if index == count - 1 {
                return maxOrigin
            }
            let raw = (Double(maxOrigin) * Double(index) / Double(count - 1)).rounded()
            return min(maxOrigin, max(0, Int(raw)))
        }
    }

    /// Runs full-resolution and reduced-scale barcode detection, falling back to overlapping tiles
    /// only when whole-image passes find nothing so normal receipts incur no extra Vision latency.
    static func detectBarcodes(
        on image: CGImage,
        allowTiledFallback: Bool = true,
        runDetector: (CGImage) async throws -> [(rect: CGRect, symbology: BarcodeSymbology)]
    ) async throws -> [(rect: CGRect, symbology: BarcodeSymbology)] {
        try Task.checkCancellation()
        var found = try await runDetector(image).map { (rect: $0.rect, tag: $0.symbology) }

        for scale in [0.5, 0.25] as [CGFloat] {
            try Task.checkCancellation()
            guard let reduced = reducedCopy(of: image, scale: scale) else { continue }
            let extra: [(rect: CGRect, symbology: BarcodeSymbology)]
            do {
                extra = try await runDetector(reduced)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // Only the full-resolution pass may fail redaction; auxiliary passes are best-effort.
                continue
            }
            found = mergeBarcodeBoxes(found, with: extra.map { (rect: $0.rect, tag: $0.symbology) })
        }

        if allowTiledFallback && found.isEmpty {
            let tiles = barcodeTiles(imageWidth: image.width, imageHeight: image.height)
            for tile in tiles {
                try Task.checkCancellation()
                guard let cropped = image.cropping(to: tile.cropRect),
                      cropped.width > 0, cropped.height > 0 else {
                    continue
                }
                let tileDetections: [(rect: CGRect, symbology: BarcodeSymbology)]
                do {
                    tileDetections = try await runDetector(cropped)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    continue
                }
                let mapped = tileDetections.compactMap { item -> (rect: CGRect, tag: BarcodeSymbology)? in
                    guard let mappedRect = mapNormalizedRectFromCrop(
                        item.rect,
                        cropRect: tile.cropRect,
                        imageWidth: image.width,
                        imageHeight: image.height
                    ) else {
                        return nil
                    }
                    return (rect: mappedRect, tag: item.symbology)
                }
                // Scan all tiles without early exit so receipts with multiple barcodes catch every symbol.
                if !mapped.isEmpty {
                    found = mergeBarcodeBoxes(found, with: mapped)
                }
            }
        }

        return found.map { (rect: $0.rect, symbology: $0.tag) }
    }

    /// Finds horizontal ink bands missed by primary OCR/barcodes and returns up to `config.maxBands`
    /// candidates ordered by descending `score` (ties broken top-to-bottom) so higher-priority
    /// header/footer bands are re-OCR'd first if work is bounded or cancelled.
    static func detectUncoveredInkBands(
        in raster: GrayscaleRaster,
        coveredBoxes: [CGRect],
        scanXRangeNormalized: ClosedRange<CGFloat>? = nil,
        medianCharHeight: CGFloat? = nil,
        config: InkBandConfig = .default
    ) -> [InkBandCandidate] {
        let width = raster.width
        let height = raster.height
        guard width > 0, height > 0,
              config.maxBands > 0, config.maxTotalHeightFraction > 0 else {
            return []
        }
        let (expectedPixels, overflow) = width.multipliedReportingOverflow(by: height)
        guard !overflow, raster.pixels.count >= expectedPixels else { return [] }

        let scanMinX: Int
        let scanMaxX: Int
        if let range = scanXRangeNormalized {
            let lower = max(0, min(1, range.lowerBound))
            let upper = max(lower, min(1, range.upperBound))
            scanMinX = max(0, min(width, Int(floor(lower * CGFloat(width)))))
            scanMaxX = max(scanMinX, min(width, Int(ceil(upper * CGFloat(width)))))
        } else {
            scanMinX = 0
            scanMaxX = width
        }
        let scanW = scanMaxX - scanMinX
        guard scanW > 0 else { return [] }

        var histogram = [Int](repeating: 0, count: 256)
        for row in 0..<height {
            let rowOffset = row * width
            for col in scanMinX..<scanMaxX {
                histogram[Int(raster.pixels[rowOffset + col])] += 1
            }
        }

        let paper = histogramLevel(histogram, fraction: inkPaperPercentile)
        // Compute inkFloor from pixels darker than paper - inkMinDepth so sparse pages (>95% paper)
        // still resolve true ink darkness instead of collapsing the 5th percentile onto paper white.
        let inkCutoff = paper - inkMinDepth
        guard inkCutoff >= 0 else { return [] }
        var darkHistogram = [Int](repeating: 0, count: 256)
        var darkTotal = 0
        for level in 0...inkCutoff {
            let count = histogram[level]
            darkHistogram[level] = count
            darkTotal += count
        }
        let minDarkPixels = max(1, max(config.minRowDarkPixels, Int(ceil(config.minRowDarkFraction * Double(scanW)))))
        guard darkTotal >= minDarkPixels else { return [] }

        let inkFloor = histogramLevel(darkHistogram, fraction: inkFloorPercentile)
        let contrast = max(0, paper - inkFloor)
        let depth = min(inkDelta, Int(Double(contrast) * inkDepthShare))
        guard depth >= inkMinDepth else { return [] }
        let inkThreshold = UInt8(max(0, min(255, paper - depth)))

        var rowHasInk = [Bool](repeating: false, count: height)
        var rowTransitions = [Int](repeating: 0, count: height)
        for row in 0..<height {
            let rowOffset = row * width
            var darkCount = 0
            var transitions = 0
            var prevDark = false
            for col in scanMinX..<scanMaxX {
                let isDark = raster.pixels[rowOffset + col] <= inkThreshold
                if isDark { darkCount += 1 }
                if col > scanMinX && isDark != prevDark { transitions += 1 }
                prevDark = isDark
            }
            let darkFraction = Double(darkCount) / Double(scanW)
            // Capping darkFraction excludes solid blackouts, existing redaction bars, and full-width horizontal rules.
            rowHasInk[row] = darkCount >= minDarkPixels && darkFraction <= config.maxRowDarkFraction
            rowTransitions[row] = transitions
        }

        var rowCovered = [Bool](repeating: false, count: height)
        for box in coveredBoxes {
            guard !box.isNull, !box.isEmpty, !box.isInfinite else { continue }
            let boxMinX = box.minX * CGFloat(width)
            let boxMaxX = box.maxX * CGFloat(width)
            if boxMaxX <= CGFloat(scanMinX) || boxMinX >= CGFloat(scanMaxX) { continue }
            let topRow = max(0, min(height, Int(floor((1.0 - box.maxY) * CGFloat(height)))))
            let bottomRow = max(topRow, min(height, Int(ceil((1.0 - box.minY) * CGFloat(height)))))
            if topRow < bottomRow {
                for row in topRow..<bottomRow {
                    rowCovered[row] = true
                }
            }
        }

        let charHeightPx: CGFloat
        if let medianCharHeight, medianCharHeight > 0 {
            charHeightPx = max(CGFloat(config.minBandHeightPx), medianCharHeight * CGFloat(height))
        } else {
            charHeightPx = max(CGFloat(config.minBandHeightPx), CGFloat(height) * 0.015)
        }
        let mergeGapPx = max(1, Int(ceil(config.mergeGapRatio * charHeightPx)))
        let minBandHeightPx = max(config.minBandHeightPx, Int(ceil(config.minBandHeightRatio * charHeightPx)))
        let ratioCapPx = Int(ceil(config.maxBandHeightRatio * charHeightPx))
        let imageCapPx = Int(ceil(config.maxBandHeightImageFraction * CGFloat(height)))
        let maxBandHeightPx = max(config.minMaxBandHeightPx, min(ratioCapPx, imageCapPx))

        var rawRuns: [(start: Int, end: Int)] = []
        var row = 0
        while row < height {
            if rowHasInk[row] && !rowCovered[row] {
                let start = row
                while row < height && rowHasInk[row] && !rowCovered[row] {
                    row += 1
                }
                rawRuns.append((start: start, end: row))
            } else {
                row += 1
            }
        }
        guard !rawRuns.isEmpty else { return [] }

        var mergedRuns: [(start: Int, end: Int)] = []
        for run in rawRuns {
            if let last = mergedRuns.last {
                let gap = run.start - last.end
                let gapHasCoveredRow = (last.end..<run.start).contains { rowCovered[$0] }
                // Merging across covered rows would re-OCR already-read lines instead of staying strictly additive.
                if gap <= mergeGapPx && !gapHasCoveredRow {
                    mergedRuns[mergedRuns.count - 1].end = run.end
                    continue
                }
            }
            mergedRuns.append(run)
        }

        struct FilteredBand {
            let start: Int
            let end: Int
            let wasSplit: Bool
        }

        var filteredBands: [FilteredBand] = []
        for run in mergedRuns {
            let bandHeight = run.end - run.start
            if bandHeight < minBandHeightPx { continue }
            if bandHeight <= maxBandHeightPx {
                filteredBands.append(FilteredBand(start: run.start, end: run.end, wasSplit: false))
                continue
            }
            // Oversized bands flush against the top or bottom border are almost always desk/background shadows rather than receipt text.
            if run.start == 0 || run.end == height || bandHeight > maxBandHeightPx * 2 {
                continue
            }
            let splitLower = max(run.start + minBandHeightPx, run.end - maxBandHeightPx)
            let splitUpper = min(run.end - minBandHeightPx, run.start + maxBandHeightPx)
            guard splitLower <= splitUpper else { continue }
            let mid = (run.start + run.end) / 2
            var bestSplit = mid
            var bestTransitions = Int.max
            var bestDist = Int.max
            for candidateRow in splitLower...splitUpper {
                let t = rowTransitions[candidateRow]
                let dist = abs(candidateRow - mid)
                if t < bestTransitions || (t == bestTransitions && dist < bestDist) {
                    bestTransitions = t
                    bestDist = dist
                    bestSplit = candidateRow
                }
            }
            filteredBands.append(FilteredBand(start: run.start, end: bestSplit, wasSplit: true))
            filteredBands.append(FilteredBand(start: bestSplit, end: run.end, wasSplit: true))
        }
        guard !filteredBands.isEmpty else { return [] }

        let padY = max(config.minPadYPx, Int(ceil(config.padYRatio * charHeightPx)))
        struct PaddedBand {
            var paddedStart: Int
            var paddedEnd: Int
            var rawStart: Int
            var rawEnd: Int
            let wasSplit: Bool
        }

        var paddedBands: [PaddedBand] = []
        for band in filteredBands {
            let pStart = max(0, band.start - padY)
            let pEnd = min(height, band.end + padY)
            if var last = paddedBands.last,
               !last.wasSplit && !band.wasSplit,
               pStart <= last.paddedEnd,
               !(last.rawEnd..<band.start).contains(where: { rowCovered[$0] }),
               (max(last.paddedEnd, pEnd) - last.paddedStart) <= maxBandHeightPx + 2 * padY {
                // Keeping split halves and covered-row-separated bands separate prevents oversized crops.
                last.paddedEnd = max(last.paddedEnd, pEnd)
                last.rawEnd = max(last.rawEnd, band.end)
                paddedBands[paddedBands.count - 1] = last
            } else {
                paddedBands.append(PaddedBand(
                    paddedStart: pStart,
                    paddedEnd: pEnd,
                    rawStart: band.start,
                    rawEnd: band.end,
                    wasSplit: band.wasSplit
                ))
            }
        }

        var candidates: [InkBandCandidate] = []
        candidates.reserveCapacity(paddedBands.count)
        for band in paddedBands {
            let cropH = band.paddedEnd - band.paddedStart
            guard cropH > 0 else { continue }

            var inkRowCount = 0
            var totalTransitions = 0
            for r in band.rawStart..<band.rawEnd where rowHasInk[r] && !rowCovered[r] {
                inkRowCount += 1
                totalTransitions += rowTransitions[r]
            }
            guard inkRowCount > 0 else { continue }

            let centerFraction = Double(band.rawStart + band.rawEnd) / (2.0 * Double(height))
            // Header and footer regions hold the highest concentration of missed PII (phone, store contact, card PAN, member ID).
            let positionWeight: Double
            if centerFraction <= 0.35 {
                positionWeight = 1.5
            } else if centerFraction >= 0.75 {
                positionWeight = 1.4
            } else {
                positionWeight = 1.0
            }

            let rawHeightRatio = CGFloat(band.rawEnd - band.rawStart) / max(1, charHeightPx)
            let heightFitness: Double
            if (0.7...2.5).contains(rawHeightRatio) {
                heightFitness = 1.0
            } else if rawHeightRatio < 0.7 {
                heightFitness = Double(max(0.2, rawHeightRatio / 0.7))
            } else {
                heightFitness = Double(max(0.2, 2.5 / rawHeightRatio))
            }

            let meanTransitions = Double(totalTransitions) / Double(inkRowCount)
            let transitionDensity = min(1.0, meanTransitions / max(8.0, Double(scanW) * 0.04))
            let score = positionWeight * (0.55 * transitionDensity + 0.45 * heightFitness)

            let cropRect = CGRect(
                x: CGFloat(scanMinX),
                y: CGFloat(band.paddedStart),
                width: CGFloat(scanW),
                height: CGFloat(cropH)
            )
            let normalizedRect = mapNormalizedRectFromCrop(
                CGRect(x: 0, y: 0, width: 1, height: 1),
                cropRect: cropRect,
                imageWidth: width,
                imageHeight: height
            ) ?? .zero
            candidates.append(InkBandCandidate(cropRect: cropRect, normalizedRect: normalizedRect, score: score))
        }

        let ranked = candidates.sorted { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return lhs.cropRect.minY < rhs.cropRect.minY
        }

        let maxTotalHeightPx = Int(floor(config.maxTotalHeightFraction * CGFloat(height)))
        var selected: [InkBandCandidate] = []
        var accumulatedHeightPx = 0
        for candidate in ranked {
            if selected.count >= config.maxBands { break }
            let candidateHeightPx = Int(candidate.cropRect.height.rounded())
            if accumulatedHeightPx + candidateHeightPx > maxTotalHeightPx { continue }
            selected.append(candidate)
            accumulatedHeightPx += candidateHeightPx
        }
        return selected
    }

    /// Detects 1D vertical-stripe barcodes and 2D QR finder-pattern regions directly from grayscale pixels
    /// as a fallback when Vision's barcode detector returns nothing in those regions.
    static func detectPixelBarcodeRegions(
        in raster: GrayscaleRaster,
        coveredBarcodeBoxes: [CGRect],
        ocrBoxes: [CGRect] = [],
        config: PixelBarcodeConfig = .default
    ) -> [PixelBarcodeCandidate] {
        let width = raster.width
        let height = raster.height
        guard width > 0, height > 0, config.maxCandidates > 0 else { return [] }
        let (expectedPixels, overflow) = width.multipliedReportingOverflow(by: height)
        guard !overflow, raster.pixels.count >= expectedPixels else { return [] }

        let stripeCandidates = detectPixel1DStripeBarcodes(in: raster, config: config)
        let qrCandidates = detectPixelQRCodes(in: raster, config: config)

        var combined: [PixelBarcodeCandidate] = []
        for candidate in qrCandidates + stripeCandidates {
            if combined.count >= config.maxCandidates { break }
            let overlapsExistingBarcode = coveredBarcodeBoxes.contains { box in
                guard !box.isNull, !box.isEmpty, !box.isInfinite else { return false }
                if intersectionOverUnion(box, candidate.rect) >= config.overlapExclusionIoU {
                    return true
                }
                let inter = box.intersection(candidate.rect)
                guard !inter.isNull, !inter.isEmpty else { return false }
                let minArea = min(box.width * box.height, candidate.rect.width * candidate.rect.height)
                return minArea > 0 && (inter.width * inter.height) / minArea >= 0.40
            }
            if overlapsExistingBarcode { continue }

            // Never mask over regions where Vision OCR already recognized text lines.
            let overlapsOCR = ocrBoxes.contains { box in
                guard !box.isNull, !box.isEmpty, !box.isInfinite else { return false }
                let inter = box.intersection(candidate.rect)
                guard !inter.isNull, !inter.isEmpty else { return false }
                let minArea = min(box.width * box.height, candidate.rect.width * candidate.rect.height)
                return minArea > 0 && (inter.width * inter.height) / minArea >= config.ocrOverlapExclusionFraction
            }
            if overlapsOCR { continue }

            let overlapsSelf = combined.contains {
                intersectionOverUnion($0.rect, candidate.rect) >= config.overlapExclusionIoU
            }
            if overlapsSelf { continue }

            combined.append(candidate)
        }
        return combined
    }

    private static func binarizeRowLocally(
        pixels: [UInt8],
        rowOffset: Int,
        width: Int,
        windowWidth: Int,
        minContrast: Int,
        into isDark: inout [Bool],
        thresholds: inout [UInt8]
    ) {
        let halfWin = max(8, windowWidth / 2)
        let chunkCount = (width + halfWin - 1) / halfWin
        var chunkMin = [Int](repeating: 255, count: chunkCount)
        var chunkMax = [Int](repeating: 0, count: chunkCount)

        for chunkIdx in 0..<chunkCount {
            let start = chunkIdx * halfWin
            let end = min(width, start + halfWin)
            var lo = 255
            var hi = 0
            for col in start..<end {
                let v = Int(pixels[rowOffset + col])
                if v < lo { lo = v }
                if v > hi { hi = v }
            }
            chunkMin[chunkIdx] = lo
            chunkMax[chunkIdx] = hi
        }

        for chunkIdx in 0..<chunkCount {
            let start = chunkIdx * halfWin
            let end = min(width, start + halfWin)
            let prevIdx = max(0, chunkIdx - 1)
            let nextIdx = min(chunkCount - 1, chunkIdx + 1)
            let winMin = min(chunkMin[chunkIdx], min(chunkMin[prevIdx], chunkMin[nextIdx]))
            let winMax = max(chunkMax[chunkIdx], max(chunkMax[prevIdx], chunkMax[nextIdx]))
            let contrast = winMax - winMin
            if contrast < minContrast {
                for col in start..<end {
                    isDark[col] = false
                    thresholds[col] = 0
                }
            } else {
                let threshold = UInt8((winMin + winMax) / 2)
                for col in start..<end {
                    thresholds[col] = threshold
                    isDark[col] = pixels[rowOffset + col] < threshold
                }
            }
        }
    }

    private static func detectPixel1DStripeBarcodes(
        in raster: GrayscaleRaster,
        config: PixelBarcodeConfig
    ) -> [PixelBarcodeCandidate] {
        let width = raster.width
        let height = raster.height
        guard width >= config.minStripeWidthPx, height >= config.minStripeHeightPx else { return [] }

        struct RowSegment {
            let row: Int
            let startX: Int
            let endX: Int
        }

        struct StripeGroup {
            var minX: Int
            var maxX: Int
            var minRow: Int
            var maxRow: Int
            var lastRow: Int
        }

        var isDark = [Bool](repeating: false, count: width)
        var thresholds = [UInt8](repeating: 0, count: width)
        var groups: [StripeGroup] = []
        let rowStep = height > 1200 ? 2 : 1

        for row in stride(from: 0, to: height, by: rowStep) {
            let rowOffset = row * width
            binarizeRowLocally(
                pixels: raster.pixels,
                rowOffset: rowOffset,
                width: width,
                windowWidth: config.localWindowWidthPx,
                minContrast: config.minLocalContrast,
                into: &isDark,
                thresholds: &thresholds
            )

            // Collect horizontal transition positions along the row.
            var segStart = -1
            var segLastTransition = -1
            var transitions = 0
            var rowSegments: [RowSegment] = []

            func finalizeSegment(endX: Int) {
                guard segStart >= 0 else { return }
                let segW = endX - segStart
                guard segW >= config.minStripeWidthPx,
                      transitions >= config.minRowTransitions else {
                    return
                }
                let density = Double(transitions) / Double(segW)
                guard density >= config.minTransitionDensity,
                      density <= config.maxTransitionDensity else {
                    return
                }
                var darkCount = 0
                for col in segStart..<endX where isDark[col] {
                    darkCount += 1
                }
                let darkFrac = Double(darkCount) / Double(segW)
                guard darkFrac >= config.minDarkFraction,
                      darkFrac <= config.maxDarkFraction else {
                    return
                }
                rowSegments.append(RowSegment(row: row, startX: segStart, endX: endX))
            }

            for col in 1..<width {
                if isDark[col] != isDark[col - 1] {
                    if segStart < 0 {
                        segStart = max(0, col - min(config.maxBarWidthPx, col))
                        segLastTransition = col
                        transitions = 1
                    } else if col - segLastTransition <= config.maxBarWidthPx {
                        segLastTransition = col
                        transitions += 1
                    } else {
                        let endX = min(width, segLastTransition + min(config.maxBarWidthPx, width - segLastTransition))
                        finalizeSegment(endX: endX)
                        segStart = max(0, col - min(config.maxBarWidthPx, col))
                        segLastTransition = col
                        transitions = 1
                    }
                }
            }
            if segStart >= 0 {
                let endX = min(width, segLastTransition + min(config.maxBarWidthPx, width - segLastTransition))
                finalizeSegment(endX: endX)
            }

            for seg in rowSegments {
                let segW = seg.endX - seg.startX
                var matchedIdx: Int?
                for idx in groups.indices.reversed() {
                    if seg.row - groups[idx].lastRow > config.maxVerticalGapPx { continue }
                    let overlap = min(groups[idx].maxX, seg.endX) - max(groups[idx].minX, seg.startX)
                    let minW = min(groups[idx].maxX - groups[idx].minX, segW)
                    if overlap > 0 && Double(overlap) >= 0.5 * Double(minW) {
                        matchedIdx = idx
                        break
                    }
                }
                if let idx = matchedIdx {
                    groups[idx].minX = min(groups[idx].minX, seg.startX)
                    groups[idx].maxX = max(groups[idx].maxX, seg.endX)
                    groups[idx].maxRow = seg.row + 1
                    groups[idx].lastRow = seg.row
                } else {
                    groups.append(StripeGroup(
                        minX: seg.startX,
                        maxX: seg.endX,
                        minRow: seg.row,
                        maxRow: seg.row + 1,
                        lastRow: seg.row
                    ))
                }
            }
        }

        let maxBoxHeightPx = max(config.minStripeHeightPx, Int(ceil(config.maxStripeHeightImageFraction * CGFloat(height))))
        var results: [PixelBarcodeCandidate] = []

        for group in groups {
            let boxW = group.maxX - group.minX
            let boxH = group.maxRow - group.minRow
            guard boxW >= config.minStripeWidthPx,
                  boxH >= config.minStripeHeightPx,
                  boxH <= maxBoxHeightPx,
                  CGFloat(boxW) / CGFloat(boxH) >= config.minStripeAspectRatio else {
                continue
            }

            // Compute vertical column projection and column-wise vertical consistency.
            var colMean = [Double](repeating: 0, count: boxW)
            for row in group.minRow..<group.maxRow {
                let rowOffset = row * width
                for i in 0..<boxW {
                    colMean[i] += Double(raster.pixels[rowOffset + group.minX + i])
                }
            }
            for i in 0..<boxW {
                colMean[i] /= Double(boxH)
            }

            // Local adaptive thresholds on the 1D vertical projection.
            let halfWin = max(8, config.localWindowWidthPx / 2)
            let chunkCount = (boxW + halfWin - 1) / halfWin
            var chunkMin = [Double](repeating: 255, count: chunkCount)
            var chunkMax = [Double](repeating: 0, count: chunkCount)
            for c in 0..<chunkCount {
                let s = c * halfWin
                let e = min(boxW, s + halfWin)
                var lo = 255.0
                var hi = 0.0
                for i in s..<e {
                    if colMean[i] < lo { lo = colMean[i] }
                    if colMean[i] > hi { hi = colMean[i] }
                }
                chunkMin[c] = lo
                chunkMax[c] = hi
            }

            var projDark = [Bool](repeating: false, count: boxW)
            var projThresh = [Double](repeating: 0, count: boxW)
            var maxLocalContrast = 0.0
            for c in 0..<chunkCount {
                let s = c * halfWin
                let e = min(boxW, s + halfWin)
                let prev = max(0, c - 1)
                let next = min(chunkCount - 1, c + 1)
                let winMin = min(chunkMin[c], min(chunkMin[prev], chunkMin[next]))
                let winMax = max(chunkMax[c], max(chunkMax[prev], chunkMax[next]))
                let contrast = winMax - winMin
                if contrast > maxLocalContrast { maxLocalContrast = contrast }
                if contrast >= config.minProjectionContrast {
                    let t = (winMin + winMax) * 0.5
                    for i in s..<e {
                        projThresh[i] = t
                        projDark[i] = colMean[i] < t
                    }
                }
            }
            guard maxLocalContrast >= config.minProjectionContrast else { continue }

            // Trim leading/trailing quiet margins on the projection.
            var firstDark = -1
            var lastDark = -1
            for i in 0..<boxW where projDark[i] {
                if firstDark < 0 { firstDark = i }
                lastDark = i
            }
            guard firstDark >= 0, lastDark - firstDark + 1 >= config.minStripeWidthPx else { continue }

            let trimmedStart = firstDark
            let trimmedEnd = lastDark + 1
            let trimmedW = trimmedEnd - trimmedStart

            var projTransitions = 0
            var runWidths: [Int] = []
            var currentRun = 1
            for i in (trimmedStart + 1)..<trimmedEnd {
                if projDark[i] != projDark[i - 1] {
                    projTransitions += 1
                    runWidths.append(currentRun)
                    currentRun = 1
                } else {
                    currentRun += 1
                }
            }
            runWidths.append(currentRun)
            let projDensity = Double(projTransitions) / Double(trimmedW)
            guard projTransitions >= config.minProjectionTransitions,
                  projDensity >= config.minTransitionDensity,
                  projDensity <= config.maxTransitionDensity,
                  !runWidths.isEmpty else {
                continue
            }
            let sortedRuns = runWidths.sorted()
            let medianRun = Double(sortedRuns[sortedRuns.count / 2])
            guard medianRun <= config.maxMedianRunWidthPx else { continue }

            // Verify vertical column consistency across the trimmed width (rejects text lines).
            var consistentColumns = 0
            var totalVerticalTransitions = 0
            let maxAllowedColVTrans = max(2, boxH / 12)
            for i in trimmedStart..<trimmedEnd {
                let col = group.minX + i
                let thresh = projThresh[i]
                guard thresh > 0 else { continue }
                var darkRows = 0
                var vTrans = 0
                var prevDark = false
                for row in group.minRow..<group.maxRow {
                    let d = Double(raster.pixels[row * width + col]) < thresh
                    if d { darkRows += 1 }
                    if row > group.minRow && d != prevDark { vTrans += 1 }
                    prevDark = d
                }
                totalVerticalTransitions += vTrans
                let darkFrac = Double(darkRows) / Double(boxH)
                if (darkFrac >= 0.70 || darkFrac <= 0.30) && vTrans <= maxAllowedColVTrans {
                    consistentColumns += 1
                }
            }

            let consistency = Double(consistentColumns) / Double(trimmedW)
            let meanVTrans = Double(totalVerticalTransitions) / Double(trimmedW)
            guard consistency >= config.minColumnConsistency,
                  meanVTrans <= config.maxColumnVerticalTransitions else {
                continue
            }

            let finalMinX = group.minX + trimmedStart
            let finalMaxX = group.minX + trimmedEnd
            let normRect = CGRect(
                x: CGFloat(finalMinX) / CGFloat(width),
                y: CGFloat(height - group.maxRow) / CGFloat(height),
                width: CGFloat(finalMaxX - finalMinX) / CGFloat(width),
                height: CGFloat(boxH) / CGFloat(height)
            ).intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
            guard !normRect.isNull, !normRect.isEmpty else { continue }
            results.append(PixelBarcodeCandidate(rect: normRect, kind: .barcode1D))
        }

        return results
    }

    private static func matchesFinderRatio(
        _ r0: Int, _ r1: Int, _ r2: Int, _ r3: Int, _ r4: Int,
        config: PixelBarcodeConfig
    ) -> Bool {
        let total = r0 + r1 + r2 + r3 + r4
        guard total >= 7 else { return false }
        let unit = Double(total) / 7.0
        guard unit >= config.minQRModulePx, unit <= config.maxQRModulePx else { return false }
        let tol = max(1.0, config.qrFinderRatioTolerance * unit)
        let centerTol = max(1.5, config.qrFinderCenterTolerance * unit)
        return abs(Double(r0) - unit) <= tol
            && abs(Double(r1) - unit) <= tol
            && abs(Double(r2) - 3.0 * unit) <= centerTol
            && abs(Double(r3) - unit) <= tol
            && abs(Double(r4) - unit) <= tol
    }

    private static func detectPixelQRCodes(
        in raster: GrayscaleRaster,
        config: PixelBarcodeConfig
    ) -> [PixelBarcodeCandidate] {
        let width = raster.width
        let height = raster.height
        guard width >= 21, height >= 21 else { return [] }

        struct FinderCluster {
            var sumX: Double
            var sumY: Double
            var sumSize: Double
            var count: Int

            var centerX: Double { sumX / Double(count) }
            var centerY: Double { sumY / Double(count) }
            var size: Double { sumSize / Double(count) }
        }

        var isDark = [Bool](repeating: false, count: width)
        var thresholds = [UInt8](repeating: 0, count: width)
        var clusters: [FinderCluster] = []
        let rowStep = height > 800 ? 2 : 1

        for row in stride(from: 0, to: height, by: rowStep) {
            let rowOffset = row * width
            binarizeRowLocally(
                pixels: raster.pixels,
                rowOffset: rowOffset,
                width: width,
                windowWidth: config.localWindowWidthPx,
                minContrast: config.minLocalContrast,
                into: &isDark,
                thresholds: &thresholds
            )

            // Track 5 alternating runs: [Dark, Light, Dark, Light, Dark].
            var runs = [0, 0, 0, 0, 0]
            var currentState = 0 // 0=dark, 1=light, 2=dark, 3=light, 4=dark; -1=uninitialized

            for col in 0..<width {
                let d = isDark[col]
                if currentState < 0 {
                    if d {
                        currentState = 0
                        runs = [1, 0, 0, 0, 0]
                    }
                    continue
                }
                let expectDark = (currentState % 2 == 0)
                if d == expectDark {
                    runs[currentState] += 1
                } else if currentState < 4 {
                    currentState += 1
                    runs[currentState] = 1
                } else {
                    // Finished a 5-run [D, L, D, L, D] ending at col - 1.
                    if matchesFinderRatio(runs[0], runs[1], runs[2], runs[3], runs[4], config: config) {
                        let totalH = runs[0] + runs[1] + runs[2] + runs[3] + runs[4]
                        let cx = col - runs[4] - runs[3] - runs[2] / 2
                        if cx >= 0, cx < width, thresholds[cx] > 0 {
                            let thresh = thresholds[cx]
                            if let (cy, totalV) = crossCheckVerticalFinder(
                                pixels: raster.pixels,
                                width: width,
                                height: height,
                                cx: cx,
                                startY: row,
                                threshold: thresh,
                                expectedTotal: totalH,
                                config: config
                            ),
                               crossCheckDiagonalFinder(
                                pixels: raster.pixels,
                                width: width,
                                height: height,
                                cx: cx,
                                cy: cy,
                                threshold: thresh,
                                expectedTotal: (totalH + totalV) / 2,
                                config: config
                               ) {
                                let estSize = Double(totalH + totalV) * 0.5
                                var merged = false
                                for idx in clusters.indices {
                                    let dx = Double(cx) - clusters[idx].centerX
                                    let dy = Double(cy) - clusters[idx].centerY
                                    let dist = hypot(dx, dy)
                                    let existingSize = clusters[idx].size
                                    if dist <= 0.5 * max(estSize, existingSize)
                                        && max(estSize, existingSize) / max(1.0, min(estSize, existingSize)) <= 1.5 {
                                        clusters[idx].sumX += Double(cx)
                                        clusters[idx].sumY += Double(cy)
                                        clusters[idx].sumSize += estSize
                                        clusters[idx].count += 1
                                        merged = true
                                        break
                                    }
                                }
                                if !merged {
                                    clusters.append(FinderCluster(
                                        sumX: Double(cx),
                                        sumY: Double(cy),
                                        sumSize: estSize,
                                        count: 1
                                    ))
                                }
                            }
                        }
                    }
                    // Shift runs left by 2: [r2, r3, r4, 1(light), 0].
                    runs = [runs[2], runs[3], runs[4], 1, 0]
                    currentState = 3
                }
            }
        }

        // Require at least 2 scanline confirmations per finder center to filter single-row coincidences.
        let confirmed = clusters.filter { $0.count >= 2 }
        guard confirmed.count >= 3 else { return [] }

        let maxSidePx = config.qrMaxSideImageFraction * CGFloat(min(width, height))
        var results: [PixelBarcodeCandidate] = []

        for i in 0..<(confirmed.count - 2) {
            for j in (i + 1)..<(confirmed.count - 1) {
                for k in (j + 1)..<confirmed.count {
                    let a = confirmed[i]
                    let b = confirmed[j]
                    let c = confirmed[k]

                    let minS = min(a.size, min(b.size, c.size))
                    let maxS = max(a.size, max(b.size, c.size))
                    guard minS > 0, maxS / minS <= config.qrFinderSizeRatioMax else { continue }
                    let meanFinderSize = (a.size + b.size + c.size) / 3.0

                    let dab = hypot(a.centerX - b.centerX, a.centerY - b.centerY)
                    let dbc = hypot(b.centerX - c.centerX, b.centerY - c.centerY)
                    let dca = hypot(c.centerX - a.centerX, c.centerY - a.centerY)

                    // Identify right-angle vertex opposite the longest side.
                    let topLeft: FinderCluster
                    let p1: FinderCluster
                    let p2: FinderCluster
                    let leg1: Double
                    let leg2: Double
                    if dab >= dbc && dab >= dca {
                        topLeft = c; p1 = a; p2 = b; leg1 = dca; leg2 = dbc
                    } else if dbc >= dab && dbc >= dca {
                        topLeft = a; p1 = b; p2 = c; leg1 = dab; leg2 = dca
                    } else {
                        topLeft = b; p1 = a; p2 = c; leg1 = dab; leg2 = dbc
                    }

                    let shortLeg = min(leg1, leg2)
                    let longLeg = max(leg1, leg2)
                    guard shortLeg >= config.qrMinLegToFinderRatio * meanFinderSize,
                          CGFloat(longLeg) <= maxSidePx,
                          longLeg / max(1.0, shortLeg) <= config.qrMaxLegAspectRatio else {
                        continue
                    }

                    let v1x = p1.centerX - topLeft.centerX
                    let v1y = p1.centerY - topLeft.centerY
                    let v2x = p2.centerX - topLeft.centerX
                    let v2y = p2.centerY - topLeft.centerY
                    let dot = v1x * v2x + v1y * v2y
                    let cosTheta = abs(dot) / max(1e-6, leg1 * leg2)
                    guard cosTheta <= config.qrMaxRightAngleCosine else { continue }

                    // Infer 4th corner and expand by half finder size to cover outer edges of the QR code.
                    let p4x = p1.centerX + p2.centerX - topLeft.centerX
                    let p4y = p1.centerY + p2.centerY - topLeft.centerY
                    let pad = 0.55 * meanFinderSize
                    let minX = max(0, Int(floor(min(min(topLeft.centerX, p1.centerX), min(p2.centerX, p4x)) - pad)))
                    let maxX = min(width, Int(ceil(max(max(topLeft.centerX, p1.centerX), max(p2.centerX, p4x)) + pad)))
                    let minY = max(0, Int(floor(min(min(topLeft.centerY, p1.centerY), min(p2.centerY, p4y)) - pad)))
                    let maxY = min(height, Int(ceil(max(max(topLeft.centerY, p1.centerY), max(p2.centerY, p4y)) + pad)))

                    let boxW = maxX - minX
                    let boxH = maxY - minY
                    guard boxW >= 21, boxH >= 21 else { continue }

                    // Verify interior contains data-module transitions.
                    let midRow = (minY + maxY) / 2
                    let midRowOffset = midRow * width
                    var midMin = 255
                    var midMax = 0
                    for x in minX..<maxX {
                        let v = Int(raster.pixels[midRowOffset + x])
                        if v < midMin { midMin = v }
                        if v > midMax { midMax = v }
                    }
                    guard midMax - midMin >= config.minLocalContrast else { continue }
                    let midThresh = UInt8((midMin + midMax) / 2)
                    var midTransitions = 0
                    var prevD = raster.pixels[midRowOffset + minX] < midThresh
                    for x in (minX + 1)..<maxX {
                        let d = raster.pixels[midRowOffset + x] < midThresh
                        if d != prevD { midTransitions += 1 }
                        prevD = d
                    }
                    guard midTransitions >= 6 else { continue }

                    let normRect = CGRect(
                        x: CGFloat(minX) / CGFloat(width),
                        y: CGFloat(height - maxY) / CGFloat(height),
                        width: CGFloat(boxW) / CGFloat(width),
                        height: CGFloat(boxH) / CGFloat(height)
                    ).intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
                    guard !normRect.isNull, !normRect.isEmpty else { continue }
                    results.append(PixelBarcodeCandidate(rect: normRect, kind: .barcode2D))
                }
            }
        }

        return results
    }

    private static func crossCheckVerticalFinder(
        pixels: [UInt8],
        width: Int,
        height: Int,
        cx: Int,
        startY: Int,
        threshold: UInt8,
        expectedTotal: Int,
        config: PixelBarcodeConfig
    ) -> (cy: Int, total: Int)? {
        let maxSearch = max(24, expectedTotal * 2)
        let minY = max(0, startY - maxSearch)
        let maxY = min(height - 1, startY + maxSearch)
        guard pixels[startY * width + cx] < threshold else { return nil }

        // Center dark run up & down.
        var up = startY
        while up > minY && pixels[(up - 1) * width + cx] < threshold { up -= 1 }
        var down = startY
        while down < maxY && pixels[(down + 1) * width + cx] < threshold { down += 1 }
        let r2 = down - up + 1

        // Upper light (r1) and outer dark (r0).
        var r1 = 0
        var y = up - 1
        while y >= minY && pixels[y * width + cx] >= threshold { r1 += 1; y -= 1 }
        guard r1 > 0 else { return nil }
        var r0 = 0
        while y >= minY && pixels[y * width + cx] < threshold { r0 += 1; y -= 1 }
        guard r0 > 0 else { return nil }

        // Lower light (r3) and outer dark (r4).
        var r3 = 0
        y = down + 1
        while y <= maxY && pixels[y * width + cx] >= threshold { r3 += 1; y += 1 }
        guard r3 > 0 else { return nil }
        var r4 = 0
        while y <= maxY && pixels[y * width + cx] < threshold { r4 += 1; y += 1 }
        guard r4 > 0 else { return nil }

        guard matchesFinderRatio(r0, r1, r2, r3, r4, config: config) else { return nil }
        let total = r0 + r1 + r2 + r3 + r4
        guard abs(Double(total - expectedTotal)) <= 0.45 * Double(max(total, expectedTotal)) else { return nil }
        let cy = (up + down) / 2
        return (cy: cy, total: total)
    }

    private static func crossCheckDiagonalFinder(
        pixels: [UInt8],
        width: Int,
        height: Int,
        cx: Int,
        cy: Int,
        threshold: UInt8,
        expectedTotal: Int,
        config: PixelBarcodeConfig
    ) -> Bool {
        let maxSteps = max(24, expectedTotal * 2)
        guard cx >= 0, cx < width, cy >= 0, cy < height,
              pixels[cy * width + cx] < threshold else {
            return false
        }

        var negSteps = 0
        while negSteps < maxSteps {
            let nx = cx - negSteps - 1
            let ny = cy - negSteps - 1
            if nx < 0 || ny < 0 || pixels[ny * width + nx] >= threshold { break }
            negSteps += 1
        }
        var posSteps = 0
        while posSteps < maxSteps {
            let nx = cx + posSteps + 1
            let ny = cy + posSteps + 1
            if nx >= width || ny >= height || pixels[ny * width + nx] >= threshold { break }
            posSteps += 1
        }
        let r2 = negSteps + posSteps + 1

        var r1 = 0
        var step = negSteps + 1
        while step < maxSteps {
            let nx = cx - step
            let ny = cy - step
            if nx < 0 || ny < 0 || pixels[ny * width + nx] < threshold { break }
            r1 += 1; step += 1
        }
        guard r1 > 0 else { return false }
        var r0 = 0
        while step < maxSteps {
            let nx = cx - step
            let ny = cy - step
            if nx < 0 || ny < 0 || pixels[ny * width + nx] >= threshold { break }
            r0 += 1; step += 1
        }
        guard r0 > 0 else { return false }

        var r3 = 0
        step = posSteps + 1
        while step < maxSteps {
            let nx = cx + step
            let ny = cy + step
            if nx >= width || ny >= height || pixels[ny * width + nx] < threshold { break }
            r3 += 1; step += 1
        }
        guard r3 > 0 else { return false }
        var r4 = 0
        while step < maxSteps {
            let nx = cx + step
            let ny = cy + step
            if nx >= width || ny >= height || pixels[ny * width + nx] >= threshold { break }
            r4 += 1; step += 1
        }
        guard r4 > 0 else { return false }

        let total = r0 + r1 + r2 + r3 + r4
        // Diagonal step is sqrt(2) * pixel spacing, so expected pixel steps along diagonal ~ expectedTotal.
        let unit = Double(total) / 7.0
        guard unit >= config.minQRModulePx * 0.7, unit <= config.maxQRModulePx * 1.4 else { return false }
        let tol = max(1.5, config.qrFinderRatioTolerance * 1.2 * unit)
        let centerTol = max(2.0, config.qrFinderCenterTolerance * 1.2 * unit)
        guard abs(Double(r0) - unit) <= tol,
              abs(Double(r1) - unit) <= tol,
              abs(Double(r2) - 3.0 * unit) <= centerTol,
              abs(Double(r3) - unit) <= tol,
              abs(Double(r4) - unit) <= tol else {
            return false
        }
        return abs(Double(total) - Double(expectedTotal)) <= 0.55 * Double(max(total, expectedTotal))
    }

    static func filterNovelReOCRObservations(
        _ extra: [KMOCRLineObservation],
        existing: [KMOCRLineObservation],
        iouThreshold: CGFloat = 0.5
    ) -> [KMOCRLineObservation] {
        var accepted: [KMOCRLineObservation] = []
        for candidate in extra {
            guard !candidate.boundingBox.isNull,
                  !candidate.boundingBox.isEmpty,
                  !candidate.boundingBox.isInfinite,
                  !candidate.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                continue
            }
            let overlapsExisting = existing.contains {
                intersectionOverUnion($0.boundingBox, candidate.boundingBox) >= iouThreshold
            }
            if overlapsExisting { continue }
            let overlapsAccepted = accepted.contains {
                intersectionOverUnion($0.boundingBox, candidate.boundingBox) >= iouThreshold
            }
            if overlapsAccepted { continue }
            accepted.append(candidate)
        }
        return accepted
    }

    /// Appends only newly discovered sensitive regions from `combined` onto `primary` so re-OCR can never
    /// weaken, alter, or re-parameterize any primary detection.
    static func mergeAdditiveTextRegions(
        primary: KMRedactionDetection,
        combined: KMRedactionDetection
    ) -> KMRedactionDetection {
        var regions = primary.regions
        var regionObservationLines = primary.regionObservationLines
        var lines = primary.lines
        var regionRules = primary.regionRules
        var regionTexts = primary.regionTexts
        var addedRegions: [CGRect] = []

        let syncObservationLines = primary.regionObservationLines.count == primary.regions.count
            && combined.regionObservationLines.count == combined.regions.count
        let syncRules = primary.regionRules.count == primary.regions.count
            && combined.regionRules.count == combined.regions.count
        let syncTexts = primary.regionTexts.count == primary.regions.count
            && combined.regionTexts.count == combined.regions.count

        for index in combined.regions.indices {
            let candidate = combined.regions[index]
            let coveredByPrimary = primary.regions.contains {
                $0.contains(candidate) || intersectionOverUnion($0, candidate) > 0.8
            }
            if coveredByPrimary { continue }

            regions.append(candidate)
            addedRegions.append(candidate)

            let observationLine = combined.regionObservationLines.indices.contains(index)
                ? combined.regionObservationLines[index]
                : candidate
            if syncObservationLines {
                regionObservationLines.append(observationLine)
            }
            lines.append(observationLine)
            if syncRules {
                regionRules.append(combined.regionRules[index])
            }
            if syncTexts {
                regionTexts.append(combined.regionTexts[index])
            }
        }

        // Only remove primary protected boxes that conflict with newly added sensitive masks;
        // never adopt new non-sensitive protected boxes from re-OCR that could shrink existing masks.
        let protectedRegions = primary.protectedRegions.filter { rect in
            !addedRegions.contains { $0.intersects(rect) }
        }

        var unmaskedDigitCandidates = primary.unmaskedDigitCandidates
        for candidate in combined.unmaskedDigitCandidates {
            let duplicate = primary.unmaskedDigitCandidates.contains {
                $0.rect.contains(candidate.rect) || intersectionOverUnion($0.rect, candidate.rect) > 0.8
            }
            let alreadyMasked = regions.contains {
                $0.contains(candidate.rect) || intersectionOverUnion($0, candidate.rect) > 0.8
            }
            if !duplicate && !alreadyMasked {
                unmaskedDigitCandidates.append(candidate)
            }
        }

        return KMRedactionDetection(
            regions: regions,
            regionObservationLines: regionObservationLines,
            lines: lines,
            protectedRegions: protectedRegions,
            unmaskedDigitCandidates: unmaskedDigitCandidates,
            medianCharHeight: primary.medianCharHeight,
            lineTexts: primary.lineTexts,
            regionRules: regionRules,
            regionTexts: regionTexts
        )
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
        try await detectInternal(
            image,
            allowRedetection: allowRedetection,
            recognizeText: { try await recognizeTextObservations(on: $0) },
            detectBarcodes: { target, allowTiled in
                try await detectBarcodesWithQuads(on: target, allowTiledFallback: allowTiled)
            }
        )
    }

    static func detect(
        _ image: CGImage,
        allowRedetection: Bool,
        recognizeText: (CGImage) async throws -> [KMOCRLineObservation],
        detectBarcodes: (CGImage, Bool) async throws -> [(rect: CGRect, symbology: BarcodeSymbology)]
    ) async throws -> Detection {
        try await detectInternal(
            image,
            allowRedetection: allowRedetection,
            recognizeText: recognizeText,
            detectBarcodes: { target, allowTiled in
                let raw = try await detectBarcodes(target, allowTiled)
                return raw.map { BarcodeDetection(rect: $0.rect, symbology: $0.symbology, quad: nil) }
            }
        )
    }

    private static func phoneAnchorStripCropRects(
        from observations: [KMOCRLineObservation],
        imageWidth: Int,
        imageHeight: Int,
        maxStrips: Int = 3
    ) -> [CGRect] {
        guard imageWidth > 0, imageHeight > 0, maxStrips > 0 else { return [] }
        let fullW = CGFloat(imageWidth)
        let fullH = CGFloat(imageHeight)

        let anchorBoxes: [CGRect] = observations.compactMap { obs in
            guard KMRedactionRules.isPhoneAnchorText(obs.text),
                  !obs.boundingBox.isNull,
                  !obs.boundingBox.isEmpty,
                  !obs.boundingBox.isInfinite else {
                return nil
            }
            return obs.boundingBox
        }
        guard !anchorBoxes.isEmpty else { return [] }

        let sorted = anchorBoxes.sorted { $0.midY > $1.midY }
        var lineBands: [(minY: CGFloat, maxY: CGFloat)] = []
        for box in sorted {
            let boxMinY = box.minY * fullH
            let boxMaxY = box.maxY * fullH
            let boxH = max(8.0, boxMaxY - boxMinY)
            if var last = lineBands.last {
                let lastH = max(8.0, last.maxY - last.minY)
                let lastMid = 0.5 * (last.minY + last.maxY)
                let boxMid = 0.5 * (boxMinY + boxMaxY)
                let overlap = min(last.maxY, boxMaxY) - max(last.minY, boxMinY)
                if overlap >= 0.25 * min(lastH, boxH) || abs(boxMid - lastMid) <= 0.6 * max(lastH, boxH) {
                    last.minY = min(last.minY, boxMinY)
                    last.maxY = max(last.maxY, boxMaxY)
                    lineBands[lineBands.count - 1] = last
                    continue
                }
            }
            lineBands.append((minY: boxMinY, maxY: boxMaxY))
        }

        // Convert bottom-origin line bands to padded top-origin CGImage crop rects (full image width).
        var strips: [CGRect] = []
        for band in lineBands.prefix(maxStrips) {
            let lineH = max(8.0, band.maxY - band.minY)
            let padY = max(12.0, 1.15 * lineH)
            let stripMinY = max(0, Int(floor(band.minY - padY)))
            let stripMaxY = min(imageHeight, Int(ceil(band.maxY + padY)))
            let stripH = stripMaxY - stripMinY
            guard stripH >= 4 else { continue }
            let cropRect = CGRect(
                x: 0,
                y: CGFloat(imageHeight - stripMaxY),
                width: fullW,
                height: CGFloat(stripH)
            )
            if let last = strips.last, last.intersects(cropRect) {
                strips[strips.count - 1] = last.union(cropRect)
            } else {
                strips.append(cropRect)
            }
        }
        return strips
    }

    private static func mapReOCRObservations(
        _ observations: [KMOCRLineObservation],
        cropRect: CGRect,
        imageWidth: Int,
        imageHeight: Int
    ) -> [KMOCRLineObservation] {
        var mapped: [KMOCRLineObservation] = []
        for obs in observations {
            guard let mappedBox = mapNormalizedRectFromCrop(
                obs.boundingBox,
                cropRect: cropRect,
                imageWidth: imageWidth,
                imageHeight: imageHeight
            ) else {
                continue
            }
            let originalBoxForRange = obs.boxForRange
            mapped.append(KMOCRLineObservation(
                text: obs.text,
                confidence: obs.confidence,
                boundingBox: mappedBox,
                boxForRange: { range in
                    guard let subRect = originalBoxForRange(range) else { return nil }
                    return mapNormalizedRectFromCrop(
                        subRect,
                        cropRect: cropRect,
                        imageWidth: imageWidth,
                        imageHeight: imageHeight
                    )
                }
            ))
        }
        return mapped
    }

    /// Merges newly recovered sensitive regions from phone-anchor second-pass OCR into `base`.
    /// Unlike symmetric IoU filtering, a region is only skipped if an existing region already covers >= 95% of its area,
    /// so recovering truncated trailing digits on an existing TEL line is never discarded.
    private static func mergePhoneAnchorRegions(
        base: KMRedactionDetection,
        extra: KMRedactionDetection
    ) -> KMRedactionDetection {
        var regions = base.regions
        var regionObservationLines = base.regionObservationLines
        var lines = base.lines
        var regionRules = base.regionRules
        var regionTexts = base.regionTexts
        var addedRegions: [CGRect] = []

        let syncObservationLines = base.regionObservationLines.count == base.regions.count
            && extra.regionObservationLines.count == extra.regions.count
        let syncRules = base.regionRules.count == base.regions.count
            && extra.regionRules.count == extra.regions.count
        let syncTexts = base.regionTexts.count == base.regions.count
            && extra.regionTexts.count == extra.regions.count

        for index in extra.regions.indices {
            let candidate = extra.regions[index]
            let candArea = candidate.width * candidate.height
            guard candArea > 0 else { continue }
            let alreadyCovered = regions.contains { existing in
                if existing.contains(candidate) { return true }
                let inter = existing.intersection(candidate)
                guard !inter.isNull, !inter.isEmpty else { return false }
                return (inter.width * inter.height) / candArea >= 0.95
            }
            if alreadyCovered { continue }

            regions.append(candidate)
            addedRegions.append(candidate)
            let observationLine = extra.regionObservationLines.indices.contains(index)
                ? extra.regionObservationLines[index]
                : candidate
            if syncObservationLines {
                regionObservationLines.append(observationLine)
            }
            lines.append(observationLine)
            if syncRules {
                regionRules.append(extra.regionRules[index])
            }
            if syncTexts {
                regionTexts.append(extra.regionTexts[index])
            }
        }

        guard !addedRegions.isEmpty else { return base }
        let protectedRegions = base.protectedRegions.filter { rect in
            !addedRegions.contains { $0.intersects(rect) }
        }
        return KMRedactionDetection(
            regions: regions,
            regionObservationLines: regionObservationLines,
            lines: lines,
            protectedRegions: protectedRegions,
            unmaskedDigitCandidates: base.unmaskedDigitCandidates,
            medianCharHeight: base.medianCharHeight,
            lineTexts: base.lineTexts,
            regionRules: regionRules,
            regionTexts: regionTexts
        )
    }

    private static func detectInternal(
        _ image: CGImage,
        allowRedetection: Bool,
        recognizeText: (CGImage) async throws -> [KMOCRLineObservation],
        detectBarcodes: (CGImage, Bool) async throws -> [BarcodeDetection]
    ) async throws -> Detection {
        let ocrLines = try await recognizeText(image)
        let barcodes = try await detectBarcodes(image, allowRedetection)
        var regions = barcodes.map(\.rect)
        var regionObservationLines = regions
        var lines = regions
        var regionRules = barcodes.map { _ in KMRedactionRule.barcode }
        var regionTexts = barcodes.map { _ in "" }
        var regionKinds = barcodes.map { maskKind(for: $0.symbology) }
        var regionQuads: [KMBarcodeQuad?] = barcodes.map(\.quad)

        let redetectionRaster = allowRedetection ? makeGrayscaleRaster(from: image) : nil
        if let raster = redetectionRaster {
            let pixelBarcodes = detectPixelBarcodeRegions(
                in: raster,
                coveredBarcodeBoxes: barcodes.map(\.rect),
                ocrBoxes: ocrLines.map(\.boundingBox)
            )
            for candidate in pixelBarcodes {
                regions.append(candidate.rect)
                regionObservationLines.append(candidate.rect)
                lines.append(candidate.rect)
                regionRules.append(.barcode)
                regionTexts.append("")
                regionKinds.append(candidate.kind)
                regionQuads.append(nil)
            }
        }

        var linearBarcodes: [CGRect] = []
        var linearBarcodeQuads: [KMBarcodeQuad] = []
        for idx in regions.indices where regionKinds[idx] == .barcode1D {
            if let quad = regionQuads[idx],
               isTiltedQuad(quad, imageWidth: image.width, imageHeight: image.height) {
                linearBarcodeQuads.append(quad)
            } else {
                linearBarcodes.append(regions[idx])
            }
        }

        let imageSize = CGSize(width: image.width, height: image.height)
        let primary = KMRedactionRules.detectRegions(
            in: ocrLines,
            imageSize: imageSize,
            linearBarcodes: linearBarcodes,
            linearBarcodeQuads: linearBarcodeQuads
        )
        var detected = primary

        if allowRedetection {
            // Second-pass OCR on phone-anchor strips (TEL/FAX/area-code lines) to recover truncated or misread digits.
            let phoneStrips = phoneAnchorStripCropRects(
                from: ocrLines,
                imageWidth: image.width,
                imageHeight: image.height
            )
            var phoneReOCRObservations: [KMOCRLineObservation] = []
            for stripRect in phoneStrips {
                try Task.checkCancellation()
                guard let cropped = image.cropping(to: stripRect),
                      cropped.width > 0, cropped.height > 0 else { continue }
                let stripObservations: [KMOCRLineObservation]
                do {
                    stripObservations = try await recognizeText(cropped)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    continue
                }
                let mapped = mapReOCRObservations(
                    stripObservations,
                    cropRect: stripRect,
                    imageWidth: image.width,
                    imageHeight: image.height
                )
                phoneReOCRObservations.append(contentsOf: mapped)
            }
            if !phoneReOCRObservations.isEmpty {
                let phoneDetected = KMRedactionRules.detectRegions(
                    in: phoneReOCRObservations,
                    imageSize: imageSize,
                    linearBarcodes: linearBarcodes,
                    linearBarcodeQuads: linearBarcodeQuads
                )
                detected = mergePhoneAnchorRegions(base: detected, extra: phoneDetected)
            }
        }

        if allowRedetection, let raster = redetectionRaster {
            let coveredBoxes = ocrLines.map(\.boundingBox) + zip(regions, regionRules).compactMap { rect, rule in
                rule == .barcode ? rect : nil
            }
            let bands = detectUncoveredInkBands(
                in: raster,
                coveredBoxes: coveredBoxes,
                medianCharHeight: primary.medianCharHeight
            )
            var reOCRObservations: [KMOCRLineObservation] = []
            for band in bands {
                try Task.checkCancellation()
                guard let cropped = image.cropping(to: band.cropRect),
                      cropped.width > 0, cropped.height > 0 else { continue }
                let bandObservations: [KMOCRLineObservation]
                do {
                    bandObservations = try await recognizeText(cropped)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    // Best-effort re-OCR must never turn a recoverable primary detection into `.detectionError`.
                    continue
                }
                let mapped = mapReOCRObservations(
                    bandObservations,
                    cropRect: band.cropRect,
                    imageWidth: image.width,
                    imageHeight: image.height
                )
                reOCRObservations.append(contentsOf: mapped)
            }

            let novel = filterNovelReOCRObservations(reOCRObservations, existing: ocrLines)
            if !novel.isEmpty {
                let combined = KMRedactionRules.detectRegions(
                    in: ocrLines + novel,
                    imageSize: imageSize,
                    linearBarcodes: linearBarcodes,
                    linearBarcodeQuads: linearBarcodeQuads
                )
                detected = mergeAdditiveTextRegions(primary: detected, combined: combined)
            }
        }
        regions.append(contentsOf: detected.regions)
        regionObservationLines.append(contentsOf: detected.regionObservationLines)
        lines.append(contentsOf: detected.lines)
        regionRules.append(contentsOf: detected.regionRules)
        regionTexts.append(contentsOf: detected.regionTexts)
        regionKinds.append(contentsOf: Array(repeating: MaskKind.text, count: detected.regions.count))
        regionQuads.append(contentsOf: Array(repeating: nil, count: detected.regions.count))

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
            regionQuads.append(nil)
        }

        let protectedRegions = detected.protectedRegions.filter { rect in
            !maskedPanPrefixes.contains { $0.region.intersects(rect) }
        }
        // Readability is evaluated strictly on the primary pass so re-OCR cannot alter `.unreadable` stops.
        let text = primary.lineTexts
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
            regionQuads: regionQuads,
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
    static func isTiltedQuad(_ quad: KMBarcodeQuad, imageWidth: Int, imageHeight: Int) -> Bool {
        guard imageWidth > 0, imageHeight > 0 else { return false }
        let w = CGFloat(imageWidth)
        let h = CGFloat(imageHeight)
        let p0 = CGPoint(x: quad.topLeft.x * w, y: quad.topLeft.y * h)
        let p1 = CGPoint(x: quad.topRight.x * w, y: quad.topRight.y * h)
        let p2 = CGPoint(x: quad.bottomRight.x * w, y: quad.bottomRight.y * h)
        let p3 = CGPoint(x: quad.bottomLeft.x * w, y: quad.bottomLeft.y * h)
        let cross01 = p0.x * p1.y - p1.x * p0.y
        let cross12 = p1.x * p2.y - p2.x * p1.y
        let cross23 = p2.x * p3.y - p3.x * p2.y
        let cross30 = p3.x * p0.y - p0.x * p3.y
        let quadArea = 0.5 * abs(cross01 + cross12 + cross23 + cross30)
        let minX = min(min(p0.x, p1.x), min(p2.x, p3.x))
        let maxX = max(max(p0.x, p1.x), max(p2.x, p3.x))
        let minY = min(min(p0.y, p1.y), min(p2.y, p3.y))
        let maxY = max(max(p0.y, p1.y), max(p2.y, p3.y))
        let aabbArea = max(0, maxX - minX) * max(0, maxY - minY)
        guard quadArea > 1.0, aabbArea > 1.0 else { return false }
        return quadArea < 0.88 * aabbArea
    }

    private static func shapeTiltedBarcodeQuadMasks(
        _ quad: KMBarcodeQuad,
        for image: CGImage,
        protected: [CGRect],
        kind: MaskKind
    ) -> [CGRect] {
        let imgW = image.width
        let imgH = image.height
        guard imgW > 0, imgH > 0 else { return [] }
        let width = CGFloat(imgW)
        let height = CGFloat(imgH)
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)

        let pTL = CGPoint(x: quad.topLeft.x * width, y: quad.topLeft.y * height)
        let pTR = CGPoint(x: quad.topRight.x * width, y: quad.topRight.y * height)
        let pBR = CGPoint(x: quad.bottomRight.x * width, y: quad.bottomRight.y * height)
        let pBL = CGPoint(x: quad.bottomLeft.x * width, y: quad.bottomLeft.y * height)

        let avgHX = 0.5 * ((pTR.x - pTL.x) + (pBR.x - pBL.x))
        let avgHY = 0.5 * ((pTR.y - pTL.y) + (pBR.y - pBL.y))
        let avgVX = 0.5 * ((pTL.x - pBL.x) + (pTR.x - pBR.x))
        let avgVY = 0.5 * ((pTL.y - pBL.y) + (pTR.y - pBR.y))
        let lenH = hypot(avgHX, avgHY)
        let lenV = hypot(avgVX, avgVY)
        let rawUX = lenH >= lenV ? avgHX : avgVX
        let rawUY = lenH >= lenV ? avgHY : avgVY
        let axisLen = hypot(rawUX, rawUY)
        guard axisLen > 1.0 else { return [] }

        var ux = rawUX / axisLen
        var uy = rawUY / axisLen
        if ux < 0 || (ux == 0 && uy < 0) {
            ux = -ux
            uy = -uy
        }
        let vx = -uy
        let vy = ux

        let cx = 0.25 * (pTL.x + pTR.x + pBR.x + pBL.x)
        let cy = 0.25 * (pTL.y + pTR.y + pBR.y + pBL.y)
        let rawCorners = [pTL, pTR, pBR, pBL]
        var uMin = CGFloat.greatestFiniteMagnitude
        var uMax = -CGFloat.greatestFiniteMagnitude
        var vMin = CGFloat.greatestFiniteMagnitude
        var vMax = -CGFloat.greatestFiniteMagnitude
        for pt in rawCorners {
            let dx = pt.x - cx
            let dy = pt.y - cy
            let u = dx * ux + dy * uy
            let v = dx * vx + dy * vy
            if u < uMin { uMin = u }
            if u > uMax { uMax = u }
            if v < vMin { vMin = v }
            if v > vMax { vMax = v }
        }
        let baseLenU = max(1.0, uMax - uMin)
        let baseLenV = max(1.0, vMax - vMin)

        let protectedPx: [CGRect] = protected.compactMap { rect in
            guard !rect.isEmpty, !rect.isNull, !rect.isInfinite else { return nil }
            let px = CGRect(
                x: rect.minX * width,
                y: rect.minY * height,
                width: rect.width * width,
                height: rect.height * height
            ).intersection(bounds)
            return px.isEmpty ? nil : px
        }

        // Project each protected box into (u, v) for oriented clamping.
        let protectedUV: [(uMin: CGFloat, uMax: CGFloat, vMin: CGFloat, vMax: CGFloat)] = protectedPx.map { p in
            let pts = [
                CGPoint(x: p.minX, y: p.minY),
                CGPoint(x: p.maxX, y: p.minY),
                CGPoint(x: p.maxX, y: p.maxY),
                CGPoint(x: p.minX, y: p.maxY),
            ]
            var puMin = CGFloat.greatestFiniteMagnitude
            var puMax = -CGFloat.greatestFiniteMagnitude
            var pvMin = CGFloat.greatestFiniteMagnitude
            var pvMax = -CGFloat.greatestFiniteMagnitude
            for pt in pts {
                let dx = pt.x - cx
                let dy = pt.y - cy
                let u = dx * ux + dy * uy
                let v = dx * vx + dy * vy
                if u < puMin { puMin = u }
                if u > puMax { puMax = u }
                if v < pvMin { pvMin = v }
                if v > pvMax { pvMax = v }
            }
            return (puMin, puMax, pvMin, pvMax)
        }

        // Asymmetric perpendicular ink-band expansion in (u, v) space for collapsed or tight tilted barcodes.
        let maxExpandV: CGFloat = kind == .barcode1D
            ? max(baseLenV, min(0.5 * baseLenU, 0.35 * max(width, height)))
            : max(baseLenV, 0.25 * baseLenU)
        let maxExpandU: CGFloat = max(baseLenV, 0.25 * baseLenU)

        var limitUMin = uMin - maxExpandU
        var limitUMax = uMax + maxExpandU
        var limitVMin = vMin - maxExpandV
        var limitVMax = vMax + maxExpandV

        for puv in protectedUV where puv.uMax > uMin && puv.uMin < uMax {
            if puv.vMax <= vMin {
                limitVMin = max(limitVMin, puv.vMax)
            } else if puv.vMin < vMin && puv.vMax > vMin {
                limitVMin = vMin
            }
            if puv.vMin >= vMax {
                limitVMax = min(limitVMax, puv.vMin)
            } else if puv.vMin < vMax && puv.vMax > vMax {
                limitVMax = vMax
            }
        }
        limitVMin = min(limitVMin, vMin)
        limitVMax = max(limitVMax, vMax)

        var expUMin = uMin
        var expUMax = uMax
        var expVMin = vMin
        var expVMax = vMax

        if let raster = makeGrayscaleRaster(from: image) {
            func uvToPixel(_ u: CGFloat, _ v: CGFloat) -> (x: Int, y: Int)? {
                let px = Int((cx + u * ux + v * vx).rounded())
                let py = Int((cy + u * uy + v * vy).rounded())
                guard px >= 0, px < imgW, py >= 0, py < imgH else { return nil }
                return (px, py)
            }
            func lumaAt(_ x: Int, _ y: Int) -> UInt8 {
                let row = imgH - 1 - y
                return raster.pixels[row * imgW + x]
            }

            // Build paper and base-ink histograms inside the oriented search window.
            var allHist = [Int](repeating: 0, count: 256)
            var baseHist = [Int](repeating: 0, count: 256)
            let sampleStepU = max(2.0, baseLenU / 80.0)
            let sampleStepV = max(2.0, baseLenV / 24.0)
            var vCur = max(limitVMin, vMin - 8.0)
            while vCur <= min(limitVMax, vMax + 8.0) {
                let inBaseV = vCur >= vMin && vCur <= vMax
                var uCur = max(limitUMin, uMin - 8.0)
                while uCur <= min(limitUMax, uMax + 8.0) {
                    if let pt = uvToPixel(uCur, vCur) {
                        let lvl = Int(lumaAt(pt.x, pt.y))
                        allHist[lvl] += 1
                        if inBaseV && uCur >= uMin && uCur <= uMax {
                            baseHist[lvl] += 1
                        }
                    }
                    uCur += sampleStepU
                }
                vCur += sampleStepV
            }

            let paper = histogramLevel(allHist, fraction: inkPaperPercentile)
            let inkFloor = histogramLevel(baseHist, fraction: inkFloorPercentile)
            let contrast = max(0, paper - inkFloor)
            let depth = min(inkDelta, Int(Double(contrast) * inkDepthShare))
            if depth >= inkMinDepth {
                let inkThreshold = UInt8(max(0, min(255, paper - depth)))
                let scanStepU = max(1.0, min(2.0, baseLenU / 120.0))

                func vLineHasInk(_ vVal: CGFloat, uStart: CGFloat, uEnd: CGFloat) -> Bool {
                    var uVal = uStart
                    while uVal <= uEnd {
                        if let pt = uvToPixel(uVal, vVal), lumaAt(pt.x, pt.y) <= inkThreshold {
                            return true
                        }
                        uVal += scanStepU
                    }
                    return false
                }

                // Expand along +vHat
                var vPos = vMax + 1.0
                while vPos <= limitVMax {
                    if vLineHasInk(vPos, uStart: uMin, uEnd: uMax) {
                        expVMax = vPos
                        vPos += 1.0
                    } else {
                        break
                    }
                }
                // Expand along -vHat
                var vNeg = vMin - 1.0
                while vNeg >= limitVMin {
                    if vLineHasInk(vNeg, uStart: uMin, uEnd: uMax) {
                        expVMin = vNeg
                        vNeg -= 1.0
                    } else {
                        break
                    }
                }

                // Clamp horizontal (u) limits against protected boxes overlapping [expVMin, expVMax].
                for puv in protectedUV where puv.vMax > expVMin && puv.vMin < expVMax {
                    if puv.uMax <= uMin {
                        limitUMin = max(limitUMin, puv.uMax)
                    } else if puv.uMin < uMin && puv.uMax > uMin {
                        limitUMin = uMin
                    }
                    if puv.uMin >= uMax {
                        limitUMax = min(limitUMax, puv.uMin)
                    } else if puv.uMin < uMax && puv.uMax > uMax {
                        limitUMax = uMax
                    }
                }
                limitUMin = min(limitUMin, uMin)
                limitUMax = max(limitUMax, uMax)

                let barGapStop = kind == .barcode1D
                    ? max(2, min(12, Int(ceil(0.12 * max(expVMax - expVMin, 0.2 * baseLenU)))))
                    : 1
                let scanStepV = max(1.0, min(2.0, (expVMax - expVMin) / 40.0))

                func uLineHasInk(_ uVal: CGFloat, vStart: CGFloat, vEnd: CGFloat) -> Bool {
                    var vVal = vStart
                    while vVal <= vEnd {
                        if let pt = uvToPixel(uVal, vVal), lumaAt(pt.x, pt.y) <= inkThreshold {
                            return true
                        }
                        vVal += scanStepV
                    }
                    return false
                }

                var blankRun = 0
                var uPos = uMax + 1.0
                while uPos <= limitUMax {
                    if uLineHasInk(uPos, vStart: expVMin, vEnd: expVMax) {
                        expUMax = uPos
                        blankRun = 0
                    } else {
                        blankRun += 1
                        if blankRun >= barGapStop { break }
                    }
                    uPos += 1.0
                }
                blankRun = 0
                var uNeg = uMin - 1.0
                while uNeg >= limitUMin {
                    if uLineHasInk(uNeg, vStart: expVMin, vEnd: expVMax) {
                        expUMin = uNeg
                        blankRun = 0
                    } else {
                        blankRun += 1
                        if blankRun >= barGapStop { break }
                    }
                    uNeg -= 1.0
                }
            }
        }

        // Symbol-relative padding in (u, v), clamped against protected regions.
        let expLenU = max(1.0, expUMax - expUMin)
        let expLenV = max(1.0, expVMax - expVMin)
        let rawPadU = max(4.0, 0.08 * expLenU)
        let rawPadV = kind == .barcode1D ? max(4.0, 0.12 * expLenV) : max(4.0, 0.08 * expLenV)
        var padUNeg = rawPadU
        var padUPos = rawPadU
        var padVNeg = rawPadV
        var padVPos = rawPadV

        for puv in protectedUV where puv.vMax > expVMin && puv.vMin < expVMax {
            if puv.uMax <= expUMin {
                padUNeg = min(padUNeg, max(0, expUMin - puv.uMax))
            } else if puv.uMin < expUMin && puv.uMax > expUMin {
                padUNeg = 0
            }
            if puv.uMin >= expUMax {
                padUPos = min(padUPos, max(0, puv.uMin - expUMax))
            } else if puv.uMin < expUMax && puv.uMax > expUMax {
                padUPos = 0
            }
        }
        let paddedUMin = expUMin - padUNeg
        let paddedUMax = expUMax + padUPos
        for puv in protectedUV where puv.uMax > paddedUMin && puv.uMin < paddedUMax {
            if puv.vMax <= expVMin {
                padVNeg = min(padVNeg, max(0, expVMin - puv.vMax))
            } else if puv.vMin < expVMin && puv.vMax > expVMin {
                padVNeg = 0
            }
            if puv.vMin >= expVMax {
                padVPos = min(padVPos, max(0, puv.vMin - expVMax))
            } else if puv.vMin < expVMax && puv.vMax > expVMax {
                padVPos = 0
            }
        }
        let paddedVMin = expVMin - padVNeg
        let paddedVMax = expVMax + padVPos

        func uvCorner(_ u: CGFloat, _ v: CGFloat) -> CGPoint {
            CGPoint(x: cx + u * ux + v * vx, y: cy + u * uy + v * vy)
        }
        let poly = [
            uvCorner(paddedUMin, paddedVMax),
            uvCorner(paddedUMax, paddedVMax),
            uvCorner(paddedUMax, paddedVMin),
            uvCorner(paddedUMin, paddedVMin),
        ]

        // Decompose the convex quadrilateral into tight axis-aligned strips along its longer screen axis.
        let sliceAlongX = abs(ux) >= abs(uy)
        var strips: [CGRect] = []

        func makeNormalizedRect(minX: CGFloat, minY: CGFloat, maxX: CGFloat, maxY: CGFloat) -> CGRect? {
            let clamped = CGRect(x: minX, y: minY, width: max(0, maxX - minX), height: max(0, maxY - minY)).intersection(bounds)
            guard !clamped.isEmpty, clamped.width >= 2.0, clamped.height >= 2.0 else { return nil }
            let normMinX = clamped.minX / width
            let normMaxX = clamped.maxX / width
            var normW = normMaxX - normMinX
            if normMinX + normW > normMaxX { normW = normW.nextDown }
            let normMinY = clamped.minY / height
            let normMaxY = clamped.maxY / height
            var normH = normMaxY - normMinY
            if normMinY + normH > normMaxY { normH = normH.nextDown }
            guard normW > 0, normH > 0 else { return nil }
            return CGRect(x: normMinX, y: normMinY, width: normW, height: normH)
        }

        if sliceAlongX {
            let polyMinX = max(0, poly.map(\.x).min() ?? 0)
            let polyMaxX = min(width, poly.map(\.x).max() ?? width)
            let spanX = polyMaxX - polyMinX
            guard spanX >= 2.0 else { return [] }
            let stripCount = min(32, max(12, Int(ceil(spanX / 20.0))))
            for i in 0..<stripCount {
                let sx0 = max(0, floor(polyMinX + CGFloat(i) * spanX / CGFloat(stripCount)))
                let sx1 = min(width, ceil(polyMinX + CGFloat(i + 1) * spanX / CGFloat(stripCount)))
                guard sx1 > sx0 else { continue }
                var minY = CGFloat.greatestFiniteMagnitude
                var maxY = -CGFloat.greatestFiniteMagnitude
                for pt in poly where pt.x >= sx0 && pt.x <= sx1 {
                    if pt.y < minY { minY = pt.y }
                    if pt.y > maxY { maxY = pt.y }
                }
                for edgeIdx in 0..<4 {
                    let a = poly[edgeIdx]
                    let b = poly[(edgeIdx + 1) % 4]
                    let dx = b.x - a.x
                    guard abs(dx) > 1e-6 else { continue }
                    for xBound in [sx0, sx1] {
                        let t = (xBound - a.x) / dx
                        if t >= 0 && t <= 1 {
                            let yVal = a.y + t * (b.y - a.y)
                            if yVal < minY { minY = yVal }
                            if yVal > maxY { maxY = yVal }
                        }
                    }
                }
                guard minY < maxY else { continue }
                var sy0 = max(0, floor(minY))
                var sy1 = min(height, ceil(maxY))
                for p in protectedPx where p.maxX > sx0 && p.minX < sx1 {
                    if p.minY >= sy0 && p.minY < sy1 {
                        sy1 = min(sy1, floor(p.minY))
                    } else if p.maxY <= sy1 && p.maxY > sy0 {
                        sy0 = max(sy0, ceil(p.maxY))
                    }
                }
                if let rect = makeNormalizedRect(minX: sx0, minY: sy0, maxX: sx1, maxY: sy1) {
                    strips.append(rect)
                }
            }
        } else {
            let polyMinY = max(0, poly.map(\.y).min() ?? 0)
            let polyMaxY = min(height, poly.map(\.y).max() ?? height)
            let spanY = polyMaxY - polyMinY
            guard spanY >= 2.0 else { return [] }
            let stripCount = min(32, max(12, Int(ceil(spanY / 20.0))))
            for i in 0..<stripCount {
                let sy0 = max(0, floor(polyMinY + CGFloat(i) * spanY / CGFloat(stripCount)))
                let sy1 = min(height, ceil(polyMinY + CGFloat(i + 1) * spanY / CGFloat(stripCount)))
                guard sy1 > sy0 else { continue }
                var minX = CGFloat.greatestFiniteMagnitude
                var maxX = -CGFloat.greatestFiniteMagnitude
                for pt in poly where pt.y >= sy0 && pt.y <= sy1 {
                    if pt.x < minX { minX = pt.x }
                    if pt.x > maxX { maxX = pt.x }
                }
                for edgeIdx in 0..<4 {
                    let a = poly[edgeIdx]
                    let b = poly[(edgeIdx + 1) % 4]
                    let dy = b.y - a.y
                    guard abs(dy) > 1e-6 else { continue }
                    for yBound in [sy0, sy1] {
                        let t = (yBound - a.y) / dy
                        if t >= 0 && t <= 1 {
                            let xVal = a.x + t * (b.x - a.x)
                            if xVal < minX { minX = xVal }
                            if xVal > maxX { maxX = xVal }
                        }
                    }
                }
                guard minX < maxX else { continue }
                var sx0 = max(0, floor(minX))
                var sx1 = min(width, ceil(maxX))
                for p in protectedPx where p.maxY > sy0 && p.minY < sy1 {
                    if p.minX >= sx0 && p.minX < sx1 {
                        sx1 = min(sx1, floor(p.minX))
                    } else if p.maxX <= sx1 && p.maxX > sx0 {
                        sx0 = max(sx0, ceil(p.maxX))
                    }
                }
                if let rect = makeNormalizedRect(minX: sx0, minY: sy0, maxX: sx1, maxY: sy1) {
                    strips.append(rect)
                }
            }
        }
        return strips
    }

    static func shapeMasks(
        _ mask: CGRect,
        for image: CGImage,
        protected: [CGRect] = [],
        defaultCharHeightPx: CGFloat? = nil,
        kind: MaskKind = .text,
        quad: KMBarcodeQuad? = nil
    ) throws -> [CGRect] {
        if kind.isBarcode, let quad, isTiltedQuad(quad, imageWidth: image.width, imageHeight: image.height) {
            let strips = shapeTiltedBarcodeQuadMasks(quad, for: image, protected: protected, kind: kind)
            if !strips.isEmpty {
                return strips
            }
        }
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
            let barLength = barsVertical ? basePx.width : basePx.height
            let symbolHeight = barsVertical ? basePx.height : basePx.width
            let perpImageDim = barsVertical ? height : width
            // A collapsed Vision 1D barcode slit can be only a few pixels tall even though bars span ~15-45% of barLength.
            let barMax = max(1, Int(ceil(max(symbolHeight, min(0.5 * barLength, 0.35 * perpImageDim)))))
            let widthMax = max(1, Int(ceil(max(symbolHeight, 0.25 * barLength))))
            // Bridge inter-bar white spaces along the bar-array axis while stopping at quiet zones.
            let barGapStop = max(2, min(12, Int(ceil(0.12 * max(symbolHeight, 0.2 * barLength)))))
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
