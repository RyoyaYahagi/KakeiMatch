import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// Why a sample was stopped. Only `inputRejected` and `verificationFailed` can be told apart from the redactor's public
/// output; `unreadable` needs the evaluation's own OCR pass (diagnostics), and finer reasons need the redactor to report them.
public enum EvalStopReason: String, Codable, CaseIterable, Sendable {
    /// The redactor failed without a preview: the image was rejected or could not be rendered.
    case inputRejected = "input_rejected"
    /// Too little text was recognized to verify anything.
    case unreadable
    /// Verification failed with a preview (legacy coarse reason when finer diagnostics are unavailable).
    case verificationFailed = "verification_failed"
    /// Sensitive regions remained after all verification passes.
    case residualSensitive = "residual_sensitive"
    /// Post-JPEG pixel gate failed (< 95% dark pixels in a masked region).
    case pixelGateFailed = "pixel_gate_failed"
    /// Final JPEG exceeded `maxUploadBytes`.
    case oversize
    /// OCR or rendering threw an unexpected error during verification.
    case detectionError = "detection_error"
}

/// The error behind a `detection_error` stop, in the form a report may carry. The output check accepts only identifier-shaped
/// strings and numbers, so each text is reduced to that form before it is stored.
public struct EvalDetectionFailure: Codable, Equatable, Sendable {
    /// The Swift type of the thrown error, qualified by its module.
    public let errorType: String
    /// The error domain.
    public let domain: String
    public let code: Int
    /// The error's description, cut to 64 characters.
    public let description: String
    /// The OCR passes started when the request threw (the redactor's `ocrPasses`).
    public let ocrPasses: Int

    public init(errorType: String, domain: String, code: Int, description: String, ocrPasses: Int) {
        self.errorType = Self.identifierForm(errorType, keepDots: true)
        self.domain = Self.identifierForm(domain, keepDots: true)
        self.code = code
        self.description = Self.identifierForm(description, keepDots: false)
        self.ocrPasses = ocrPasses
    }

    /// `[A-Za-z][A-Za-z0-9_-]{0,63}`, joined by `.` when `keepDots` is set. Other characters become `_`, because the check
    /// rejects spaces and non-ASCII text. A segment that does not start with a letter gets an `x` in front of it.
    static func identifierForm(_ text: String, keepDots: Bool) -> String {
        let allowed = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-")
        let parts = keepDots ? text.split(separator: ".").map(String.init) : [text]
        let segments = parts.compactMap { part -> String? in
            let mapped = String(part.map { allowed.contains($0) ? $0 : "_" })
            guard let first = mapped.first else { return nil }
            return first.isASCII && first.isLetter ? mapped : "x" + mapped
        }
        var form = String(segments.joined(separator: ".").prefix(64))
        // Cutting can leave a separator at the end, which is not a valid identifier.
        while form.hasSuffix(".") { form.removeLast() }
        return form.isEmpty ? "unknown" : form
    }
}

/// What the redactor produced for one sample, reduced to what scoring needs.
public struct EvalOutcome: Sendable {
    public var stop: EvalStopReason?
    public var masks: [CGRect]
    public var finalText: [String]
    public var seconds: Double
    /// Recognition confidences of the original image from the evaluation's own OCR pass; empty without diagnostics.
    public var ocrConfidences: [Float]
    /// Pass index (0...3) at which the redactor accepted the image; nil when stopped or diagnostics disabled.
    public var acceptedPass: Int?
    /// The luminance of the input image, for the ink measurement; nil when it was not read (the area rules then decide).
    public var luminance: EvalLuminance?
    /// The rule identifiers behind each mask of the last rendered image, accepted or stopped; nil without diagnostics.
    public var maskRules: [Set<String>]?
    /// The rectangles of those masks, in the same order as `maskRules`; nil without diagnostics.
    public var renderedMasks: [CGRect]?
    /// The error behind a `detection_error` stop; nil for any other outcome.
    public var detectionFailure: EvalDetectionFailure?

    public init(
        stop: EvalStopReason?,
        masks: [CGRect],
        finalText: [String],
        seconds: Double,
        ocrConfidences: [Float] = [],
        acceptedPass: Int? = nil,
        luminance: EvalLuminance? = nil,
        maskRules: [Set<String>]? = nil,
        renderedMasks: [CGRect]? = nil,
        detectionFailure: EvalDetectionFailure? = nil
    ) {
        self.stop = stop
        self.masks = masks
        self.finalText = finalText
        self.seconds = seconds
        self.ocrConfidences = ocrConfidences
        self.acceptedPass = acceptedPass
        self.luminance = luminance
        self.maskRules = maskRules
        self.renderedMasks = renderedMasks
        self.detectionFailure = detectionFailure
    }
}

public struct EvalScore: Codable, Equatable, Sendable {
    public var total = 0
    public var retained = 0
    /// How many of `total` were judged by range (the GT field had a box) instead of by text.
    public var ranged = 0
}

public struct EvalLeakScore: Codable, Equatable, Sendable {
    /// Sensitive regions in the GT, stopped samples included (stopping is the safe outcome).
    public var total = 0
    public var leaked = 0
}

/// The constants the ink measurement ran with. A baseline report is only comparable when these match (design §1.4).
public struct EvalInkParameters: Codable, Equatable, Sendable {
    public let delta: Int
    public let minDepth: Int
    public let depthShare: Double
    public let paperPercentile: Double
    public let inkPercentile: Double
    public let minPixels: Int

    public init(delta: Int, minDepth: Int, depthShare: Double, paperPercentile: Double, inkPercentile: Double, minPixels: Int) {
        self.delta = delta
        self.minDepth = minDepth
        self.depthShare = depthShare
        self.paperPercentile = paperPercentile
        self.inkPercentile = inkPercentile
        self.minPixels = minPixels
    }
}

/// How many regions the ink measurement looked at, and how many of them showed ink.
public struct EvalInkCount: Codable, Equatable, Sendable {
    public var total = 0
    public var detected = 0

    public init(total: Int = 0, detected: Int = 0) {
        self.total = total
        self.detected = detected
    }
}

/// Whether the ink measurement finds ink where it is meant to: in every sensitive region (`sensitive` gates), and in the boxed fields (reported).
public struct EvalInkSelfCheck: Codable, Equatable, Sendable {
    public var sensitive = EvalInkCount()
    public var fields: [String: EvalInkCount] = [:]
}

/// Item codes cut off the item ranges, by length and by whether the masks covered them. Reference only; nothing gates on them.
public struct EvalCodeSummary: Codable, Equatable, Sendable {
    /// Codes of 13 digits or more.
    public var long = 0
    public var longCovered = 0
    /// Codes of 8 to 12 digits.
    public var short = 0
    public var shortCovered = 0

    public init(long: Int = 0, longCovered: Int = 0, short: Int = 0, shortCovered: Int = 0) {
        self.long = long
        self.longCovered = longCovered
        self.short = short
        self.shortCovered = shortCovered
    }
}

/// A sensitive region that leaks now and did not leak in the baseline report. Only the file, the GT index and the class are reported.
public struct EvalNewLeak: Codable, Equatable, Sendable {
    public let file: String
    public let index: Int
    public let sensitiveClass: String

    public init(file: String, index: Int, sensitiveClass: String) {
        self.file = file
        self.index = index
        self.sensitiveClass = sensitiveClass
    }
}

/// One sensitive region of a sample: its GT index, its class and its kind. Never its coordinates or any text.
public struct EvalRegionRecord: Codable, Equatable, Sendable {
    public let index: Int
    public let sensitiveClass: String
    public let kind: String

    public init(index: Int, sensitiveClass: String, kind: String) {
        self.index = index
        self.sensitiveClass = sensitiveClass
        self.kind = kind
    }
}

public struct EvalDistribution: Codable, Equatable, Sendable {
    public let mean: Double
    public let p50: Double
    public let p95: Double
    public let max: Double
}

public struct EvalConfidenceSummary: Codable, Equatable, Sendable {
    public var lines = 0
    /// Lines below 0.6, the confidence under which the current rules mask any run of two or more digits.
    public var below06 = 0
    /// Ten bins: [0, 0.1), [0.1, 0.2), ... [0.9, 1.0].
    public var histogram = [Int](repeating: 0, count: 10)
}

public struct EvalSampleRecord: Codable, Equatable, Sendable {
    public let file: String
    public let stop: EvalStopReason?
    public let acceptedPass: Int?
    public let leakedClasses: [String]
    public let missedKinds: [String]
    public let maskAreaRatio: Double?
    public let seconds: Double
    public let regions: [EvalRegionRecord]
    /// How many masks of this sample carry each rule identifier; nil without diagnostics.
    public let maskRuleCounts: [String: Int]?
    /// The error behind a `detection_error` stop of this sample; nil for any other stop.
    public let detectionFailure: EvalDetectionFailure?

    public init(
        file: String,
        stop: EvalStopReason?,
        acceptedPass: Int? = nil,
        leakedClasses: [String],
        missedKinds: [String],
        maskAreaRatio: Double?,
        seconds: Double,
        regions: [EvalRegionRecord] = [],
        maskRuleCounts: [String: Int]? = nil,
        detectionFailure: EvalDetectionFailure? = nil
    ) {
        self.file = file
        self.stop = stop
        self.acceptedPass = acceptedPass
        self.leakedClasses = leakedClasses
        self.missedKinds = missedKinds
        self.maskAreaRatio = maskAreaRatio
        self.seconds = seconds
        self.regions = regions
        self.maskRuleCounts = maskRuleCounts
        self.detectionFailure = detectionFailure
    }
}

public struct EvalReport: Codable, Equatable, Sendable {
    public var samples = 0
    public var stopped = 0
    public var stopRate = 0.0
    public var stopReasons: [String: Int] = [:]
    /// Leaking regions by the v2 definition (ink left uncovered, design §1.2). This is the count the gate reads.
    public var leaks = 0
    /// The same regions by the v1 definition (any uncovered point of the box), for comparison.
    public var leaksStrict = 0
    public var leaksByClass: [String: EvalLeakScore] = [:]
    /// Per class, how many regions came to each kind: `covered`, `leak_unmasked`, `leak_partial`, `leak_unverifiable`, `margin_only`, `stopped`.
    public var leakKindsByClass: [String: [String: Int]] = [:]
    public var p95Seconds = 0.0
    /// Retention by the v2 definition (ink covered and columns, design §1.3). This is the retention the gate reads.
    public var retention: [String: EvalScore] = [:]
    /// The same fields by the v1 definition (the masks cover at most 10% of the box's area), for comparison.
    public var retentionArea: [String: EvalScore] = [:]
    /// Boxed fields judged by the area rule because the image had too little ink in their range, per kind.
    public var retentionFallback: [String: Int] = [:]
    /// Item codes cut off the item ranges, for reference.
    public var itemCodes = EvalCodeSummary()
    /// Whether the ink measurement finds ink in the sensitive regions and boxed fields; nil without the images' luminance.
    public var inkSelfCheck: EvalInkSelfCheck?
    /// The ink constants this report was measured with (design §1.4). A baseline must carry the same ones.
    public var inkParameters = EvalInk.parameters
    /// Leaking regions that were not leaking in the baseline report; nil without `--baseline`.
    public var newLeaks: Int?
    public var newLeakRegions: [EvalNewLeak]?
    /// Union area of the masks over the image area, for samples that were not stopped.
    public var maskAreaRatio: EvalDistribution?
    public var ocrConfidence: EvalConfidenceSummary?
    /// Distribution of acceptance pass counts ("0"..."3") when diagnostics are enabled.
    public var acceptedPassDistribution: [String: Int]?
    /// Masks per rule identifier over all samples, counted on the last rendered image (accepted or stopped); nil without diagnostics.
    /// One mask whose set holds two rules adds one to each, so the sum can exceed the number of masks.
    public var maskRuleCounts: [String: Int]?
    /// Masks per rule identifier and GT field kind, counted over the last rendered image of each sample (accepted or stopped);
    /// nil without diagnostics. Each count is at most the rule's `maskRuleCounts`. Definition: API_LAYER.md「規則×GT 項目の重なり」.
    public var maskRuleFieldCounts: [String: [String: Int]]?
    public var gates: [String: Bool] = [:]
    public var failedGates: [String] = []
    public var meetsThresholds = false
    public var perSample: [EvalSampleRecord]?
}

/// The part of an earlier report that `--baseline` reads: which sensitive regions were leaking in it, by sample file and GT index.
public struct EvalBaseline: Sendable {
    private struct Key: Hashable, Sendable {
        let file: String
        let index: Int
    }

    private let leaking: Set<Key>

    /// Throws when the report has no per-sample records (it must come from a run with `--per-sample`), or when it was measured
    /// with other ink constants or without them: its leaks would then mean something else.
    public static func decode(_ data: Data, inkDelta: Int = EvalInk.delta) throws -> EvalBaseline {
        let report = try JSONDecoder().decode(Report.self, from: data)
        guard report.inkParameters == EvalInk.parameters(delta: inkDelta) else { throw CocoaError(.fileReadCorruptFile) }
        var leaking = Set<Key>()
        for sample in report.perSample {
            for region in sample.regions where EvalRegionKind(rawValue: region.kind)?.isLeak == true {
                leaking.insert(Key(file: sample.file, index: region.index))
            }
        }
        return EvalBaseline(leaking: leaking)
    }

    /// Whether the baseline had this region leaking. A region it does not list counts as not leaking.
    func leaked(file: String, index: Int) -> Bool {
        leaking.contains(Key(file: file, index: index))
    }

    private struct Report: Decodable {
        let inkParameters: EvalInkParameters
        let perSample: [Sample]

        struct Sample: Decodable {
            let file: String
            let regions: [Region]
        }

        struct Region: Decodable {
            let index: Int
            let kind: String
        }
    }
}

/// Accumulates outcomes and turns them into a report. Reports never contain recognized or GT text.
public struct EvalAccumulator: Sendable {
    /// A boxed field counts as retained while the masks cover at most this share of its area (the v1 rule).
    public static let maxMaskedFraction = 0.10
    public static let retentionThresholds: [EvalFieldKind: Int] = [
        .total: 99, .date: 98, .merchant: 97, .item: 95,
        .price: 98, .itemCode: 95, .quantity: 95, .registrationNo: 98,
    ]
    /// Kinds that must appear in the GT. The newer kinds are gated only when the GT has them, so older GT files keep working.
    public static let requiredKinds: Set<EvalFieldKind> = [.total, .date, .merchant, .item]
    public static let maxStopPercent = 2
    public static let maxP95Seconds = 3.0
    /// Classes the redactor no longer masks, so their GT regions are neither leaks nor new leaks. Phone numbers: a store's
    /// number is public and hiding it protects next to nothing (the owner's decision, 2026-12-10). The ink self-check still
    /// counts these regions, because it checks the measurement, not the masks.
    public static let unmaskedClasses: Set<EvalSensitiveClass> = [.phone]

    private let inkDelta: Int
    private var report = EvalReport()
    private var durations: [Double] = []
    private var maskRatios: [Double] = []
    private var confidence = EvalConfidenceSummary()
    private var sawConfidence = false
    private var acceptedPasses: [String: Int] = [:]
    private var sawAcceptedPass = false
    private var maskRuleCounts: [String: Int] = [:]
    private var maskRuleFieldCounts: [String: [String: Int]] = [:]
    private var sawMaskRules = false
    private var selfCheck = EvalInkSelfCheck()
    private var sawInk = false
    private var records: [EvalSampleRecord] = []

    public init(inkDelta: Int = EvalInk.delta) {
        self.inkDelta = inkDelta
        self.report.inkParameters = EvalInk.parameters(delta: inkDelta)
    }

    public mutating func add(_ sample: EvalSample, _ outcome: EvalOutcome) {
        report.samples += 1
        durations.append(outcome.seconds)
        if let reason = outcome.stop {
            report.stopped += 1
            report.stopReasons[reason.rawValue, default: 0] += 1
        }
        let map = outcome.luminance.map { EvalInkMap(luminance: $0, masks: outcome.masks) }
        if let map { recordSelfCheck(sample, map) }
        var leakedClasses: [String] = []
        var regions: [EvalRegionRecord] = []
        for (index, region) in sample.sensitive.enumerated() where !Self.unmaskedClasses.contains(region.sensitiveClass) {
            let key = region.sensitiveClass.rawValue
            let kind: EvalRegionKind
            if outcome.stop == nil {
                let box = region.orientedBox
                let strict: Bool
                if box.isRotated {
                    strict = map.flatMap { inkMap in
                        EvalInkMap.rangePixelRegion(of: box, in: inkMap.luminance).map { inkMap.profile(of: $0).allMasked }
                    } ?? false
                } else {
                    strict = EvalGeometry.covered(box.rect, by: outcome.masks)
                }
                if !strict { report.leaksStrict += 1 }
                kind = Self.classify(box, strictlyCovered: strict, map, delta: inkDelta)
            } else {
                kind = .stopped
            }
            report.leaksByClass[key, default: EvalLeakScore()].total += 1
            report.leakKindsByClass[key, default: [:]][kind.rawValue, default: 0] += 1
            if kind.isLeak {
                report.leaksByClass[key, default: EvalLeakScore()].leaked += 1
                report.leaks += 1
                leakedClasses.append(key)
            }
            regions.append(EvalRegionRecord(index: index, sensitiveClass: key, kind: kind.rawValue))
        }
        var ratio: Double?
        if outcome.stop == nil {
            let value = EvalGeometry.unionArea(of: outcome.masks, within: EvalGeometry.unit)
            maskRatios.append(value)
            ratio = value
        }
        let output = Self.normalize(outcome.stop == nil ? outcome.finalText.joined(separator: "\n") : "")
        var missed: [String] = []
        for field in sample.fields {
            let kind = field.kind.rawValue
            var score = report.retention[kind, default: EvalScore()]
            var areaScore = report.retentionArea[kind, default: EvalScore()]
            score.total += 1
            areaScore.total += 1
            let kept: Bool
            let areaKept: Bool
            if let box = field.orientedBox {
                score.ranged += 1
                areaScore.ranged += 1
                areaKept = outcome.stop == nil
                    && Self.maskedFraction(of: box, by: outcome.masks, map: map) <= Self.maxMaskedFraction
                kept = outcome.stop == nil && judgeBoxed(field, box, outcome, map)
            } else {
                kept = output.contains(Self.normalize(field.text))
                areaKept = kept
            }
            if kept { score.retained += 1 } else { missed.append(kind) }
            if areaKept { areaScore.retained += 1 }
            report.retention[kind] = score
            report.retentionArea[kind] = areaScore
        }
        if !outcome.ocrConfidences.isEmpty {
            sawConfidence = true
            for value in outcome.ocrConfidences {
                confidence.lines += 1
                if value < 0.6 { confidence.below06 += 1 }
                confidence.histogram[min(9, max(0, Int(value * 10)))] += 1
            }
        }
        if outcome.stop == nil, let pass = outcome.acceptedPass {
            sawAcceptedPass = true
            acceptedPasses[String(pass), default: 0] += 1
        }
        var ruleCounts: [String: Int]?
        if let masks = outcome.maskRules {
            sawMaskRules = true
            var counts: [String: Int] = [:]
            for rules in masks {
                for rule in rules { counts[rule, default: 0] += 1 }
            }
            for (rule, count) in counts { maskRuleCounts[rule, default: 0] += count }
            ruleCounts = counts
            if let rects = outcome.renderedMasks, let luminance = outcome.luminance {
                let fields = sample.fields.compactMap { field in field.orientedBox.map { (kind: field.kind.rawValue, box: $0) } }
                let overlaps = EvalRuleFieldOverlap.counts(masks: rects, rules: masks, fields: fields, luminance: luminance, delta: inkDelta)
                for (rule, kinds) in overlaps {
                    for (kind, count) in kinds { maskRuleFieldCounts[rule, default: [:]][kind, default: 0] += count }
                }
            }
        }
        records.append(EvalSampleRecord(file: sample.file, stop: outcome.stop, acceptedPass: outcome.acceptedPass,
                                        leakedClasses: leakedClasses, missedKinds: missed, maskAreaRatio: ratio,
                                        seconds: outcome.seconds, regions: regions, maskRuleCounts: ruleCounts,
                                        detectionFailure: outcome.stop == .detectionError ? outcome.detectionFailure : nil))
    }

    public func finish(includeSamples: Bool = false, baseline: EvalBaseline? = nil) -> EvalReport {
        var result = report
        result.stopRate = result.samples == 0 ? 0 : Double(result.stopped) / Double(result.samples)
        result.p95Seconds = Self.percentile(durations.sorted(), 0.95)
        if !maskRatios.isEmpty {
            let sorted = maskRatios.sorted()
            result.maskAreaRatio = EvalDistribution(mean: sorted.reduce(0, +) / Double(sorted.count),
                                                    p50: Self.percentile(sorted, 0.5),
                                                    p95: Self.percentile(sorted, 0.95),
                                                    max: sorted[sorted.count - 1])
        }
        if sawConfidence { result.ocrConfidence = confidence }
        if sawAcceptedPass { result.acceptedPassDistribution = acceptedPasses }
        if sawMaskRules {
            result.maskRuleCounts = maskRuleCounts
            result.maskRuleFieldCounts = maskRuleFieldCounts
        }
        if sawInk { result.inkSelfCheck = selfCheck }
        if let baseline {
            var news: [EvalNewLeak] = []
            for record in records {
                for region in record.regions where EvalRegionKind(rawValue: region.kind)?.isLeak == true
                    && !baseline.leaked(file: record.file, index: region.index) {
                    news.append(EvalNewLeak(file: record.file, index: region.index, sensitiveClass: region.sensitiveClass))
                }
            }
            result.newLeaks = news.count
            result.newLeakRegions = news
        }
        var gates: [String: Bool] = [
            "leaks": result.leaks == 0,
            "stopRate": result.stopped * 100 <= Self.maxStopPercent * result.samples,
            "p95Seconds": result.p95Seconds <= Self.maxP95Seconds,
        ]
        if let newLeaks = result.newLeaks { gates["newLeaks"] = newLeaks == 0 }
        for kind in EvalFieldKind.allCases {
            guard let threshold = Self.retentionThresholds[kind] else { continue }
            if let score = result.retention[kind.rawValue], score.total > 0 {
                gates["retention.\(kind.rawValue)"] = score.retained * 100 >= threshold * score.total
            } else if Self.requiredKinds.contains(kind) {
                gates["retention.\(kind.rawValue)"] = false
            }
        }
        result.gates = gates
        result.failedGates = gates.filter { !$0.value }.map(\.key).sorted()
        result.meetsThresholds = result.failedGates.isEmpty
        if includeSamples { result.perSample = records }
        return result
    }

    /// The kind of a sensitive region (design §1.2). `strictlyCovered` is the v1 answer: no point of the box is uncovered.
    /// Where the range cannot be judged by ink (§1.1), the v1 answer stands, so a region is never passed on no evidence.
    static func classify(_ box: CGRect, strictlyCovered: Bool, _ map: EvalInkMap?, delta: Int = EvalInk.delta) -> EvalRegionKind {
        classify(EvalOrientedBox(rect: box), strictlyCovered: strictlyCovered, map, delta: delta)
    }

    static func classify(_ box: EvalOrientedBox, strictlyCovered: Bool, _ map: EvalInkMap?, delta: Int = EvalInk.delta) -> EvalRegionKind {
        if strictlyCovered { return .covered }
        guard let map, let region = EvalInkMap.rangePixelRegion(of: box, in: map.luminance) else { return .leakUnverifiable }
        return map.profile(of: region).kind(delta)
    }

    /// Masked area share for v1 comparison and ink-fallback: exact geometry when unrotated, pixel-center share when rotated.
    private static func maskedFraction(of box: EvalOrientedBox, by masks: [CGRect], map: EvalInkMap?) -> Double {
        if !box.isRotated {
            return EvalGeometry.maskedFraction(of: box.rect, by: masks)
        }
        if let map, let region = EvalInkMap.rangePixelRegion(of: box, in: map.luminance) {
            return map.profile(of: region).maskedFraction
        }
        return EvalGeometry.maskedFraction(of: box.rect, by: masks)
    }

    /// Whether a boxed field is kept (design §1.3). An item is judged by its name: the codes at either end are cut off and reported apart.
    private mutating func judgeBoxed(_ field: EvalSample.Field, _ box: EvalOrientedBox, _ outcome: EvalOutcome, _ map: EvalInkMap?) -> Bool {
        let kind = field.kind.rawValue
        guard field.kind == .item else { return judgePiece(box, kind: kind, map, outcome.masks) }
        let aspectRatio = map.map { Double($0.luminance.width) / Double($0.luminance.height) } ?? 1.0
        let cut = EvalItemCut.oriented(text: field.text, box: box, aspectRatio: aspectRatio)
        for code in cut.codes {
            let covered = !judgePiece(code.box, kind: kind, map, outcome.masks)
            if code.digits >= 13 {
                report.itemCodes.long += 1
                if covered { report.itemCodes.longCovered += 1 }
            } else {
                report.itemCodes.short += 1
                if covered { report.itemCodes.shortCovered += 1 }
            }
        }
        return judgePiece(cut.name, kind: kind, map, outcome.masks)
    }

    /// Whether the masks leave a range kept: at most 10% of its ink covered, and no column (half the range's height wide) more than half covered.
    /// A range that cannot be judged by ink is judged by the area rule (v1) instead, and counted as such.
    private mutating func judgePiece(_ piece: EvalOrientedBox, kind: String, _ map: EvalInkMap?, _ masks: [CGRect]) -> Bool {
        if let map, let region = EvalInkMap.rangePixelRegion(of: piece, in: map.luminance) {
            let stats = map.stats(of: region, delta: inkDelta)
            if stats.detectable {
                return stats.covered * 100 <= EvalInk.maxCoveredPercent * stats.ink && !stats.columnFailed
            }
        }
        report.retentionFallback[kind, default: 0] += 1
        return Self.maskedFraction(of: piece, by: masks, map: map) <= Self.maxMaskedFraction
    }

    private mutating func recordSelfCheck(_ sample: EvalSample, _ map: EvalInkMap) {
        sawInk = true
        let delta = inkDelta
        func detected(_ box: EvalOrientedBox) -> Bool {
            guard let region = EvalInkMap.rangePixelRegion(of: box, in: map.luminance) else { return false }
            return map.profile(of: region).detectable(delta)
        }
        for region in sample.sensitive {
            selfCheck.sensitive.total += 1
            if detected(region.orientedBox) { selfCheck.sensitive.detected += 1 }
        }
        for field in sample.fields {
            guard let box = field.orientedBox else { continue }
            var count = selfCheck.fields[field.kind.rawValue, default: EvalInkCount()]
            count.total += 1
            if detected(box) { count.detected += 1 }
            selfCheck.fields[field.kind.rawValue] = count
        }
    }

    /// Nearest rank, as the evaluation has always computed p95.
    static func percentile(_ sorted: [Double], _ fraction: Double) -> Double {
        guard !sorted.isEmpty else { return 0 }
        return sorted[max(0, Int((Double(sorted.count) * fraction).rounded(.up)) - 1)]
    }

    static func normalize(_ text: String) -> String {
        text.folding(options: [.widthInsensitive, .caseInsensitive], locale: nil)
            .filter { !$0.isWhitespace }
    }
}

enum EvalGeometry {
    static let unit = CGRect(x: 0, y: 0, width: 1, height: 1)

    /// Whether the masks cover every point of the target (edges compared exactly, as the evaluation always did).
    static func covered(_ target: CGRect, by masks: [CGRect]) -> Bool {
        let intersections = masks.map { $0.intersection(target) }.filter { !$0.isEmpty }
        let edges = ([target.minX, target.maxX] + intersections.flatMap { [$0.minX, $0.maxX] }).sorted()
        for (left, right) in zip(edges, edges.dropFirst()) where left < right {
            var end = target.minY
            for rect in intersections.sorted(by: { $0.minY < $1.minY })
                where rect.minX <= left && rect.maxX >= right && rect.minY <= end {
                end = max(end, rect.maxY)
            }
            if end < target.maxY { return false }
        }
        return true
    }

    /// Area of the union of the rectangles clipped to `bounds`.
    static func unionArea(of rects: [CGRect], within bounds: CGRect) -> Double {
        let clipped = rects.map { $0.intersection(bounds) }.filter { !$0.isEmpty }
        let edges = Set(clipped.flatMap { [$0.minX, $0.maxX] }).sorted()
        var area = 0.0
        for (left, right) in zip(edges, edges.dropFirst()) {
            var covered = 0.0
            var end = -Double.infinity
            for rect in clipped.filter({ $0.minX <= left && $0.maxX >= right }).sorted(by: { $0.minY < $1.minY }) {
                let start = max(Double(rect.minY), end)
                if Double(rect.maxY) > start { covered += Double(rect.maxY) - start }
                end = max(end, Double(rect.maxY))
            }
            area += covered * Double(right - left)
        }
        return area
    }

    static func maskedFraction(of target: CGRect, by masks: [CGRect]) -> Double {
        unionArea(of: masks, within: target) / Double(target.width * target.height)
    }
}
