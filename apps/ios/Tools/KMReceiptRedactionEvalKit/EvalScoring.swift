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

    public init(
        stop: EvalStopReason?,
        masks: [CGRect],
        finalText: [String],
        seconds: Double,
        ocrConfidences: [Float] = [],
        acceptedPass: Int? = nil
    ) {
        self.stop = stop
        self.masks = masks
        self.finalText = finalText
        self.seconds = seconds
        self.ocrConfidences = ocrConfidences
        self.acceptedPass = acceptedPass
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

    public init(
        file: String,
        stop: EvalStopReason?,
        acceptedPass: Int? = nil,
        leakedClasses: [String],
        missedKinds: [String],
        maskAreaRatio: Double?,
        seconds: Double
    ) {
        self.file = file
        self.stop = stop
        self.acceptedPass = acceptedPass
        self.leakedClasses = leakedClasses
        self.missedKinds = missedKinds
        self.maskAreaRatio = maskAreaRatio
        self.seconds = seconds
    }
}

public struct EvalReport: Codable, Equatable, Sendable {
    public var samples = 0
    public var stopped = 0
    public var stopRate = 0.0
    public var stopReasons: [String: Int] = [:]
    public var leaks = 0
    public var leaksByClass: [String: EvalLeakScore] = [:]
    public var p95Seconds = 0.0
    public var retention: [String: EvalScore] = [:]
    /// Union area of the masks over the image area, for samples that were not stopped.
    public var maskAreaRatio: EvalDistribution?
    public var ocrConfidence: EvalConfidenceSummary?
    /// Distribution of acceptance pass counts ("0"..."3") when diagnostics are enabled.
    public var acceptedPassDistribution: [String: Int]?
    public var gates: [String: Bool] = [:]
    public var failedGates: [String] = []
    public var meetsThresholds = false
    public var perSample: [EvalSampleRecord]?
}

/// Accumulates outcomes and turns them into a report. Reports never contain recognized or GT text.
public struct EvalAccumulator: Sendable {
    /// A boxed field counts as retained while the masks cover at most this share of its area.
    public static let maxMaskedFraction = 0.10
    public static let retentionThresholds: [EvalFieldKind: Int] = [
        .total: 99, .date: 98, .merchant: 97, .item: 95,
        .price: 98, .itemCode: 95, .quantity: 95, .registrationNo: 98,
    ]
    /// Kinds that must appear in the GT. The newer kinds are gated only when the GT has them, so older GT files keep working.
    public static let requiredKinds: Set<EvalFieldKind> = [.total, .date, .merchant, .item]
    public static let maxStopPercent = 2
    public static let maxP95Seconds = 3.0

    private var report = EvalReport()
    private var durations: [Double] = []
    private var maskRatios: [Double] = []
    private var confidence = EvalConfidenceSummary()
    private var sawConfidence = false
    private var acceptedPasses: [String: Int] = [:]
    private var sawAcceptedPass = false
    private var records: [EvalSampleRecord] = []

    public init() {}

    public mutating func add(_ sample: EvalSample, _ outcome: EvalOutcome) {
        report.samples += 1
        durations.append(outcome.seconds)
        if let reason = outcome.stop {
            report.stopped += 1
            report.stopReasons[reason.rawValue, default: 0] += 1
        }
        var leakedClasses: [String] = []
        for region in sample.sensitive {
            let key = region.sensitiveClass.rawValue
            report.leaksByClass[key, default: EvalLeakScore()].total += 1
            if outcome.stop == nil, !EvalGeometry.covered(region.box.rect, by: outcome.masks) {
                report.leaksByClass[key, default: EvalLeakScore()].leaked += 1
                report.leaks += 1
                leakedClasses.append(key)
            }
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
            var score = report.retention[field.kind.rawValue, default: EvalScore()]
            score.total += 1
            let kept: Bool
            if let box = field.box {
                score.ranged += 1
                kept = outcome.stop == nil
                    && EvalGeometry.maskedFraction(of: box.rect, by: outcome.masks) <= Self.maxMaskedFraction
            } else {
                kept = output.contains(Self.normalize(field.text))
            }
            if kept { score.retained += 1 } else { missed.append(field.kind.rawValue) }
            report.retention[field.kind.rawValue] = score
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
        records.append(EvalSampleRecord(file: sample.file, stop: outcome.stop, acceptedPass: outcome.acceptedPass,
                                        leakedClasses: leakedClasses, missedKinds: missed, maskAreaRatio: ratio,
                                        seconds: outcome.seconds))
    }

    public func finish(includeSamples: Bool = false) -> EvalReport {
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
        var gates: [String: Bool] = [
            "leaks": result.leaks == 0,
            "stopRate": result.stopped * 100 <= Self.maxStopPercent * result.samples,
            "p95Seconds": result.p95Seconds <= Self.maxP95Seconds,
        ]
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
