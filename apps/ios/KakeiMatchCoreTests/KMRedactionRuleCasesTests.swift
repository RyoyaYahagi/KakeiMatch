import Foundation
import Testing
import KMReceiptRedactionEvalKit
@testable import KakeiMatchCore

extension KMRuleCase: CustomTestStringConvertible {
    var testDescription: String { id }
}

/// Runs `apps/ios/eval/redaction/rule-cases.json` against `KMRedactionRules` without Vision.
/// Each decided case must behave as its recorded `baseline` says; changing a rule changes the baselines in the same diff.
struct KMRedactionRuleCasesTests {
    static let path = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("eval/redaction/rule-cases.json").path
    static let cases: [KMRuleCase] = (try? KMRuleCase.load(from: path)) ?? []

    @Test
    func caseSetIsWellFormed() throws {
        let cases = try KMRuleCase.load(from: Self.path)
        #expect(cases.count >= 200)
        #expect(Set(cases.map(\.id)).count == cases.count, "case ids must be unique")
        for entry in cases {
            // evaluate() throws when a mask or keep text is missing from the line.
            _ = try entry.evaluate()
            if entry.status == .decided {
                #expect(entry.baseline != nil, "\(entry.id) needs a baseline")
                #expect(!entry.mask.isEmpty || !entry.keep.isEmpty, "\(entry.id) expects nothing")
            } else {
                #expect(entry.baseline == nil, "\(entry.id) is undecided and must not record a baseline")
            }
        }
        let classes = Set(cases.flatMap { $0.mask.map(\.sensitiveClass) })
        let textClasses = Set(EvalSensitiveClass.allCases).subtracting([.barcode, .unclassified])
        #expect(textClasses.isSubset(of: classes), "missing classes: \(textClasses.subtracting(classes))")
    }

    @Test(arguments: KMRedactionRuleCasesTests.cases.filter { $0.status == .decided })
    func ruleMatchesRecordedBaseline(_ entry: KMRuleCase) throws {
        #expect(try entry.evaluate() == entry.baseline)
    }

    @Test
    func printsBaselineSummary() throws {
        var counts: [String: Int] = [:]
        var undecided = 0
        for entry in try KMRuleCase.load(from: Self.path) {
            guard entry.status == .decided else { undecided += 1; continue }
            counts[try entry.evaluate().rawValue, default: 0] += 1
        }
        print("RULE-CASES-BASELINE \(counts.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ")) undecided=\(undecided)")
    }
}
