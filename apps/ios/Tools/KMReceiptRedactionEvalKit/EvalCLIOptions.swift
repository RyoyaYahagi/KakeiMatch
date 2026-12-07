import Foundation

/// Parsed command-line arguments for `km-receipt-redaction-eval`.
public struct EvalCLIOptions: Equatable, Sendable {
    public let imageDirectory: String
    public let groundTruthPath: String
    public let diagnostics: Bool
    public let perSample: Bool
    public let baselinePath: String?
    public let calibrateInkPath: String?
    public let onlyFile: String?
    public let cropsDirectoryPath: String?
    /// Explicit `--ink-delta` supplied on the command line; `nil` when omitted.
    public let requestedInkDelta: Int?

    /// Effective Δ for evaluation scoring: `requestedInkDelta ?? EvalInk.delta` (36).
    public var inkDelta: Int { requestedInkDelta ?? EvalInk.delta }

    public static func parse(_ rawArguments: [String]) throws -> EvalCLIOptions {
        var arguments = rawArguments
        let diagnostics = arguments.contains("--diagnostics")
        let perSample = arguments.contains("--per-sample")

        func takeValue(for flag: String) throws -> String? {
            guard let index = arguments.firstIndex(of: flag) else { return nil }
            guard arguments.indices.contains(index + 1) else {
                if flag == "--ink-delta" { throw EvalInkDeltaError.missingValue }
                throw CocoaError(.fileReadInvalidFileName)
            }
            let value = arguments[index + 1]
            arguments.removeSubrange(index...(index + 1))
            return value
        }

        let baselinePath = try takeValue(for: "--baseline")
        let calibrateInkPath = try takeValue(for: "--calibrate-ink")
        let onlyFile = try takeValue(for: "--only")
        let cropsDirectoryPath = try takeValue(for: "--crops-dir")
        let requestedInkDelta: Int?
        if let rawDelta = try takeValue(for: "--ink-delta") {
            requestedInkDelta = try EvalInk.parseDelta(rawDelta)
        } else {
            requestedInkDelta = nil
        }

        arguments.removeAll { $0 == "--diagnostics" || $0 == "--per-sample" }
        guard arguments.count == 2 else { throw CocoaError(.fileReadInvalidFileName) }
        return EvalCLIOptions(
            imageDirectory: arguments[0],
            groundTruthPath: arguments[1],
            diagnostics: diagnostics,
            perSample: perSample,
            baselinePath: baselinePath,
            calibrateInkPath: calibrateInkPath,
            onlyFile: onlyFile,
            cropsDirectoryPath: cropsDirectoryPath,
            requestedInkDelta: requestedInkDelta
        )
    }
}
