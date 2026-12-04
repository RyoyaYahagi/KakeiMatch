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

/// The constants of the ink measurement (design §1.1 and §1.3). `contrast` is provisional until the check on A.
enum EvalInk {
    /// A pixel is ink when it is at least this many levels darker than the paper around it.
    static let contrast = 16
    /// A region with fewer ink pixels than this cannot be judged by ink, so the area rule (v1) decides.
    static let minPixels = 3
    /// The paper is read from a window around the region that extends it by its height or this many pixels, whichever is larger.
    static let minPadding = 8
    /// The nearest-rank percentile of the window's luminance that stands for the paper.
    static let paperPercentile = 0.9
    /// A boxed field is kept while the masks cover at most this percentage of its ink.
    static let maxCoveredPercent = 10
    /// Retention splits a field into columns as wide as half its height (one character) and fails a column whose ink is more than half covered.
    static let columnShare = 0.5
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

/// The input luminance with the pixels the masks cover, so that a region can be measured for the ink the masks leave uncovered.
struct EvalInkMap {
    struct Stats: Equatable {
        /// Ink pixels in the region.
        var ink = 0
        /// Ink pixels under a mask.
        var covered = 0
        /// Whether any pixel of the region (ink or not) is under a mask.
        var masked = false
        /// Whether a column of the region, half its height wide, has more than half of its ink covered.
        var columnFailed = false

        var residual: Int { ink - covered }
    }

    let luminance: EvalLuminance
    private let masked: [Bool]

    init(luminance: EvalLuminance, masks: [CGRect]) {
        self.luminance = luminance
        var masked = [Bool](repeating: false, count: luminance.width * luminance.height)
        for mask in masks {
            guard let rect = Self.pixelRect(of: mask, in: luminance) else { continue }
            for y in rect.y0..<rect.y1 {
                for x in rect.x0..<rect.x1 { masked[y * luminance.width + x] = true }
            }
        }
        self.masked = masked
    }

    /// The pixels of a normalized box (origin at the bottom left), rounded outward the way the redactor rounds its masks.
    /// The redactor rounds in its bottom-left space, so this does too, and only then counts the rows from the top.
    /// Flipping first would let float error move an edge that sits on a whole pixel by one row.
    static func pixelRect(of box: CGRect, in luminance: EvalLuminance) -> EvalPixelRect? {
        let width = CGFloat(luminance.width)
        let height = CGFloat(luminance.height)
        let rect = CGRect(x: box.minX * width, y: box.minY * height, width: box.width * width, height: box.height * height)
            .integral
            .intersection(CGRect(x: 0, y: 0, width: width, height: height))
        guard !rect.isEmpty else { return nil }
        return EvalPixelRect(x0: Int(rect.minX), y0: luminance.height - Int(rect.maxY),
                             x1: Int(rect.maxX), y1: luminance.height - Int(rect.minY))
    }

    /// The ink of a region, and how much of it the masks leave uncovered.
    func stats(of rect: EvalPixelRect) -> Stats {
        let threshold = paper(of: rect) - EvalInk.contrast
        let column = max(1, Int((Double(rect.height) * EvalInk.columnShare).rounded()))
        let columns = (rect.x1 - rect.x0 + column - 1) / column
        var inkByColumn = [Int](repeating: 0, count: columns)
        var coveredByColumn = [Int](repeating: 0, count: columns)
        var stats = Stats()
        for y in rect.y0..<rect.y1 {
            for x in rect.x0..<rect.x1 {
                let index = y * luminance.width + x
                let isMasked = masked[index]
                if isMasked { stats.masked = true }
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
        stats.columnFailed = zip(inkByColumn, coveredByColumn).contains { ink, covered in covered * 2 > ink }
        return stats
    }

    /// The level of the paper around a region: a high percentile of the luminance in a window around it.
    /// Ink is kept under 10% of the window, so the percentile is the paper, not the ink.
    func paper(of rect: EvalPixelRect) -> Int {
        let pad = max(rect.height, EvalInk.minPadding)
        let x0 = max(0, rect.x0 - pad)
        let y0 = max(0, rect.y0 - pad)
        let x1 = min(luminance.width, rect.x1 + pad)
        let y1 = min(luminance.height, rect.y1 + pad)
        var histogram = [Int](repeating: 0, count: 256)
        for y in y0..<y1 {
            for x in x0..<x1 { histogram[Int(luminance.values[y * luminance.width + x])] += 1 }
        }
        let rank = Int((Double((x1 - x0) * (y1 - y0)) * EvalInk.paperPercentile).rounded(.up))
        var seen = 0
        for (level, count) in histogram.enumerated() {
            seen += count
            if seen >= rank { return level }
        }
        return 255
    }
}
