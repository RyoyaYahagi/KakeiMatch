import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// The luminance of an input image, read the way the redactor reads it (upright). Row 0 is the top row; 0 is black, 255 is white.
public struct EvalLuminance: Sendable, Equatable {
    public let width: Int
    public let height: Int
    public let values: [UInt8]

    public init?(width: Int, height: Int, values: [UInt8]) {
        guard width > 0, height > 0, values.count == width * height else { return nil }
        self.width = width
        self.height = height
        self.values = values
    }
}

/// Why `--ink-delta` is rejected.
public enum EvalInkDeltaError: Error, Equatable, Sendable {
    /// `--ink-delta` was passed without a following value.
    case missingValue
    /// The value after `--ink-delta` is not a base-10 integer.
    case invalidValue(String)
    /// The integer is outside the calibrated range (`EvalInkCalibration.minDelta...EvalInkCalibration.maxDelta`, i.e. 16...64).
    case outOfRange(Int)
}

/// The constants of the ink measurement (design §1.1 and §1.4). `delta` is the default Δ selected on A (§1.5).
public enum EvalInk {
    /// Least depth below the paper that counts as ink: Δ. 36 is Δ* (`selectedDelta`: 36) of the calibration on A (`--calibrate-ink`, §1.5, run `20261207T224644-b18f1e`).
    /// Calibrated at commit `e5b63073a7bbd94d23b057e1db5e4e5f8c54cf68` on 2026-12-07, `knownSHA256` `e7b567148002a9f08dd04c615a4b5b8ffb91341c8d4f7d64e6c35ae6a6c1f529` (KNOWN-v4):
    /// on A, only Δ=36 detected an actual ink region with remaining digits (`restaurant_0125` r0) as a leak;
    /// a dark band without glyph shapes (`restaurant_0125` r1) was moved from `none` to `unresolved` in KNOWN-v4 as a metric blind spot; retention and mask area were identical across Δ.
    /// (Prior calibration at commit `4efb32a` on 2026-12-04, `KNOWN.json` SHA-256 `8b3e673589cb4907a71273535d00097d425271d4ba2c9c3f3f8ad4018205e5ef` had selected Δ*=48.)
    public static let delta = 36
    /// Valid range for `--ink-delta` (matches the calibration sweep in `EvalInkCalibration`, design §1.5).
    public static let validDeltaRange: ClosedRange<Int> = EvalInkCalibration.minDelta...EvalInkCalibration.maxDelta
    /// A range whose depth is under this cannot be judged by ink: the paper's noise and the JPEG's are as deep as the ink.
    static let minDepth = 16
    /// The depth never exceeds this share of the range's own contrast, so faint print is still counted as ink.
    static let depthShare = 0.5
    /// The nearest-rank percentile of the range's luminance that stands for the paper.
    static let paperPercentile = 0.9
    /// The nearest-rank percentile of the range's luminance that stands for its darkest ink.
    static let inkPercentile = 0.05
    /// A range with fewer ink pixels than this cannot be judged by ink, so the area rule (v1) decides.
    static let minPixels = 3
    /// A boxed field is kept while the masks cover at most this percentage of its ink.
    static let maxCoveredPercent = 10
    /// Retention splits a field into columns as wide as half its height (one character) and fails a column whose ink is more than half covered.
    static let columnShare = 0.5

    public static let parameters = parameters(delta: delta)

    public static func parameters(delta: Int) -> EvalInkParameters {
        EvalInkParameters(delta: delta, minDepth: minDepth, depthShare: depthShare,
                          paperPercentile: paperPercentile, inkPercentile: inkPercentile,
                          minPixels: minPixels)
    }

    @discardableResult
    public static func validateDelta(_ value: Int) throws -> Int {
        guard validDeltaRange.contains(value) else { throw EvalInkDeltaError.outOfRange(value) }
        return value
    }

    public static func parseDelta(_ raw: String) throws -> Int {
        guard let value = Int(raw) else { throw EvalInkDeltaError.invalidValue(raw) }
        return try validateDelta(value)
    }
}

/// What a sensitive region came to. `stopped` is only for regions of a sample the redactor stopped.
enum EvalRegionKind: String, Equatable, Sendable {
    case covered
    case leakUnmasked = "leak_unmasked"
    case leakPartial = "leak_partial"
    case leakUnverifiable = "leak_unverifiable"
    case marginOnly = "margin_only"
    case stopped

    var isLeak: Bool {
        self == .leakUnmasked || self == .leakPartial || self == .leakUnverifiable
    }
}

/// A pixel rectangle with a top-left origin. `x1` and `y1` are exclusive.
struct EvalPixelRect: Equatable {
    let x0: Int
    let y0: Int
    let x1: Int
    let y1: Int

    var height: Int { y1 - y0 }
}

/// A pixel-space region in top-left image coordinates: either an axis-aligned rectangle (unrotated fast path)
/// or a rotated rectangle whose membership is decided by whether pixel center `(x + 0.5, y + 0.5)` falls in local `[0, width) x [0, height)`.
enum EvalPixelRegion: Equatable {
    struct Rotated: Equatable {
        let bounds: EvalPixelRect
        let originX: Double
        let originY: Double
        let width: Double
        let height: Double
        let cosAngle: Double
        let sinAngle: Double

        /// Returns local coordinate `u` along the box's reading axis when pixel `(x, y)`'s center is inside the rotated box.
        @inline(__always)
        func localU(x: Int, y: Int) -> Double? {
            let dx = Double(x) + 0.5 - originX
            let dy = Double(y) + 0.5 - originY
            let u = dx * cosAngle + dy * sinAngle
            guard u >= 0, u < width else { return nil }
            let v = -dx * sinAngle + dy * cosAngle
            guard v >= 0, v < height else { return nil }
            return u
        }
    }

    case rect(EvalPixelRect)
    case rotated(Rotated)

    var bounds: EvalPixelRect {
        switch self {
        case .rect(let rect): return rect
        case .rotated(let rotated): return rotated.bounds
        }
    }

    @inline(__always)
    func contains(x: Int, y: Int) -> Bool {
        switch self {
        case .rect(let rect):
            return x >= rect.x0 && x < rect.x1 && y >= rect.y0 && y < rect.y1
        case .rotated(let rotated):
            return rotated.localU(x: x, y: y) != nil
        }
    }
}

/// The luminance of one range (a sensitive box or a retained field's box), reduced to counts by level. That is all the ink
/// measurement needs at any Δ (design §1.1), so the calibration can compare Δ values without keeping the images.
struct EvalRegionInk: Equatable {
    /// Pixels of the range by luminance level (0...255).
    let counts: [Int]
    /// The pixels the masks leave uncovered, by luminance level.
    let uncovered: [Int]
    /// Whether any pixel of the range is under a mask, ink or not.
    let masked: Bool
    /// The paper: the nearest-rank `paperPercentile` of the range's own luminance.
    let paper: Int
    /// The darkest ink: the nearest-rank `inkPercentile` of the range's own luminance.
    let floor: Int

    init(counts: [Int], uncovered: [Int], masked: Bool) {
        self.counts = counts
        self.uncovered = uncovered
        self.masked = masked
        paper = Self.level(counts, EvalInk.paperPercentile)
        floor = Self.level(counts, EvalInk.inkPercentile)
    }

    /// A range with no pixels. It has no contrast, so no ink, and the area rule (v1) decides it.
    static let empty = EvalRegionInk(counts: [Int](repeating: 0, count: 256), uncovered: [Int](repeating: 0, count: 256), masked: false)

    /// Whether the range has at least one pixel and every pixel is under a mask.
    var allMasked: Bool {
        counts.contains { $0 > 0 } && uncovered.allSatisfy { $0 == 0 }
    }

    /// Share of the range's pixels that lie under a mask (0 when the range has no pixels).
    var maskedFraction: Double {
        let total = counts.reduce(0, +)
        guard total > 0 else { return 0 }
        let unmasked = uncovered.reduce(0, +)
        return Double(total - unmasked) / Double(total)
    }

    /// The contrast C of the range: paper minus darkest ink.
    var contrast: Int { paper - floor }

    /// The depth D at Δ: Δ, capped at half the range's own contrast (design §1.1).
    func depth(_ delta: Int) -> Int {
        min(delta, Int(Double(contrast) * EvalInk.depthShare))
    }

    /// Ink pixels of the range at Δ: levels at or below the paper minus D.
    func ink(_ delta: Int) -> Int {
        Self.count(counts, atOrBelow: paper - depth(delta))
    }

    /// Ink pixels the masks leave uncovered at Δ.
    func residual(_ delta: Int) -> Int {
        Self.count(uncovered, atOrBelow: paper - depth(delta))
    }

    /// Whether the range can be judged by ink at Δ: its depth is at least `minDepth`, and it has `minPixels` ink pixels.
    func detectable(_ delta: Int) -> Bool {
        depth(delta) >= EvalInk.minDepth && ink(delta) >= EvalInk.minPixels
    }

    /// Whether the cap of half the contrast holds the depth below Δ, so raising Δ would not count any more ink.
    func capped(_ delta: Int) -> Bool {
        depth(delta) < delta
    }

    /// The kind of the range at Δ when the masks do not cover every point of its box (the v1 cover is checked by the caller).
    func kind(_ delta: Int) -> EvalRegionKind {
        guard detectable(delta) else { return .leakUnverifiable }
        if residual(delta) < EvalInk.minPixels { return .marginOnly }
        return masked ? .leakPartial : .leakUnmasked
    }

    /// The nearest-rank level of a histogram: the first level at which the cumulative count reaches the rank.
    static func level(_ histogram: [Int], _ fraction: Double) -> Int {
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

    static func count(_ histogram: [Int], atOrBelow level: Int) -> Int {
        guard level >= 0 else { return 0 }
        return histogram[0...min(level, histogram.count - 1)].reduce(0, +)
    }
}

/// The input luminance with the pixels the masks cover, so that a region can be measured for the ink the masks leave uncovered.
struct EvalInkMap {
    struct Stats: Equatable {
        /// Ink pixels in the range.
        var ink = 0
        /// Ink pixels under a mask.
        var covered = 0
        /// Whether any pixel of the range (ink or not) is under a mask.
        var masked = false
        /// Whether a column of the range, half its height wide, has more than half of its ink covered.
        var columnFailed = false
        /// Whether the range can be judged by ink at Δ (see `EvalRegionInk.detectable`).
        var detectable = false

        var residual: Int { ink - covered }
    }

    let luminance: EvalLuminance
    private let masked: [Bool]

    init(luminance: EvalLuminance, masks: [CGRect]) {
        self.luminance = luminance
        var masked = [Bool](repeating: false, count: luminance.width * luminance.height)
        for mask in masks {
            guard let rect = Self.maskPixelRect(of: mask, in: luminance) else { continue }
            for y in rect.y0..<rect.y1 {
                for x in rect.x0..<rect.x1 { masked[y * luminance.width + x] = true }
            }
        }
        self.masked = masked
    }

    /// The pixels a mask paints, rounded outward the way the redactor rounds its masks (design §1.1).
    /// The redactor rounds in its bottom-left space, so this does too, and only then counts the rows from the top.
    /// Flipping first would let float error move an edge that sits on a whole pixel by one row.
    static func maskPixelRect(of box: CGRect, in luminance: EvalLuminance) -> EvalPixelRect? {
        let width = CGFloat(luminance.width)
        let height = CGFloat(luminance.height)
        let rect = CGRect(x: box.minX * width, y: box.minY * height, width: box.width * width, height: box.height * height)
            .integral
            .intersection(CGRect(x: 0, y: 0, width: width, height: height))
        guard !rect.isEmpty else { return nil }
        return EvalPixelRect(x0: Int(rect.minX), y0: luminance.height - Int(rect.maxY),
                             x1: Int(rect.maxX), y1: luminance.height - Int(rect.minY))
    }

    /// The pixels a range measures: those whose centres lie inside the box (design §1.1). The left and bottom edges are
    /// included and the right and top edges are not, and nothing is rounded outward. Column `i` is inside when
    /// `minX <= i + 0.5 < maxX`, and the rows are counted the same way in the bottom-left space before they are flipped.
    static func rangePixelRect(of box: CGRect, in luminance: EvalLuminance) -> EvalPixelRect? {
        let width = CGFloat(luminance.width)
        let height = CGFloat(luminance.height)
        guard let columns = centred(box.minX * width, box.maxX * width, luminance.width),
              let rows = centred(box.minY * height, box.maxY * height, luminance.height) else { return nil }
        return EvalPixelRect(x0: columns.lowerBound, y0: luminance.height - rows.upperBound,
                             x1: columns.upperBound, y1: luminance.height - rows.lowerBound)
    }

    /// Pixel-space region of an oriented box. Unrotated boxes use the exact `rangePixelRect` fast path; rotated boxes test
    /// pixel centers `(x + 0.5, y + 0.5)` against the clockwise-rotated rectangle pivoted at the unrotated top-left corner.
    static func rangePixelRegion(of box: EvalOrientedBox, in luminance: EvalLuminance) -> EvalPixelRegion? {
        if !box.isRotated {
            return rangePixelRect(of: box.rect, in: luminance).map { .rect($0) }
        }
        let imgWidth = Double(luminance.width)
        let imgHeight = Double(luminance.height)
        let originX = Double(box.rect.minX) * imgWidth
        let originY = (1.0 - Double(box.rect.maxY)) * imgHeight
        let width = Double(box.rect.width) * imgWidth
        let height = Double(box.rect.height) * imgHeight
        guard width > 0, height > 0 else { return nil }
        let radians = box.rotation * .pi / 180
        let cosAngle = cos(radians)
        let sinAngle = sin(radians)
        let c0x = originX
        let c0y = originY
        let c1x = originX + width * cosAngle
        let c1y = originY + width * sinAngle
        let c2x = originX - height * sinAngle
        let c2y = originY + height * cosAngle
        let c3x = c1x - height * sinAngle
        let c3y = c1y + height * cosAngle
        let x0 = max(0, Int(floor(min(min(c0x, c1x), min(c2x, c3x)))))
        let x1 = min(luminance.width, Int(ceil(max(max(c0x, c1x), max(c2x, c3x)))))
        let y0 = max(0, Int(floor(min(min(c0y, c1y), min(c2y, c3y)))))
        let y1 = min(luminance.height, Int(ceil(max(max(c0y, c1y), max(c2y, c3y)))))
        guard x0 < x1, y0 < y1 else { return nil }
        return .rotated(EvalPixelRegion.Rotated(
            bounds: EvalPixelRect(x0: x0, y0: y0, x1: x1, y1: y1),
            originX: originX,
            originY: originY,
            width: width,
            height: height,
            cosAngle: cosAngle,
            sinAngle: sinAngle
        ))
    }

    /// The whole pixels `i` in `0..<count` whose centres satisfy `low <= i + 0.5 < high`, clamped to the image.
    private static func centred(_ low: CGFloat, _ high: CGFloat, _ count: Int) -> Range<Int>? {
        let limit = CGFloat(count)
        let first = Int(min(limit, max(0, (low - 0.5).rounded(.up))))
        let end = Int(min(limit, max(0, (high - 0.5).rounded(.up))))
        return first < end ? first..<end : nil
    }

    /// The luminance of a range, as counts by level, and how many of them the masks leave uncovered.
    func profile(of rect: EvalPixelRect) -> EvalRegionInk {
        var counts = [Int](repeating: 0, count: 256)
        var uncovered = [Int](repeating: 0, count: 256)
        var anyMasked = false
        for y in rect.y0..<rect.y1 {
            for x in rect.x0..<rect.x1 {
                let index = y * luminance.width + x
                let level = Int(luminance.values[index])
                counts[level] += 1
                if masked[index] {
                    anyMasked = true
                } else {
                    uncovered[level] += 1
                }
            }
        }
        return EvalRegionInk(counts: counts, uncovered: uncovered, masked: anyMasked)
    }

    /// The luminance of an oriented region, as counts by level, and how many of them the masks leave uncovered.
    func profile(of region: EvalPixelRegion) -> EvalRegionInk {
        switch region {
        case .rect(let rect):
            return profile(of: rect)
        case .rotated(let rotated):
            var counts = [Int](repeating: 0, count: 256)
            var uncovered = [Int](repeating: 0, count: 256)
            var anyMasked = false
            for y in rotated.bounds.y0..<rotated.bounds.y1 {
                for x in rotated.bounds.x0..<rotated.bounds.x1 {
                    guard rotated.localU(x: x, y: y) != nil else { continue }
                    let index = y * luminance.width + x
                    let level = Int(luminance.values[index])
                    counts[level] += 1
                    if masked[index] {
                        anyMasked = true
                    } else {
                        uncovered[level] += 1
                    }
                }
            }
            return EvalRegionInk(counts: counts, uncovered: uncovered, masked: anyMasked)
        }
    }

    /// The ink of a range at Δ, and how much of it the masks leave uncovered. Column counts serve retention.
    func stats(of rect: EvalPixelRect, delta: Int = EvalInk.delta) -> Stats {
        let profile = profile(of: rect)
        let threshold = profile.paper - profile.depth(delta)
        let column = max(1, Int((Double(rect.height) * EvalInk.columnShare).rounded()))
        let columns = (rect.x1 - rect.x0 + column - 1) / column
        var inkByColumn = [Int](repeating: 0, count: columns)
        var coveredByColumn = [Int](repeating: 0, count: columns)
        var stats = Stats()
        for y in rect.y0..<rect.y1 {
            for x in rect.x0..<rect.x1 {
                let index = y * luminance.width + x
                let isMasked = masked[index]
                guard Int(luminance.values[index]) <= threshold else { continue }
                let slot = (x - rect.x0) / column
                stats.ink += 1
                inkByColumn[slot] += 1
                if isMasked {
                    stats.covered += 1
                    coveredByColumn[slot] += 1
                }
            }
        }
        stats.masked = profile.masked
        stats.detectable = profile.detectable(delta)
        stats.columnFailed = zip(inkByColumn, coveredByColumn).contains { ink, covered in covered * 2 > ink }
        return stats
    }

    /// The ink of an oriented region at Δ, with local-coordinate columns for rotated regions.
    func stats(of region: EvalPixelRegion, delta: Int = EvalInk.delta) -> Stats {
        switch region {
        case .rect(let rect):
            return stats(of: rect, delta: delta)
        case .rotated(let rotated):
            let profile = profile(of: region)
            let threshold = profile.paper - profile.depth(delta)
            let column = max(1, Int((rotated.height * EvalInk.columnShare).rounded()))
            let columns = max(1, Int(ceil(rotated.width / Double(column))))
            var inkByColumn = [Int](repeating: 0, count: columns)
            var coveredByColumn = [Int](repeating: 0, count: columns)
            var stats = Stats()
            for y in rotated.bounds.y0..<rotated.bounds.y1 {
                for x in rotated.bounds.x0..<rotated.bounds.x1 {
                    guard let u = rotated.localU(x: x, y: y) else { continue }
                    let index = y * luminance.width + x
                    let isMasked = masked[index]
                    guard Int(luminance.values[index]) <= threshold else { continue }
                    let slot = min(columns - 1, Int(u / Double(column)))
                    stats.ink += 1
                    inkByColumn[slot] += 1
                    if isMasked {
                        stats.covered += 1
                        coveredByColumn[slot] += 1
                    }
                }
            }
            stats.masked = profile.masked
            stats.detectable = profile.detectable(delta)
            stats.columnFailed = zip(inkByColumn, coveredByColumn).contains { ink, covered in covered * 2 > ink }
            return stats
        }
    }
}
