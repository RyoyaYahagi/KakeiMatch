import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// Counts, per rule and per GT field kind, the final masks that cover ink of a boxed field (API_LAYER.md「規則×GT 項目の重なり」).
/// A mask counts for a rule and a kind when its rectangle meets a box of that kind and covers at least `EvalInk.minPixels` ink
/// pixels of that box. A mask counts at most once per kind, however many boxes of the kind it covers, so a count never exceeds
/// the number of masks that carry the rule. A box whose ink the measurement cannot see (`EvalRegionInk.detectable`) counts nothing.
enum EvalRuleFieldOverlap {
    static func counts(masks: [CGRect], rules: [Set<String>], fields: [(kind: String, box: CGRect)],
                       luminance: EvalLuminance) -> [String: [String: Int]] {
        precondition(masks.count == rules.count, "every mask needs its rules")
        let blank = EvalInkMap(luminance: luminance, masks: [])
        // The ink of a box is the pixels at or below its threshold, as `EvalRegionInk.ink(_:)` counts them at Δ.
        let ranges: [(kind: String, box: CGRect, pixels: EvalPixelRect, threshold: Int)] = fields.compactMap { field in
            guard let pixels = EvalInkMap.rangePixelRect(of: field.box, in: luminance) else { return nil }
            let profile = blank.profile(of: pixels)
            guard profile.detectable(EvalInk.delta) else { return nil }
            return (field.kind, field.box, pixels, profile.paper - profile.depth(EvalInk.delta))
        }
        var kindsByMask = [Set<String>](repeating: [], count: masks.count)
        for (index, mask) in masks.enumerated() {
            guard let maskPixels = EvalInkMap.maskPixelRect(of: mask, in: luminance) else { continue }
            for range in ranges where mask.intersects(range.box) {
                let covered = inkCovered(maskPixels, range.pixels, threshold: range.threshold, luminance)
                if covered >= EvalInk.minPixels { kindsByMask[index].insert(range.kind) }
            }
        }
        var counts: [String: [String: Int]] = [:]
        for (index, kinds) in kindsByMask.enumerated() {
            for rule in rules[index] {
                for kind in kinds { counts[rule, default: [:]][kind, default: 0] += 1 }
            }
        }
        return counts
    }

    /// The pixels of a range that are ink at `threshold` and lie under a mask.
    private static func inkCovered(_ mask: EvalPixelRect, _ range: EvalPixelRect, threshold: Int, _ luminance: EvalLuminance) -> Int {
        let x0 = max(mask.x0, range.x0), x1 = min(mask.x1, range.x1)
        let y0 = max(mask.y0, range.y0), y1 = min(mask.y1, range.y1)
        guard x0 < x1, y0 < y1 else { return 0 }
        var covered = 0
        for y in y0..<y1 {
            for x in x0..<x1 where Int(luminance.values[y * luminance.width + x]) <= threshold { covered += 1 }
        }
        return covered
    }
}
