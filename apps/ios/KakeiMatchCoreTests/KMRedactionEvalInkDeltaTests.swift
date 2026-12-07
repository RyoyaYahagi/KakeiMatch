import CoreGraphics
import Foundation
import Testing
@testable import KMReceiptRedactionEvalKit

/// `--ink-delta` overrides Δ (within 16...64) for evaluation scoring and calibration while keeping 36 as the default.
struct KMRedactionEvalInkDeltaTests {
    /// Builds a 20x10 luminance image where paper=230, darkest ink=100 (contrast=130, so depth is uncapped up to 65),
    /// and the unmasked right half holds 10 pixels at luminance 185 (depth 45 below paper).
    /// That leaves uncovered ink at Δ=36 (threshold 194) and none at Δ=60 (threshold 170).
    private static func borderContrastImage() throws -> EvalLuminance {
        let width = 20
        let height = 10
        var values = [UInt8](repeating: 230, count: width * height)
        for y in 0..<2 {
            for x in 0..<10 {
                values[y * width + x] = 100
            }
        }
        for x in 10..<20 {
            values[0 * width + x] = 185
        }
        return try #require(EvalLuminance(width: width, height: height, values: values))
    }

    private static func calibrationRegion(_ file: String, _ index: Int, strict: Bool,
                                          _ levels: [(level: Int, count: Int, uncovered: Bool)]) -> EvalInkCalibration.Region {
        var counts = [Int](repeating: 0, count: 256)
        var uncovered = [Int](repeating: 0, count: 256)
        var masked = false
        for entry in levels {
            counts[entry.level] += entry.count
            if entry.uncovered {
                uncovered[entry.level] += entry.count
            } else {
                masked = true
            }
        }
        return EvalInkCalibration.Region(
            id: EvalRegionID(file: file, index: index),
            strictlyCovered: strict,
            ink: EvalRegionInk(counts: counts, uncovered: uncovered, masked: masked)
        )
    }

    @Test
    func omittedInkDeltaDefaultsTo36() throws {
        let options = try EvalCLIOptions.parse(["images", "gt.json"])
        #expect(options.requestedInkDelta == nil)
        #expect(options.inkDelta == 36)

        let report = EvalAccumulator().finish()
        let object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(report)) as? [String: Any])
        let parameters = try #require(object["inkParameters"] as? [String: Any])
        #expect(parameters["delta"] as? Int == 36)
    }

    @Test
    func explicitInkDeltaIsParsedAndReflectedInReportJSON() throws {
        for delta in [16, 36, 48, 60, 64] {
            let options = try EvalCLIOptions.parse(["images", "gt.json", "--ink-delta", String(delta)])
            #expect(options.requestedInkDelta == delta)
            #expect(options.inkDelta == delta)

            let report = EvalAccumulator(inkDelta: options.inkDelta).finish()
            #expect(report.inkParameters.delta == delta)
            let object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(report)) as? [String: Any])
            let parameters = try #require(object["inkParameters"] as? [String: Any])
            #expect(parameters["delta"] as? Int == delta)
            #expect(parameters["minDepth"] as? Int == 16)
            #expect(parameters["depthShare"] as? Double == 0.5)
            #expect(parameters["paperPercentile"] as? Double == 0.9)
            #expect(parameters["inkPercentile"] as? Double == 0.05)
            #expect(parameters["minPixels"] as? Int == 3)
        }
    }

    @Test
    func outOfRangeAndMalformedInkDeltaAreRejected() {
        for outOfRange in [-1, 0, 15, 65, 100] {
            #expect(throws: EvalInkDeltaError.outOfRange(outOfRange)) {
                try EvalCLIOptions.parse(["images", "gt.json", "--ink-delta", String(outOfRange)])
            }
            #expect(throws: EvalInkDeltaError.outOfRange(outOfRange)) {
                try EvalInk.validateDelta(outOfRange)
            }
        }
        for invalid in ["abc", "36.5", ""] {
            #expect(throws: EvalInkDeltaError.invalidValue(invalid)) {
                try EvalCLIOptions.parse(["images", "gt.json", "--ink-delta", invalid])
            }
        }
        #expect(throws: EvalInkDeltaError.missingValue) {
            try EvalCLIOptions.parse(["images", "gt.json", "--ink-delta"])
        }
        #expect(throws: (any Error).self) {
            try EvalCLIOptions.parse(["images", "gt.json", "--ink-delta", "36", "--ink-delta", "60"])
        }
    }

    @Test
    func inkDeltaAffectsLeakJudgmentInAccumulator() throws {
        let luminance = try Self.borderContrastImage()
        let gt = #"""
        [{"file": "a.jpg", "fields": [], "sensitive": [{"box": [[0, 0], [1, 1]], "class": "pan"}]}]
        """#
        let sample = try #require(try EvalGroundTruth.decode(Data(gt.utf8)).first)
        let outcome = EvalOutcome(
            stop: nil,
            masks: [CGRect(x: 0, y: 0, width: 0.5, height: 1)],
            finalText: [],
            seconds: 0.1,
            luminance: luminance
        )

        var strictAccumulator = EvalAccumulator(inkDelta: 36)
        strictAccumulator.add(sample, outcome)
        let strictReport = strictAccumulator.finish()
        #expect(strictReport.inkParameters.delta == 36)
        #expect(strictReport.leaks == 1)

        var relaxedAccumulator = EvalAccumulator(inkDelta: 60)
        relaxedAccumulator.add(sample, outcome)
        let relaxedReport = relaxedAccumulator.finish()
        #expect(relaxedReport.inkParameters.delta == 60)
        #expect(relaxedReport.leaks == 0)
    }

    @Test
    func baselineRequiresMatchingInkDelta() throws {
        let report48 = EvalAccumulator(inkDelta: 48).finish(includeSamples: true)
        let encoded = try JSONEncoder().encode(report48)

        _ = try EvalBaseline.decode(encoded, inkDelta: 48)
        #expect(throws: (any Error).self) { try EvalBaseline.decode(encoded) }
        #expect(throws: (any Error).self) { try EvalBaseline.decode(encoded, inkDelta: 60) }
    }

    @Test
    func calibrateInkSupportsInkDeltaOptionAndRejectsOutOfRange() throws {
        let parsed = try EvalCLIOptions.parse(["images", "gt.json", "--calibrate-ink", "known.json", "--ink-delta", "36"])
        #expect(parsed.calibrateInkPath == "known.json")
        #expect(parsed.requestedInkDelta == 36)
        #expect(throws: EvalInkDeltaError.outOfRange(65)) {
            try EvalCLIOptions.parse(["images", "gt.json", "--calibrate-ink", "known.json", "--ink-delta", "65"])
        }

        let none = Self.calibrationRegion("a.jpg", 0, strict: false, [(230, 800, false), (100, 100, false), (185, 10, true)])
        let ink = Self.calibrationRegion("a.jpg", 1, strict: false, [(230, 800, false), (100, 100, true)])
        let known = EvalKnownRegions(none: [none.id], unresolved: [])

        let single36 = try EvalInkCalibration.calibrate(known: known, knownSHA256: "abc", regions: [none, ink], inkDelta: 36)
        #expect(single36.rows.map(\.delta) == [36])
        #expect(single36.selectedDelta == nil)
        #expect(single36.rows.first?.noneUnsatisfied == [none.id])

        let single60 = try EvalInkCalibration.calibrate(known: known, knownSHA256: "abc", regions: [none, ink], inkDelta: 60)
        #expect(single60.rows.map(\.delta) == [60])
        #expect(single60.selectedDelta == 60)
        #expect(single60.rows.first?.noneUnsatisfied.isEmpty == true)

        let sweep = try EvalInkCalibration.calibrate(known: known, knownSHA256: "abc", regions: [none, ink])
        #expect(sweep.rows.count == 13)

        #expect(throws: EvalInkDeltaError.outOfRange(15)) {
            try EvalInkCalibration.calibrate(known: known, knownSHA256: "abc", regions: [none, ink], inkDelta: 15)
        }
    }
}
