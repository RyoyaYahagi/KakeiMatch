import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// The item codes at either end of an item's text, cut off its range (design §1.3). A code is a run of digits and hyphens with at
/// least 8 digits. Positions are weighted by width: a full-width character counts 2 and a half-width one 1.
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
        let characters = Array(text)
        let weights = characters.map(Self.width)
        let total = weights.reduce(0, +)
        let start = characters.firstIndex { !$0.isWhitespace } ?? characters.count
        let end = characters.lastIndex { !$0.isWhitespace }.map { $0 + 1 } ?? start
        var leadEnd = start
        while leadEnd < end, Self.isCodeCharacter(characters[leadEnd]) { leadEnd += 1 }
        var trailStart = end
        while trailStart > start, Self.isCodeCharacter(characters[trailStart - 1]) { trailStart -= 1 }
        let leadDigits = Self.digits(characters[start..<leadEnd])
        let trailDigits = Self.digits(characters[trailStart..<end])
        let hasLead = leadDigits >= 8 && leadEnd < end
        let hasTrail = trailDigits >= 8 && trailStart > start
        let nameStart = hasLead ? leadEnd : start
        let nameEnd = hasTrail ? trailStart : end
        guard total > 0, nameStart < nameEnd, !(hasLead && hasTrail && leadEnd >= trailStart) else {
            name = box
            codes = []
            return
        }
        let before = Double(weights[0..<nameStart].reduce(0, +)) / Double(total)
        let after = Double(weights[nameEnd...].reduce(0, +)) / Double(total)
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

    /// A full-width character counts 2 and a half-width one 1, as the GT's boxes are cut by width.
    static func width(of character: Character) -> Int {
        guard let scalar = character.unicodeScalars.first else { return 1 }
        return scalar.value < 0x80 || (0xFF61...0xFF9F).contains(scalar.value) ? 1 : 2
    }

    static func isDigit(_ character: Character) -> Bool {
        ("0"..."9").contains(character) || ("０"..."９").contains(character)
    }

    static func isCodeCharacter(_ character: Character) -> Bool {
        isDigit(character) || character == "-" || character == "－"
    }

    static func digits(_ characters: ArraySlice<Character>) -> Int {
        characters.filter(isDigit).count
    }
}
