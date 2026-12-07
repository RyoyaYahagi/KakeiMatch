import CryptoKit
import Foundation
import KMReceiptRedactionEvalKit

@main
enum KMReceiptRedactionEval {
    private static let usage = "Usage: km-receipt-redaction-eval IMAGE_DIRECTORY GT.json [--diagnostics] [--per-sample] [--baseline REPORT.json] [--calibrate-ink KNOWN.json] [--only FILE] [--crops-dir DIR] [--ink-delta DELTA]\n"

    static func main() async {
        do {
            try await run()
        } catch {
            FileHandle.standardError.write(Data(("Evaluation failed. " + usage).utf8))
            exit(2)
        }
    }

    private static func run() async throws {
        let options = try EvalCLIOptions.parse(Array(CommandLine.arguments.dropFirst()))
        let baseline = try options.baselinePath.map {
            try EvalBaseline.decode(Data(contentsOf: URL(fileURLWithPath: $0)), inkDelta: options.inkDelta)
        }
        let known = try options.calibrateInkPath.map {
            try Data(contentsOf: URL(fileURLWithPath: $0))
        }
        let cropsDirectory = options.cropsDirectoryPath.map {
            URL(fileURLWithPath: $0, isDirectory: true)
        }
        let directory = URL(fileURLWithPath: options.imageDirectory, isDirectory: true)
        var samples = try EvalGroundTruth.decode(Data(contentsOf: URL(fileURLWithPath: options.groundTruthPath)))
        if let onlyFile = options.onlyFile {
            samples = try EvalSelection.only(onlyFile, in: samples)
        }
        if let known {
            // Calibration prints its own report and gates nothing; the decision on Δ* is made from it by a person (design §1.5).
            // It reads no crops, so asking for them with it is an error rather than a silent no-op.
            guard cropsDirectory == nil else { throw CocoaError(.fileReadInvalidFileName) }
            let digest = SHA256.hash(data: known).map { String(format: "%02x", $0) }.joined()
            let report = try await EvalRunner.calibrate(directory: directory, samples: samples,
                                                        known: JSONDecoder().decode(EvalKnownRegions.self, from: known),
                                                        knownSHA256: digest,
                                                        inkDelta: options.requestedInkDelta)
            try write(report)
            return
        }
        let accumulator = try await EvalRunner.run(directory: directory, samples: samples, diagnostics: options.diagnostics,
                                                   cropsDirectory: cropsDirectory, inkDelta: options.inkDelta)
        let report = accumulator.finish(includeSamples: options.perSample, baseline: baseline)
        try write(report)
        if !report.meetsThresholds { exit(1) }
    }

    private static func write<Value: Encodable>(_ value: Value) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        FileHandle.standardOutput.write(try encoder.encode(value) + Data([10]))
    }
}
