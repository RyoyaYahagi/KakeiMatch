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
        // Bounded parallelism cuts macOS CI core-test wall time without changing sample ordering or assertions.
        let accumulator = try await EvalRunner.run(directory: directory.appendingPathComponent("images", isDirectory: true),
                                                    samples: samples, diagnostics: true,
                                                    maxConcurrency: EvalRunner.defaultBatchConcurrency)
        let report = accumulator.finish(includeSamples: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        print("REDACTION-EVAL-BASELINE set=\(set)\n" + String(decoding: try encoder.encode(report), as: UTF8.self))
        #expect(report.samples == samples.count)
    }

    /// The ink measurement must see ink in every sensitive region of the committed synthetic sets before any leak read from it
    /// means anything (design §4, PR-1). The fields are reported in the run's output; only the sensitive regions gate.
    @Test(arguments: [("c-attack", 72), ("d-synthetic", 12)])
    func everySensitiveRegionShowsInk(_ set: String, regions: Int) throws {
        let directory = KMRedactionSyntheticSetsTests.root.appendingPathComponent(set, isDirectory: true)
        let samples = try EvalGroundTruth.decode(Data(contentsOf: directory.appendingPathComponent("gt.json")))
        var accumulator = EvalAccumulator()
        for sample in samples {
            let data = try Data(contentsOf: directory.appendingPathComponent("images", isDirectory: true)
                .appendingPathComponent(sample.file))
            let luminance = try #require(EvalImageLuminance.read(data), "\(sample.file) cannot be read")
            accumulator.add(sample, EvalOutcome(stop: nil, masks: [], finalText: [], seconds: 0, luminance: luminance))
        }
        let check = try #require(accumulator.finish().inkSelfCheck)
        #expect(check.sensitive == EvalInkCount(total: regions, detected: regions), "\(set): sensitive regions with ink")
    }
}
#endif
