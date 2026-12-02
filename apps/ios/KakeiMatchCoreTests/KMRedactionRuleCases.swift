import Foundation
import KMReceiptRedactionEvalKit
@testable import KakeiMatchCore

/// The rule-level evaluation set (`apps/ios/eval/redaction/rule-cases.json`): one OCR line per case with what must be hidden
/// and what must stay, written from the ground-truth standard rather than from what the rules do today.
struct KMRuleCaseFile: Decodable {
    let version: Int
    let cases: [KMRuleCase]
}

struct KMRuleCase: Decodable, Sendable {
    struct Mask: Decodable, Sendable {
        let text: String
        let sensitiveClass: EvalSensitiveClass

        private enum CodingKeys: String, CodingKey {
            case text
            case sensitiveClass = "class"
        }
    }

    enum LineKind: String, Decodable, Sendable {
        case plain
        /// The previous line was a sensitive label with no value; the rules take this as `afterLabel`.
        case afterLabel = "after_label"
        /// Kinds the current rules do not take as input. Recorded so a later rule set can use them.
        case item
        case total
        case header
    }

    enum Status: String, Decodable, Sendable {
        case decided
        /// The ground-truth standard does not settle the case; it is reported but not asserted.
        case undecided
    }

    /// How the rules at the base commit behave on the case.
    enum Result: String, Decodable, Sendable {
        case pass
        /// A value that must be hidden is not fully covered.
        case leak
        /// Text that must stay is covered.
        case overMask = "over_mask"
        case both
    }

    let id: String
    let group: String
    let text: String
    let confidence: Float
    let lineKind: LineKind
    let mask: [Mask]
    let keep: [String]
    let status: Status
    /// Only for decided cases. Updating it is how a rule change shows up in review.
    let baseline: Result?
    let note: String?

    /// Throws when a `mask` or `keep` text is not in the line: that is a mistake in the case, not in the rules.
    func evaluate() throws -> Result {
        let mappedKind: KMRedactionLineKind = switch lineKind {
        case .plain: .plain
        case .afterLabel: .afterLabel
        case .item: .item
        case .total: .total
        case .header: .header
        }
        let ranges = KMRedactionRules.ranges(in: text, confidence: confidence, afterLabel: lineKind == .afterLabel, lineKind: mappedKind)
        var hidden = Set<Int>()
        for range in ranges {
            let start = text.distance(from: text.startIndex, to: range.lowerBound)
            hidden.formUnion(start..<start + text.distance(from: range.lowerBound, to: range.upperBound))
        }
        let leaked = try mask.contains { entry in
            try !offsets(of: entry.text).allSatisfy { hidden.contains($0) }
        }
        let over = try keep.contains { part in
            try offsets(of: part).contains { hidden.contains($0) }
        }
        switch (leaked, over) {
        case (false, false): return .pass
        case (true, false): return .leak
        case (false, true): return .overMask
        case (true, true): return .both
        }
    }

    private func offsets(of part: String) throws -> Range<Int> {
        guard !part.isEmpty, let range = text.range(of: part) else { throw CocoaError(.fileReadCorruptFile) }
        let start = text.distance(from: text.startIndex, to: range.lowerBound)
        return start..<start + part.count
    }

    static func load(from path: String) throws -> [KMRuleCase] {
        let file = try JSONDecoder().decode(KMRuleCaseFile.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        return file.cases
    }
}
