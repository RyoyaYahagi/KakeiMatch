import Foundation

/// Actual 26.9.0 accounts/title + accounts/payees. Import title-casing is deliberately NOT NFKC.
/// The PWA's edit/readback comparison uses a different, ASCII-only lowercasing key.
enum KMPayeeNormalization {
    static func merchantKey(_ value: String) -> String {
        let normalized = KMJSString.trim(value.precomposedStringWithCompatibilityMapping)
        var result = "", pendingSpace = false
        for scalar in normalized.unicodeScalars {
            if KMJSString.isWhitespace(scalar) { pendingSpace = true; continue }
            if pendingSpace { result.append(" "); pendingSpace = false }
            result.unicodeScalars.append((65...90).contains(scalar.value) ? UnicodeScalar(scalar.value + 32)! : scalar)
        }
        return result
    }
    static func trimmed(_ value: String) -> String {
        KMJSString.trim(value)
    }
    private struct Rules: Decodable {
        var character: String
        var lowerCaseWords: [String]
        var specials: [String]
    }
    /// Compiled once: import normalizes every row, and re-reading the bundle JSON and recompiling ~dozens of
    /// regexes per row made a large statement import take seconds. A failed load is not cached so it still throws each call.
    private struct Compiled {
        var rules: Rules
        var wordRegex: NSRegularExpression
        var specials: [(pattern: String, regex: NSRegularExpression)]
    }
    private final class CompiledCache: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Compiled?
        func get(_ load: () throws -> Compiled) throws -> Compiled {
            lock.lock(); defer { lock.unlock() }
            if let value { return value }
            let loaded = try load()
            value = loaded
            return loaded
        }
    }
    private static let cache = CompiledCache()
    private static func loadCompiled() throws -> Compiled {
        guard let url = Bundle.main.url(forResource: "payee-normalization", withExtension: "json") else {
            throw KMDataError.invalidData("支払先の正規化設定を読み込めません。")
        }
        let rules = try JSONDecoder().decode(Rules.self, from: Data(contentsOf: url))
        let character = rules.character
        let whitespace = #"[\u0009-\u000D\u0020\u00A0\u1680\u2000-\u200A\u2028\u2029\u202F\u205F\u3000\uFEFF]"#
        let pattern = "(?:(?:(\(whitespace)?(?:^|[.\\(\\)!?;:\"-])\(whitespace)*)(\(character)))|(\(character)))(\(character)*[’']*\(character)*)"
        let specials = try rules.specials.map { special in
            // JS \b is ASCII word-boundary, unlike Foundation's Unicode \b.
            // Actual interpolates these trusted patterns verbatim (including the dots in Node.js/Next.js).
            (special, try NSRegularExpression(pattern: "(?<![A-Za-z0-9_])" + special + "(?![A-Za-z0-9_])", options: .caseInsensitive))
        }
        return Compiled(rules: rules, wordRegex: try NSRegularExpression(pattern: pattern), specials: specials)
    }
    static func importedName(_ input: String) throws -> String {
        let compiled = try cache.get(loadCompiled)
        let rules = compiled.rules, regex = compiled.wordRegex
        var result = trimmed(input).lowercased()
        let original = result as NSString
        for match in regex.matches(in: result, range: NSRange(location: 0, length: original.length)).reversed() {
            func group(_ index: Int) -> String {
                let range = match.range(at: index)
                return range.location == NSNotFound ? "" : original.substring(with: range)
            }
            let full = group(0), lead = group(1), forced = group(2), lower = group(3), rest = group(4)
            let replacement: String
            if full.unicodeScalars.first.map(KMJSString.isWhitespace) == true { replacement = String(full.dropFirst()) }
            else if full.first == "(" || full.first == ")" { continue }
            else { replacement = full }
            let value = forced.isEmpty && rules.lowerCaseWords.contains(lower + rest)
                ? replacement : lead + (lower.isEmpty ? forced : lower).uppercased() + rest
            result = (result as NSString).replacingCharacters(in: match.range, with: value)
        }
        for (special, regex) in compiled.specials {
            result = regex.stringByReplacingMatches(in: result, range: NSRange(location: 0, length: (result as NSString).length), withTemplate: special)
        }
        return result
    }
}
