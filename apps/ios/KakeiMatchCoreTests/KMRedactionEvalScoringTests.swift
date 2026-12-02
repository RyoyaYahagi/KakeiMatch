import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif
import Testing
@testable import KMReceiptRedactionEvalKit

struct KMRedactionEvalScoringTests {
    private static func samples(_ json: String) throws -> [EvalSample] {
        try EvalGroundTruth.decode(Data(json.utf8))
    }

    private static func rect(_ x: Double, _ y: Double, _ width: Double, _ height: Double) -> CGRect {
        CGRect(x: x, y: y, width: width, height: height)
    }

    private static func sent(masks: [CGRect] = [], text: [String] = [], seconds: Double = 1) -> EvalOutcome {
        EvalOutcome(stop: nil, masks: masks, finalText: text, seconds: seconds)
    }

    private static func stopped(_ reason: EvalStopReason, seconds: Double = 1) -> EvalOutcome {
        EvalOutcome(stop: reason, masks: [], finalText: [], seconds: seconds)
    }

    /// A GT that meets every required kind, so a test can isolate the gate it cares about.
    private static let baseline = #"""
    [{"file": "a.jpg",
      "fields": [{"kind": "total", "text": "1200"}, {"kind": "date", "text": "2026/11/24"},
                 {"kind": "merchant", "text": "Market"}, {"kind": "item", "text": "Apples"}],
      "sensitive": []}]
    """#
    private static let baselineText = ["Market", "2026/11/24", "Apples", "1200"]

    // MARK: Ground truth

    @Test
    func legacyGroundTruthStillDecodes() throws {
        let decoded = try Self.samples(#"""
        [{"file": "a.jpg", "fields": [{"kind": "total", "text": "1200"}],
          "sensitive": [[[0.1, 0.2], [0.3, 0.1]]]}]
        """#)
        let sample = try #require(decoded.first)
        #expect(sample.fields.first?.box == nil)
        #expect(sample.sensitive.first?.sensitiveClass == .unclassified)
        #expect(sample.sensitive.first?.box.rect == Self.rect(0.1, 0.2, 0.3, 0.1))
    }

    @Test
    func classifiedGroundTruthDecodes() throws {
        let decoded = try Self.samples(#"""
        [{"file": "a.jpg",
          "fields": [{"kind": "item_code", "text": "1234567", "box": [[0.1, 0.5], [0.2, 0.05]]},
                     {"kind": "registration_no", "text": "T1234567890123"},
                     {"kind": "price", "text": "498"}, {"kind": "quantity", "text": "2"}],
          "sensitive": [{"box": [[0.1, 0.2], [0.3, 0.1]], "class": "masked_pan"},
                        {"box": [[0.1, 0.3], [0.3, 0.1]], "class": "txn_id"}]}]
        """#)
        let sample = try #require(decoded.first)
        #expect(sample.fields.map(\.kind) == [.itemCode, .registrationNo, .price, .quantity])
        #expect(sample.fields.first?.box?.rect == Self.rect(0.1, 0.5, 0.2, 0.05))
        #expect(sample.sensitive.map(\.sensitiveClass) == [.maskedPan, .txnID])
    }

    @Test(arguments: [
        #"[{"file": "a.jpg", "fields": [{"kind": "rotation", "text": "x"}], "sensitive": []}]"#,
        #"[{"file": "a.jpg", "fields": [], "sensitive": [{"box": [[0, 0], [0.1, 0.1]], "class": "ssn"}]}]"#,
        #"[{"file": "a.jpg", "fields": [{"kind": "total", "text": ""}], "sensitive": []}]"#,
        #"[{"file": "a.jpg", "fields": [], "sensitive": [[[0.9, 0.9], [0.3, 0.3]]]}]"#,
        #"[{"file": "a.jpg", "fields": [{"kind": "total", "text": "1", "box": [[0, 0], [0, 0.1]]}], "sensitive": []}]"#,
        "[]",
    ])
    func rejectsUnusableGroundTruth(_ json: String) {
        #expect(throws: (any Error).self) { try Self.samples(json) }
    }

    // MARK: Retention

    @Test
    func boxedFieldIsJudgedByTheShareOfItsAreaTheMasksCover() throws {
        let decoded = try Self.samples(#"""
        [{"file": "a.jpg", "sensitive": [], "fields": [
          {"kind": "item_code", "text": "x", "box": [[0.0, 0.0], [0.5, 0.1]]},
          {"kind": "item_code", "text": "x", "box": [[0.0, 0.2], [0.5, 0.1]]},
          {"kind": "item_code", "text": "x", "box": [[0.0, 0.4], [0.5, 0.1]]}]}]
        """#)
        var accumulator = EvalAccumulator()
        // First box untouched, second box 5% covered (kept), third box 50% covered (lost). No text is needed for boxed fields.
        accumulator.add(decoded[0], Self.sent(masks: [Self.rect(0.0, 0.2, 0.025, 0.1), Self.rect(0.0, 0.4, 0.25, 0.1)]))
        let score = try #require(accumulator.finish().retention["item_code"])
        #expect(score == EvalScore(total: 3, retained: 2, ranged: 3))
    }

    @Test
    func overlappingMasksAreNotCountedTwice() throws {
        let decoded = try Self.samples(#"""
        [{"file": "a.jpg", "sensitive": [], "fields": [{"kind": "price", "text": "x", "box": [[0, 0], [1, 0.1]]}]}]
        """#)
        var accumulator = EvalAccumulator()
        // Two masks of 6% each overlap completely: 6% covered is under the 10% bar, 12% would not be.
        accumulator.add(decoded[0], Self.sent(masks: [Self.rect(0, 0, 0.06, 0.1), Self.rect(0, 0, 0.06, 0.1)]))
        #expect(accumulator.finish().retention["price"]?.retained == 1)
    }

    @Test
    func unboxedFieldKeepsTheTextRule() throws {
        let decoded = try Self.samples(Self.baseline)
        var accumulator = EvalAccumulator()
        accumulator.add(decoded[0], Self.sent(text: ["ＭＡＲＫＥＴ", "2026/11/24", "Total  1200"]))
        let report = accumulator.finish()
        #expect(report.retention["merchant"] == EvalScore(total: 1, retained: 1, ranged: 0))
        #expect(report.retention["total"] == EvalScore(total: 1, retained: 1, ranged: 0))
        #expect(report.retention["item"] == EvalScore(total: 1, retained: 0, ranged: 0))
    }

    @Test
    func stoppedSampleRetainsNothing() throws {
        let decoded = try Self.samples(#"""
        [{"file": "a.jpg", "sensitive": [], "fields": [
          {"kind": "total", "text": "1200"}, {"kind": "price", "text": "1", "box": [[0, 0], [0.1, 0.1]]}]}]
        """#)
        var accumulator = EvalAccumulator()
        accumulator.add(decoded[0], Self.stopped(.verificationFailed))
        let report = accumulator.finish()
        #expect(report.retention["total"]?.retained == 0)
        #expect(report.retention["price"]?.retained == 0)
    }

    // MARK: Leaks, stops, diagnostics

    @Test
    func leaksAreCountedPerClassAndStoppingIsSafe() throws {
        let decoded = try Self.samples(#"""
        [{"file": "a.jpg", "fields": [], "sensitive": [
          {"box": [[0.1, 0.1], [0.4, 0.1]], "class": "pan"},
          {"box": [[0.1, 0.5], [0.4, 0.1]], "class": "phone"},
          {"box": [[0.1, 0.8], [0.4, 0.1]], "class": "phone"}]},
         {"file": "b.jpg", "fields": [], "sensitive": [{"box": [[0.1, 0.1], [0.4, 0.1]], "class": "pan"}]}]
        """#)
        var accumulator = EvalAccumulator()
        // The pan is covered by two overlapping masks, one phone is covered and one is not; the second sample stops.
        accumulator.add(decoded[0], Self.sent(masks: [Self.rect(0.05, 0.05, 0.25, 0.2), Self.rect(0.25, 0.05, 0.3, 0.2),
                                                      Self.rect(0.05, 0.45, 0.5, 0.2)]))
        accumulator.add(decoded[1], Self.stopped(.verificationFailed))
        let report = accumulator.finish()
        #expect(report.leaks == 1)
        #expect(report.leaksByClass["pan"] == EvalLeakScore(total: 2, leaked: 0))
        #expect(report.leaksByClass["phone"] == EvalLeakScore(total: 2, leaked: 1))
        #expect(report.gates["leaks"] == false)
    }

    @Test
    func stopRateAndReasonsAreReported() throws {
        let decoded = try Self.samples(Self.baseline)
        var accumulator = EvalAccumulator()
        for outcome in [Self.sent(), Self.sent(), Self.stopped(.inputRejected), Self.stopped(.unreadable), Self.stopped(.unreadable)] {
            accumulator.add(decoded[0], outcome)
        }
        let report = accumulator.finish()
        #expect(report.stopped == 3)
        #expect(report.stopRate == 0.6)
        #expect(report.stopReasons == ["input_rejected": 1, "unreadable": 2])
    }

    @Test(arguments: [(1, true), (2, true), (3, false)])
    func stopRateGateAllowsTwoPercent(stops: Int, passes: Bool) throws {
        let decoded = try Self.samples(Self.baseline)
        var accumulator = EvalAccumulator()
        for index in 0..<100 {
            accumulator.add(decoded[0], index < stops ? Self.stopped(.verificationFailed) : Self.sent(text: Self.baselineText))
        }
        #expect(accumulator.finish().gates["stopRate"] == passes)
    }

    @Test
    func maskAreaRatioUsesTheUnionAndSkipsStoppedSamples() throws {
        let decoded = try Self.samples(Self.baseline)
        var accumulator = EvalAccumulator()
        accumulator.add(decoded[0], Self.sent(masks: [Self.rect(0, 0, 0.5, 0.5), Self.rect(0.25, 0, 0.5, 0.5)]))
        accumulator.add(decoded[0], Self.sent())
        accumulator.add(decoded[0], Self.stopped(.inputRejected))
        let distribution = try #require(accumulator.finish().maskAreaRatio)
        #expect(distribution.max == 0.375)
        #expect(distribution.mean == 0.1875)
        #expect(distribution.p50 == 0)
    }

    @Test
    func confidenceHistogramAppearsOnlyWithDiagnostics() throws {
        let decoded = try Self.samples(Self.baseline)
        var accumulator = EvalAccumulator()
        accumulator.add(decoded[0], Self.sent())
        #expect(accumulator.finish().ocrConfidence == nil)
        accumulator.add(decoded[0], EvalOutcome(stop: nil, masks: [], finalText: [], seconds: 1,
                                                ocrConfidences: [0.05, 0.59, 0.6, 0.95, 1.0]))
        let summary = try #require(accumulator.finish().ocrConfidence)
        #expect(summary.lines == 5)
        #expect(summary.below06 == 2)
        #expect(summary.histogram == [1, 0, 0, 0, 0, 1, 1, 0, 0, 2])
    }

    @Test
    func acceptedPassDistributionAndDetailedStopReasonsAreReported() throws {
        let decoded = try Self.samples(Self.baseline)
        var accumulator = EvalAccumulator()
        accumulator.add(decoded[0], Self.sent())
        #expect(accumulator.finish().acceptedPassDistribution == nil)

        accumulator.add(decoded[0], EvalOutcome(stop: nil, masks: [], finalText: [], seconds: 1, acceptedPass: 0))
        accumulator.add(decoded[0], EvalOutcome(stop: nil, masks: [], finalText: [], seconds: 1, acceptedPass: 1))
        accumulator.add(decoded[0], EvalOutcome(stop: nil, masks: [], finalText: [], seconds: 1, acceptedPass: 1))
        accumulator.add(decoded[0], Self.stopped(.residualSensitive))
        accumulator.add(decoded[0], Self.stopped(.pixelGateFailed))
        accumulator.add(decoded[0], Self.stopped(.oversize))
        let report = accumulator.finish()
        #expect(report.acceptedPassDistribution == ["0": 1, "1": 2])
        #expect(report.stopReasons == ["oversize": 1, "pixel_gate_failed": 1, "residual_sensitive": 1])
    }

    // MARK: Gates

    @Test
    func requiredKindsStillGateAndNewKindsGateOnlyWhenPresent() throws {
        let decoded = try Self.samples(Self.baseline)
        var accumulator = EvalAccumulator()
        accumulator.add(decoded[0], Self.sent(text: Self.baselineText))
        let report = accumulator.finish()
        #expect(report.meetsThresholds)
        #expect(report.failedGates.isEmpty)
        #expect(report.gates["retention.price"] == nil)

        let missing = try Self.samples(#"[{"file": "a.jpg", "fields": [{"kind": "total", "text": "1"}], "sensitive": []}]"#)
        var partial = EvalAccumulator()
        partial.add(missing[0], Self.sent(text: ["1"]))
        #expect(partial.finish().failedGates == ["retention.date", "retention.item", "retention.merchant"])
    }

    @Test
    func newKindsHaveTheirOwnThresholds() throws {
        let decoded = try Self.samples(#"""
        [{"file": "a.jpg", "sensitive": [], "fields": [
          {"kind": "total", "text": "1"}, {"kind": "date", "text": "2"}, {"kind": "merchant", "text": "3"}, {"kind": "item", "text": "4"},
          {"kind": "registration_no", "text": "T1234567890123", "box": [[0, 0], [0.1, 0.1]]}]}]
        """#)
        var accumulator = EvalAccumulator()
        accumulator.add(decoded[0], Self.sent(masks: [Self.rect(0, 0, 0.1, 0.1)], text: ["1", "2", "3", "4"]))
        let report = accumulator.finish()
        #expect(report.failedGates == ["retention.registration_no"])
        #expect(!report.meetsThresholds)
    }

    @Test
    func p95IsTheNearestRank() throws {
        let decoded = try Self.samples(Self.baseline)
        var accumulator = EvalAccumulator()
        for index in 1...20 { accumulator.add(decoded[0], Self.sent(text: Self.baselineText, seconds: Double(index))) }
        let report = accumulator.finish()
        #expect(report.p95Seconds == 19)
        #expect(report.gates["p95Seconds"] == false)
    }

    // MARK: Output

    @Test
    func reportCarriesNoTextAndPerSampleIsOptIn() throws {
        let decoded = try Self.samples(#"""
        [{"file": "secret-name.jpg", "fields": [{"kind": "total", "text": "SECRETTOTAL"}], "sensitive": []}]
        """#)
        var accumulator = EvalAccumulator()
        accumulator.add(decoded[0], Self.sent(text: ["SECRETTOTAL"]))
        let encoder = JSONEncoder()
        let plain = try #require(String(data: try encoder.encode(accumulator.finish()), encoding: .utf8))
        #expect(!plain.contains("SECRETTOTAL"))
        #expect(!plain.contains("secret-name.jpg"))
        let detailed = try #require(String(data: try encoder.encode(accumulator.finish(includeSamples: true)), encoding: .utf8))
        #expect(detailed.contains("secret-name.jpg"))
        #expect(!detailed.contains("SECRETTOTAL"))
    }

    @Test
    func legacyReportKeysSurvive() throws {
        let decoded = try Self.samples(Self.baseline)
        var accumulator = EvalAccumulator()
        accumulator.add(decoded[0], Self.sent(text: Self.baselineText))
        let object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(accumulator.finish())) as? [String: Any])
        for key in ["samples", "stopped", "leaks", "p95Seconds", "retention", "meetsThresholds"] {
            #expect(object[key] != nil, "missing \(key)")
        }
        let retention = try #require(object["retention"] as? [String: Any])
        let total = try #require(retention["total"] as? [String: Any])
        #expect(total["total"] as? Int == 1)
        #expect(total["retained"] as? Int == 1)
    }
}
