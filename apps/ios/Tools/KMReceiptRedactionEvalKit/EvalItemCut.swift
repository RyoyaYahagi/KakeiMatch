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

    /// The range of the name once the codes are cut off (the whole range when there is no code).
    let name: CGRect
    let codes: [Code]

    init(text: String, box: CGRect) {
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
            name = box
            codes = []
            return
        }
        let before = Double(nameStart) / Double(total)
        let after = Double(total - nameEnd) / Double(total)
        let left = box.minX + box.width * before
        let right = box.maxX - box.width * after
        name = CGRect(x: left, y: box.minY, width: right - left, height: box.height)
        var codes: [Code] = []
        if hasLead {
            codes.append(Code(box: CGRect(x: box.minX, y: box.minY, width: left - box.minX, height: box.height), digits: leadDigits))
        }
        if hasTrail {
            codes.append(Code(box: CGRect(x: right, y: box.minY, width: box.maxX - right, height: box.height), digits: trailDigits))
        }
        self.codes = codes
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
