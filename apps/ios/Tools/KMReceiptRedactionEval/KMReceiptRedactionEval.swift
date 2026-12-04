import Foundation
import KMReceiptRedactionEvalKit

@main
enum KMReceiptRedactionEval {
    private static let usage = "Usage: km-receipt-redaction-eval IMAGE_DIRECTORY GT.json [--diagnostics] [--per-sample] [--baseline REPORT.json]\n"

    static func main() async {
        do {
            try await run()
        } catch {
            FileHandle.standardError.write(Data(("Evaluation failed. " + usage).utf8))
            exit(2)
        }
    }

    private static func run() async throws {
        var arguments = Array(CommandLine.arguments.dropFirst())
        let diagnostics = arguments.contains("--diagnostics")
        let perSample = arguments.contains("--per-sample")
        var baseline: EvalBaseline?
        if let flag = arguments.firstIndex(of: "--baseline") {
            guard arguments.indices.contains(flag + 1) else { throw CocoaError(.fileReadInvalidFileName) }
            baseline = try EvalBaseline.decode(Data(contentsOf: URL(fileURLWithPath: arguments[flag + 1])))
            arguments.removeSubrange(flag...(flag + 1))
        }
        arguments.removeAll { $0 == "--diagnostics" || $0 == "--per-sample" }
        guard arguments.count == 2 else { throw CocoaError(.fileReadInvalidFileName) }
        let directory = URL(fileURLWithPath: arguments[0], isDirectory: true)
        let samples = try EvalGroundTruth.decode(Data(contentsOf: URL(fileURLWithPath: arguments[1])))
        let accumulator = try await EvalRunner.run(directory: directory, samples: samples, diagnostics: diagnostics)
        let report = accumulator.finish(includeSamples: perSample, baseline: baseline)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        FileHandle.standardOutput.write(try encoder.encode(report) + Data([10]))
        if !report.meetsThresholds { exit(1) }
    }
}
