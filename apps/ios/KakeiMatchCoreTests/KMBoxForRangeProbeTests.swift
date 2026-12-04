#if canImport(Vision)
import CoreGraphics
import Foundation
import Testing
@testable import KakeiMatchCore
import KMReceiptRedactionEvalKit

/// Temporary diagnostic (PR #560, D date retention): prints the final masks of the redactor next to the ground-truth boxes
/// of the sample, so a field that loses its retention can be matched to the mask that covers it. Removed before the PR is handed back.
struct KMBoxForRangeProbeTests {
    @Test(arguments: ["d28-date-glued-16-digits.jpg", "d32-item-name-glued-jan.jpg"])
    func probe(_ file: String) async throws {
        let directory = KMRedactionSyntheticSetsTests.root.appendingPathComponent("d-synthetic", isDirectory: true)
        let samples = try EvalGroundTruth.decode(Data(contentsOf: directory.appendingPathComponent("gt.json")))
        let sample = try #require(samples.first { $0.file == file })
        for field in sample.fields {
            print("PROBE \(file) field kind=\(field.kind) text=\(field.text) box=\(String(describing: field.box))")
        }
        let data = try Data(contentsOf: directory.appendingPathComponent("images", isDirectory: true).appendingPathComponent(file))
        let outcome = try await KMVisionRedactor.redactWithDiagnostics(data)
        for mask in outcome.result?.masks ?? [] {
            print("PROBE \(file) mask=\(mask)")
        }
        print("PROBE \(file) diagnostics acceptedPass=\(String(describing: outcome.diagnostics.acceptedPass)) maskRules=\(outcome.diagnostics.maskRules)")
    }
}
#endif
