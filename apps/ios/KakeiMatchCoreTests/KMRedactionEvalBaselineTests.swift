#if canImport(Vision)
import Foundation
import Testing
import KMReceiptRedactionEvalKit

/// Runs the real redactor over the synthetic sets and prints the report, so every macOS run shows where the current rules stand.
/// It does not gate yet: the baseline has leaks and over-masking by design, and the gates become assertions once the rules pass them.
@Suite(.serialized)
struct KMRedactionEvalBaselineTests {
    @Test(arguments: ["c-attack", "d-synthetic"])
    func recordsBaseline(_ set: String) async throws {
        let directory = KMRedactionSyntheticSetsTests.root.appendingPathComponent(set, isDirectory: true)
        let samples = try EvalGroundTruth.decode(Data(contentsOf: directory.appendingPathComponent("gt.json")))
        let accumulator = try await EvalRunner.run(directory: directory.appendingPathComponent("images", isDirectory: true),
                                                    samples: samples, diagnostics: true)
        let report = accumulator.finish(includeSamples: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        print("REDACTION-EVAL-BASELINE set=\(set)\n" + String(decoding: try encoder.encode(report), as: UTF8.self))
        #expect(report.samples == samples.count)
    }
}
#endif
