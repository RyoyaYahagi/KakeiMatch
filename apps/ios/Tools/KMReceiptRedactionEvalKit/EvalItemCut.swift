import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// The item codes at either end of an item's text, cut off its range (design §1.3). A code is a run of digits and hyphens with at
/// least 8 digits. The range is cut by character count, as `tools/ingcrowd_to_gt.py` cuts the GT's item boxes (`(0, len(name))`
/// of `len(text)`): every character of the text, full-width or not, takes an equal share of the box.
struct EvalItemCut: Equatable {
    struct Code: Equatable {
        /// The part of the item's range that the code occupies.
        let box: CGRect
        let digits: Int
    }

    struct OrientedCode: Equatable {
        /// The part of the item's oriented range that the code occupies.
        let box: EvalOrientedBox
        let digits: Int
    }

    struct Oriented: Equatable {
        let name: EvalOrientedBox
        let codes: [OrientedCode]
    }

    /// The range of the name once the codes are cut off (the whole range when there is no code).
    let name: CGRect
    let codes: [Code]

    init(text: String, box: CGRect) {
        let oriented = Self.oriented(text: text, box: EvalOrientedBox(rect: box), aspectRatio: 1.0)
        name = oriented.name.rect
        codes = oriented.codes.map { Code(box: $0.box.rect, digits: $0.digits) }
    }

    /// Cuts item codes along the box's local reading axis (matching `ingcrowd_to_gt.py` character-count proportions).
    static func oriented(text: String, box: EvalOrientedBox, aspectRatio: Double = 1.0) -> Oriented {
        // Python's `len` counts code points, so the characters are unicode scalars here as well.
        let scalars = Array(text.unicodeScalars)
        let total = scalars.count
        // Whitespace around the text is not part of the name, as in `text[:start].strip()` in the script.
        let start = scalars.firstIndex { !$0.properties.isWhitespace } ?? total
        let end = scalars.lastIndex { !$0.properties.isWhitespace }.map { $0 + 1 } ?? start
        var leadEnd = start
        while leadEnd < end, Self.isCodeCharacter(scalars[leadEnd]) { leadEnd += 1 }
        var trailStart = end
        while trailStart > start, Self.isCodeCharacter(scalars[trailStart - 1]) { trailStart -= 1 }
        let leadDigits = Self.digits(scalars[start..<leadEnd])
        let trailDigits = Self.digits(scalars[trailStart..<end])
        let hasLead = leadDigits >= 8 && leadEnd < end
        let hasTrail = trailDigits >= 8 && trailStart > start
        let nameStart = hasLead ? leadEnd : start
        let nameEnd = hasTrail ? trailStart : end
        guard total > 0, nameStart < nameEnd, !(hasLead && hasTrail && leadEnd >= trailStart) else {
            return Oriented(name: box, codes: [])
        }
        let before = Double(nameStart) / Double(total)
        let after = Double(total - nameEnd) / Double(total)
        let nameEndFraction = 1.0 - after
        let name = box.subbox(from: before, to: nameEndFraction, aspectRatio: aspectRatio)
        var codes: [OrientedCode] = []
        if hasLead {
            codes.append(OrientedCode(box: box.subbox(from: 0, to: before, aspectRatio: aspectRatio), digits: leadDigits))
        }
        if hasTrail {
            codes.append(OrientedCode(box: box.subbox(from: nameEndFraction, to: 1, aspectRatio: aspectRatio), digits: trailDigits))
        }
        return Oriented(name: name, codes: codes)
    }

    static func isDigit(_ scalar: Unicode.Scalar) -> Bool {
        (0x30...0x39).contains(scalar.value) || (0xFF10...0xFF19).contains(scalar.value)
    }

    static func isCodeCharacter(_ scalar: Unicode.Scalar) -> Bool {
        isDigit(scalar) || scalar.value == 0x2D || scalar.value == 0xFF0D
    }

    static func digits(_ scalars: ArraySlice<Unicode.Scalar>) -> Int {
        scalars.filter(Self.isDigit).count
    }
}
