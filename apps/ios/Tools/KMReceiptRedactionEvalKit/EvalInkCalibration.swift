import Foundation

/// A sensitive region named by its sample file and its GT index. Calibration reports carry only these, never coordinates or text.
public struct EvalRegionID: Codable, Hashable, Sendable {
    public let file: String
    public let index: Int

    public init(file: String, index: Int) {
        self.file = file
        self.index = index
    }
}

/// The known sets of A that `--calibrate-ink` reads (design §1.5). The file stays on the Mac, beside the diagnosis it records.
public struct EvalKnownRegions: Codable, Equatable, Sendable {
    /// Regions the diagnosis found to have no ink.
    public let none: [EvalRegionID]
    /// Candidates the diagnosis did not narrow down. They are reported and never used to choose Δ.
    public let unresolved: [EvalRegionID]

    public init(none: [EvalRegionID], unresolved: [EvalRegionID]) {
        self.none = none
        self.unresolved = unresolved
    }
}

/// The sizes of the three sets: `none` and `unresolved` as given, and `ink` as the v1 leaks that are in neither.
public struct EvalKnownCounts: Codable, Equatable, Sendable {
    public let none: Int
    public let unresolved: Int
    public let ink: Int
}

/// What one Δ does to the known sets (design §1.5, step 3).
public struct EvalCalibrationRow: Codable, Equatable, Sendable {
    public let delta: Int
    /// `none` regions that still leak at this Δ and are not capped: the ones that keep this Δ from being chosen.
    public let noneUnsatisfied: [EvalRegionID]
    /// The most uncovered ink among `noneUnsatisfied`; 0 when there are none.
    public let noneUnsatisfiedMaxResidual: Int
    /// `none` regions capped at half their contrast that still leak. They are listed, not used to choose Δ.
    public let noneCappedLeaking: [EvalRegionID]
    /// `ink` regions that are not leaking as `leak_partial` or `leak_unmasked` at this Δ.
    public let inkNotLeaking: [EvalRegionID]
    /// `unresolved` regions that leak at this Δ. Reference only.
    public let unresolvedLeaking: Int
}

/// The calibration output. It is a separate JSON from the scoring report and gates nothing.
public struct EvalCalibrationReport: Codable, Equatable, Sendable {
    /// The SHA-256 of the `KNOWN.json` this run read, recorded before the run so that the set cannot change after seeing the result.
    public let knownSHA256: String
    public let knownCounts: EvalKnownCounts
    public let rows: [EvalCalibrationRow]
    /// Δ*: the least Δ that satisfies every `none` region and keeps every `ink` region leaking. Nil when no Δ does.
    public let selectedDelta: Int?
    /// Why `selectedDelta` is nil: `none_unsatisfied_up_to_64`, or `ink_not_leaking_at_candidate`. Nil when Δ* is chosen.
    public let stopReason: String?
    /// The `ink` regions that block Δ at `ink_not_leaking_at_candidate`.
    public let blockingRegions: [EvalRegionID]
}

/// Why calibration cannot run on the given sets.
public enum EvalCalibrationError: Error, Equatable {
    /// A region in `KNOWN.json` is not a v1 leak of this run (not in the GT, stopped, or covered).
    case unknownRegion(EvalRegionID)
    /// A region appears twice, in `KNOWN.json` or in the run.
    case repeatedRegion(EvalRegionID)
}

/// The calibration of Δ (design §1.5). Δ is raised from 16 to 64 in steps of 4, and the least Δ that satisfies `none` is Δ*.
/// Because the depth never rises with Δ, the uncovered ink of a region never rises either, so the least Δ is well defined.
public enum EvalInkCalibration {
    public static let minDelta = 16
    public static let maxDelta = 64
    public static let step = 4

    public static var deltas: [Int] { Array(stride(from: minDelta, through: maxDelta, by: step)) }

    /// One sensitive region of a run: its ID, whether the masks cover it strictly (v1), and its luminance.
    struct Region: Equatable {
        let id: EvalRegionID
        let strictlyCovered: Bool
        let ink: EvalRegionInk
    }

    static func calibrate(known: EvalKnownRegions, knownSHA256: String, regions: [Region],
                          inkDelta: Int? = nil) throws -> EvalCalibrationReport {
        let targetDeltas: [Int]
        if let inkDelta {
            try EvalInk.validateDelta(inkDelta)
            targetDeltas = [inkDelta]
        } else {
            targetDeltas = deltas
        }
        let ids = regions.map(\.id)
        if Set(ids).count != ids.count {
            let counts = Dictionary(grouping: ids, by: { $0 })
            throw EvalCalibrationError.repeatedRegion(counts.first { $0.value.count > 1 }!.key)
        }
        let leaking = regions.filter { !$0.strictlyCovered }
        let leakByID = Dictionary(uniqueKeysWithValues: leaking.map { ($0.id, $0) })
        let knownIDs = known.none + known.unresolved
        if Set(knownIDs).count != knownIDs.count {
            let counts = Dictionary(grouping: knownIDs, by: { $0 })
            throw EvalCalibrationError.repeatedRegion(counts.first { $0.value.count > 1 }!.key)
        }
        func leak(_ id: EvalRegionID) throws -> Region {
            guard let region = leakByID[id] else { throw EvalCalibrationError.unknownRegion(id) }
            return region
        }
        let none = try known.none.map(leak)
        let unresolved = try known.unresolved.map(leak)
        let knownSet = Set(knownIDs)
        let ink = leaking.filter { !knownSet.contains($0.id) }

        let rows = targetDeltas.map { delta -> EvalCalibrationRow in
            var unsatisfied: [(id: EvalRegionID, residual: Int)] = []
            var cappedLeaking: [EvalRegionID] = []
            for region in none where region.ink.kind(delta).isLeak {
                if region.ink.capped(delta) {
                    cappedLeaking.append(region.id)
                } else {
                    unsatisfied.append((region.id, region.ink.residual(delta)))
                }
            }
            let inkNotLeaking = ink.filter { !isInkLeak($0.ink.kind(delta)) }.map(\.id)
            return EvalCalibrationRow(
                delta: delta,
                noneUnsatisfied: unsatisfied.map(\.id),
                noneUnsatisfiedMaxResidual: unsatisfied.map(\.residual).max() ?? 0,
                noneCappedLeaking: cappedLeaking,
                inkNotLeaking: inkNotLeaking,
                unresolvedLeaking: unresolved.filter { $0.ink.kind(delta).isLeak }.count
            )
        }

        var selected: Int?
        var stopReason: String?
        var blocking: [EvalRegionID] = []
        if let row = rows.first(where: { $0.noneUnsatisfied.isEmpty }) {
            if row.inkNotLeaking.isEmpty {
                selected = row.delta
            } else {
                stopReason = "ink_not_leaking_at_candidate"
                blocking = row.inkNotLeaking
            }
        } else {
            stopReason = "none_unsatisfied_up_to_64"
        }
        return EvalCalibrationReport(
            knownSHA256: knownSHA256,
            knownCounts: EvalKnownCounts(none: none.count, unresolved: unresolved.count, ink: ink.count),
            rows: rows,
            selectedDelta: selected,
            stopReason: stopReason,
            blockingRegions: blocking
        )
    }

    /// Whether a region of `ink` still leaks as the ink measurement sees it. `leak_unverifiable` does not count: it is judged by area.
    private static func isInkLeak(_ kind: EvalRegionKind) -> Bool {
        kind == .leakPartial || kind == .leakUnmasked
    }
}
