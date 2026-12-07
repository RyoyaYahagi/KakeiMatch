import Foundation

/// What `--only` keeps: the GT entries of one file, so a single sample can be evaluated on its own.
public enum EvalSelection {
    /// Throws when the set has no such file. An empty run would look like a pass, so a name outside the set is an error.
    public static func only(_ file: String, in samples: [EvalSample]) throws -> [EvalSample] {
        let selected = samples.filter { $0.file == file }
        guard !selected.isEmpty else { throw EvalSelectionError.notInGroundTruth(file) }
        return selected
    }
}

/// The file named for `--only` is not in the ground truth.
public enum EvalSelectionError: Error, Equatable {
    case notInGroundTruth(String)
}
