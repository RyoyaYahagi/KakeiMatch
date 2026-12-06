import CryptoKit
import Foundation
import KMReceiptRedactionEvalKit

@main
enum KMReceiptRedactionEval {
    private static let usage = "Usage: km-receipt-redaction-eval IMAGE_DIRECTORY GT.json [--diagnostics] [--per-sample] [--baseline REPORT.json] [--calibrate-ink KNOWN.json] [--only FILE] [--crops-dir DIR]\n"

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
        var known: Data?
        if let flag = arguments.firstIndex(of: "--calibrate-ink") {
            guard arguments.indices.contains(flag + 1) else { throw CocoaError(.fileReadInvalidFileName) }
            known = try Data(contentsOf: URL(fileURLWithPath: arguments[flag + 1]))
            arguments.removeSubrange(flag...(flag + 1))
        }
        var onlyFile: String?
        if let flag = arguments.firstIndex(of: "--only") {
            guard arguments.indices.contains(flag + 1) else { throw CocoaError(.fileReadInvalidFileName) }
            onlyFile = arguments[flag + 1]
            arguments.removeSubrange(flag...(flag + 1))
        }
        var cropsDirectory: URL?
        if let flag = arguments.firstIndex(of: "--crops-dir") {
            guard arguments.indices.contains(flag + 1) else { throw CocoaError(.fileReadInvalidFileName) }
            cropsDirectory = URL(fileURLWithPath: arguments[flag + 1], isDirectory: true)
            arguments.removeSubrange(flag...(flag + 1))
        }
        arguments.removeAll { $0 == "--diagnostics" || $0 == "--per-sample" }
        guard arguments.count == 2 else { throw CocoaError(.fileReadInvalidFileName) }
        let directory = URL(fileURLWithPath: arguments[0], isDirectory: true)
        var samples = try EvalGroundTruth.decode(Data(contentsOf: URL(fileURLWithPath: arguments[1])))
        if let onlyFile {
            samples = try EvalSelection.only(onlyFile, in: samples)
        }
        if let known {
            // Calibration prints its own report and gates nothing; the decision on Δ* is made from it by a person (design §1.5).
            // It reads no crops, so asking for them with it is an error rather than a silent no-op.
            guard cropsDirectory == nil else { throw CocoaError(.fileReadInvalidFileName) }
            let digest = SHA256.hash(data: known).map { String(format: "%02x", $0) }.joined()
            let report = try await EvalRunner.calibrate(directory: directory, samples: samples,
                                                        known: JSONDecoder().decode(EvalKnownRegions.self, from: known),
                                                        knownSHA256: digest)
            try write(report)
            return
        }
        let accumulator = try await EvalRunner.run(directory: directory, samples: samples, diagnostics: diagnostics,
                                                   cropsDirectory: cropsDirectory)
        let report = accumulator.finish(includeSamples: perSample, baseline: baseline)
        try write(report)
        if !report.meetsThresholds { exit(1) }
    }

    private static func write<Value: Encodable>(_ value: Value) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        FileHandle.standardOutput.write(try encoder.encode(value) + Data([10]))
    }
}
