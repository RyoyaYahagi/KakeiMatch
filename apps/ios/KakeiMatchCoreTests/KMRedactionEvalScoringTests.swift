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

    /// The ink constants of the current definition, as a report carries them.
    private static let inkParametersJSON = #"{"delta": 36, "minDepth": 16, "depthShare": 0.5, "paperPercentile": 0.9, "inkPercentile": 0.05, "minPixels": 3}"#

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
          {"box": [[0.1, 0.5], [0.4, 0.1]], "class": "postal"},
          {"box": [[0.1, 0.8], [0.4, 0.1]], "class": "postal"}]},
         {"file": "b.jpg", "fields": [], "sensitive": [{"box": [[0.1, 0.1], [0.4, 0.1]], "class": "pan"}]}]
        """#)
        var accumulator = EvalAccumulator()
        // The pan is covered by two overlapping masks, one postal code is covered and one is not; the second sample stops.
        accumulator.add(decoded[0], Self.sent(masks: [Self.rect(0.05, 0.05, 0.25, 0.2), Self.rect(0.25, 0.05, 0.3, 0.2),
                                                      Self.rect(0.05, 0.45, 0.5, 0.2)]))
        accumulator.add(decoded[1], Self.stopped(.verificationFailed))
        let report = accumulator.finish()
        #expect(report.leaks == 1)
        #expect(report.leaksByClass["pan"] == EvalLeakScore(total: 2, leaked: 0))
        #expect(report.leaksByClass["postal"] == EvalLeakScore(total: 2, leaked: 1))
        #expect(report.gates["leaks"] == false)
    }

    /// Phone numbers are not masked (the owner's decision on 2026-12-10: a store's number is public), so a phone region in
    /// the GT is neither a leak nor a new leak, and the gate does not read it.
    @Test
    func phoneRegionsAreNotCountedAsLeaks() throws {
        let baseline = try EvalBaseline.decode(Data(#"""
        {"inkParameters": \#(Self.inkParametersJSON), "perSample": [{"file": "a.jpg", "regions": [
          {"index": 0, "sensitiveClass": "pan", "kind": "covered"}]}]}
        """#.utf8))
        let sample = try Self.sample(sensitive: [(Self.box(10, 20, 50, 40), "pan"), (Self.box(60, 20, 100, 40), "phone")])
        var accumulator = EvalAccumulator()
        accumulator.add(sample, Self.judged([Self.box(10, 20, 50, 40)], nil))
        let result = accumulator.finish(includeSamples: true, baseline: baseline)
        #expect(result.leaks == 0)
        #expect(result.leaksStrict == 0)
        #expect(result.leaksByClass["phone"] == nil)
        #expect(result.leakKindsByClass["phone"] == nil)
        #expect(result.newLeaks == 0)
        #expect(result.gates["leaks"] == true)
        #expect(result.perSample?.first?.leakedClasses == [])
        #expect(result.perSample?.first?.regions.map(\.index) == [0])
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

    @Test
    func maskRuleCountsAppearOnlyWithDiagnosticsAndCountMasksPerRule() throws {
        let decoded = try Self.samples(Self.baseline)
        var accumulator = EvalAccumulator()
        accumulator.add(decoded[0], Self.sent())
        #expect(accumulator.finish().maskRuleCounts == nil)

        // A mask whose set holds two rules adds one to each rule.
        accumulator.add(decoded[0], EvalOutcome(stop: nil, masks: [], finalText: [], seconds: 1,
                                                maskRules: [["email"], ["email", "url"]]))
        accumulator.add(decoded[0], EvalOutcome(stop: .residualSensitive, masks: [], finalText: [], seconds: 1,
                                                maskRules: [["digits_ge12"]]))
        #expect(accumulator.finish().maskRuleCounts == ["email": 2, "url": 1, "digits_ge12": 1])
    }

    /// A rectangle of the 128 by 128 test image, from the top left: columns `x0..<x1` and rows `y0..<y1`. Every edge is a
    /// multiple of 1/128, so the values are exact in binary and `.integral` does not move an edge.
    private static func px(_ x0: Int, _ y0: Int, _ x1: Int, _ y1: Int) -> CGRect {
        CGRect(x: Double(x0) / 128, y: Double(128 - y1) / 128, width: Double(x1 - x0) / 128, height: Double(y1 - y0) / 128)
    }

    /// Paper at 240 with ink at 40 in the given pixel rectangles (`x0, y0, x1, y1`, from the top left).
    private static func scene(ink: [(Int, Int, Int, Int)]) -> EvalLuminance {
        var values = [UInt8](repeating: 240, count: 128 * 128)
        for (x0, y0, x1, y1) in ink {
            for y in y0..<y1 {
                for x in x0..<x1 { values[y * 128 + x] = 40 }
            }
        }
        return EvalLuminance(width: 128, height: 128, values: values)!
    }

    /// Two date boxes and an item box with ink in one band each, a total box with no ink, and seven masks:
    /// A covers 144 ink pixels of the first date; B covers ink of both dates and of the item; C covers 2 ink pixels of the item
    /// (too few); D covers both date boxes (counted once for `date`); E covers no box; F covers paper only; G covers the
    /// total box, which has no ink the measurement can see.
    private static func overlapScene() -> (masks: [CGRect], rules: [Set<String>], fields: [(kind: String, box: CGRect)], luminance: EvalLuminance) {
        let luminance = scene(ink: [(16, 16, 64, 22), (72, 16, 120, 22), (16, 64, 64, 70)])
        let fields: [(kind: String, box: CGRect)] = [
            (kind: "date", box: px(16, 16, 64, 40)), (kind: "date", box: px(72, 16, 120, 40)),
            (kind: "item", box: px(16, 64, 64, 88)), (kind: "total", box: px(96, 96, 120, 120)),
        ]
        let masks = [
            px(16, 16, 40, 22), px(56, 12, 80, 68), px(16, 64, 18, 65), px(16, 12, 120, 24),
            px(0, 100, 20, 120), px(24, 28, 40, 34), px(96, 96, 120, 120),
        ]
        let rules: [Set<String>] = [["digits_ge12"], ["email", "url"], ["digits_ge12"], ["digits_ge12"],
                                    ["phone"], ["label_inline"], ["barcode"]]
        return (masks, rules, fields, luminance)
    }

    /// The same boxes as `overlapScene`, as a GT entry.
    private static func overlapSamples() throws -> [EvalSample] {
        let boxes: [(kind: String, box: CGRect)] = overlapScene().fields
        let fields = boxes.map { #"{"kind": "\#($0.kind)", "text": "x", "box": \#(boxJSON($0.box))}"# }
        return try samples(#"[{"file": "a.jpg", "fields": [\#(fields.joined(separator: ", "))], "sensitive": []}]"#)
    }

    /// A rectangle as the GT's JSON form `[[x, y], [width, height]]`.
    private static func boxJSON(_ rect: CGRect) -> String {
        "[[\(rect.minX), \(rect.minY)], [\(rect.width), \(rect.height)]]"
    }

    @Test
    func ruleFieldCountsCountEachMaskOncePerKindWhenItCoversEnoughInk() {
        let scene = Self.overlapScene()
        let counts = EvalRuleFieldOverlap.counts(masks: scene.masks, rules: scene.rules, fields: scene.fields, luminance: scene.luminance)
        #expect(counts == ["digits_ge12": ["date": 2], "email": ["date": 1, "item": 1], "url": ["date": 1, "item": 1]])
    }

    /// A stopped sample counts too: its last rendered masks are what the report has, as for `maskRuleCounts`.
    /// Each (rule, kind) count stays at most the rule's mask count.
    @Test
    func ruleFieldCountsIncludeStoppedSamplesAndStayWithinRuleCounts() throws {
        let decoded = try Self.overlapSamples()
        let scene = Self.overlapScene()
        var accumulator = EvalAccumulator()
        accumulator.add(decoded[0], EvalOutcome(stop: nil, masks: scene.masks, finalText: [], seconds: 1, luminance: scene.luminance,
                                                maskRules: scene.rules, renderedMasks: scene.masks))
        accumulator.add(decoded[0], EvalOutcome(stop: .residualSensitive, masks: [], finalText: [], seconds: 1, luminance: scene.luminance,
                                                maskRules: [["email", "url"]], renderedMasks: [Self.px(56, 12, 80, 68)]))
        let report = accumulator.finish()
        #expect(report.maskRuleFieldCounts == ["digits_ge12": ["date": 2],
                                               "email": ["date": 2, "item": 2],
                                               "url": ["date": 2, "item": 2]])
        for (rule, kinds) in report.maskRuleFieldCounts ?? [:] {
            for (_, count) in kinds { #expect(count <= (report.maskRuleCounts?[rule] ?? 0)) }
        }
    }

    /// Without diagnostics the report has no field counts, and with them it has the key even when nothing overlaps.
    @Test
    func ruleFieldCountsAppearOnlyWithDiagnostics() throws {
        let decoded = try Self.overlapSamples()
        let scene = Self.overlapScene()
        var accumulator = EvalAccumulator()
        accumulator.add(decoded[0], Self.sent(masks: scene.masks))
        #expect(accumulator.finish().maskRuleFieldCounts == nil)

        accumulator.add(decoded[0], EvalOutcome(stop: nil, masks: [], finalText: [], seconds: 1, luminance: scene.luminance,
                                                maskRules: [["phone"]], renderedMasks: [Self.px(0, 100, 20, 120)]))
        #expect(accumulator.finish().maskRuleFieldCounts == [:])
    }

    /// The report names rules and counts only: the recognized text of a sample never reaches it.
    @Test
    func reportNeverCarriesRecognizedText() throws {
        let decoded = try Self.samples(Self.baseline)
        var accumulator = EvalAccumulator()
        accumulator.add(decoded[0], EvalOutcome(stop: nil, masks: [Self.rect(0, 0, 0.5, 0.5)], finalText: ["MARKER-998877"],
                                                seconds: 1, maskRules: [["label_inline"]]))
        let report = accumulator.finish(includeSamples: true)
        let json = String(decoding: try JSONEncoder().encode(report), as: UTF8.self)
        #expect(!json.contains("MARKER"))
        #expect(!json.contains("998877"))
        #expect(json.contains("\"label_inline\""))
        #expect(report.perSample?.first?.maskRuleCounts == ["label_inline": 1])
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

    // MARK: Ink (v2): leaks, retention, item codes, self-check, baseline, properties

    /// A 128-pixel square: each pixel edge is an exact fraction of the unit square, so the expected numbers are exact.
    private static let side = 128
    private static let paper: UInt8 = 230

    /// A rectangle in pixel coordinates (top-left origin, `x1` and `y1` exclusive), as the normalized box the GT uses.
    private static func box(_ x0: Int, _ y0: Int, _ x1: Int, _ y1: Int) -> CGRect {
        let size = Double(side)
        return CGRect(x: Double(x0) / size, y: Double(side - y1) / size,
                      width: Double(x1 - x0) / size, height: Double(y1 - y0) / size)
    }

    /// Ink painted over the paper: each stroke is (x0, y0, x1, y1, level) in pixels.
    private static func image(_ strokes: [(x0: Int, y0: Int, x1: Int, y1: Int, level: UInt8)] = []) -> EvalLuminance {
        var values = [UInt8](repeating: paper, count: side * side)
        for stroke in strokes {
            for y in stroke.y0..<stroke.y1 {
                for x in stroke.x0..<stroke.x1 { values[y * side + x] = stroke.level }
            }
        }
        return EvalLuminance(width: side, height: side, values: values)!
    }

    private static func ink(_ x0: Int, _ y0: Int, _ x1: Int, _ y1: Int, level: UInt8 = 40) -> (x0: Int, y0: Int, x1: Int, y1: Int, level: UInt8) {
        (x0, y0, x1, y1, level)
    }

    private static func json(_ box: CGRect) -> String {
        "[[\(box.minX), \(box.minY)], [\(box.width), \(box.height)]]"
    }

    /// A one-image GT with the given sensitive regions and fields (field text is plain ASCII or Japanese, never escaped).
    private static func sample(sensitive: [(box: CGRect, cls: String)] = [],
                               fields: [(kind: String, text: String, box: CGRect?)] = []) throws -> EvalSample {
        let regions = sensitive.map { #"{"box": \#(json($0.box)), "class": "\#($0.cls)"}"# }.joined(separator: ", ")
        let items = fields.map { field -> String in
            let box = field.box.map { #", "box": \#(json($0))"# } ?? ""
            return #"{"kind": "\#(field.kind)", "text": "\#(field.text)"\#(box)}"#
        }.joined(separator: ", ")
        let text = #"[{"file": "a.jpg", "fields": [\#(items)], "sensitive": [\#(regions)]}]"#
        return try EvalGroundTruth.decode(Data(text.utf8))[0]
    }

    private static func judged(_ masks: [CGRect], _ luminance: EvalLuminance?, text: [String] = []) -> EvalOutcome {
        EvalOutcome(stop: nil, masks: masks, finalText: text, seconds: 1, luminance: luminance)
    }

    private static func scored(_ sample: EvalSample, _ outcome: EvalOutcome) -> EvalReport {
        var accumulator = EvalAccumulator()
        accumulator.add(sample, outcome)
        return accumulator.finish()
    }

    // MARK: Leaks (v2)

    @Test
    func marginOnlyUncoveredPaperIsNotALeak() throws {
        // The ink ends under the mask; the rest of the box is paper, which holds no information.
        let sample = try Self.sample(sensitive: [(Self.box(10, 20, 50, 40), "pan")])
        let result = Self.scored(sample, Self.judged([Self.box(10, 20, 20, 40)], Self.image([Self.ink(10, 24, 20, 36)])))
        #expect(result.leaks == 0)
        #expect(result.leaksStrict == 1)
        #expect(result.leakKindsByClass["pan"] == ["margin_only": 1])
    }

    @Test
    func oneColumnOfInkOutsideTheMaskLeaks() throws {
        let sample = try Self.sample(sensitive: [(Self.box(10, 20, 50, 40), "pan")])
        let result = Self.scored(sample, Self.judged([Self.box(10, 20, 49, 40)],
                                                   Self.image([Self.ink(10, 24, 20, 36), Self.ink(49, 20, 50, 40)])))
        #expect(result.leaks == 1)
        #expect(result.leakKindsByClass["pan"] == ["leak_partial": 1])
    }

    @Test
    func twoRowsOfACharacterLeak() throws {
        let sample = try Self.sample(sensitive: [(Self.box(10, 20, 50, 40), "pan")])
        let result = Self.scored(sample, Self.judged([Self.box(10, 20, 50, 28), Self.box(10, 30, 50, 40)],
                                                   Self.image([Self.ink(10, 24, 20, 36), Self.ink(20, 28, 25, 30)])))
        #expect(result.leaks == 1)
        #expect(result.leakKindsByClass["pan"] == ["leak_partial": 1])
    }

    @Test
    func horizontalBandOfInkLeaks() throws {
        let sample = try Self.sample(sensitive: [(Self.box(10, 20, 50, 40), "pan")])
        let result = Self.scored(sample, Self.judged([Self.box(10, 20, 50, 30), Self.box(10, 33, 50, 40)],
                                                   Self.image([Self.ink(10, 24, 20, 36), Self.ink(10, 30, 50, 33)])))
        #expect(result.leaks == 1)
        #expect(result.leakKindsByClass["pan"] == ["leak_partial": 1])
    }

    @Test
    func regionWithoutInkIsJudgedByArea() throws {
        let sample = try Self.sample(sensitive: [(Self.box(10, 20, 50, 40), "postal")])
        let partly = Self.scored(sample, Self.judged([Self.box(10, 20, 30, 40)], Self.image()))
        #expect(partly.leaks == 1)
        #expect(partly.leakKindsByClass["postal"] == ["leak_unverifiable": 1])
        let wholly = Self.scored(sample, Self.judged([Self.box(10, 20, 50, 40)], Self.image()))
        #expect(wholly.leaks == 0)
        #expect(wholly.leakKindsByClass["postal"] == ["covered": 1])
    }

    /// Ink is detected from the paper minus Δ (36 levels here, so 194): 194 is exactly that line and counts, 195 is one level short of it.
    @Test(arguments: [(UInt8(194), 1), (UInt8(195), 0)])
    func inkOneLevelAboveTheContrastIsDetected(level: UInt8, leaks: Int) throws {
        let sample = try Self.sample(sensitive: [(Self.box(10, 20, 50, 40), "pan")])
        let result = Self.scored(sample, Self.judged([Self.box(10, 20, 49, 40)],
                                                   Self.image([Self.ink(10, 24, 20, 36), Self.ink(49, 20, 50, 40, level: level)])))
        #expect(result.leaks == leaks)
    }

    @Test
    func stoppedSampleLeaksNothing() throws {
        let sample = try Self.sample(sensitive: [(Self.box(10, 20, 50, 40), "pan")],
                                     fields: [(kind: "price", text: "1", box: Self.box(10, 20, 50, 40))])
        let stopped = EvalOutcome(stop: .verificationFailed, masks: [], finalText: [], seconds: 1,
                                  luminance: Self.image([Self.ink(10, 24, 20, 36)]))
        let result = Self.scored(sample, stopped)
        #expect(result.leaks == 0)
        #expect(result.leaksStrict == 0)
        #expect(result.leaksByClass["pan"] == EvalLeakScore(total: 1, leaked: 0))
        #expect(result.retention["price"]?.retained == 0)
        #expect(result.retentionArea["price"]?.retained == 0)
    }

    // MARK: Retention (v2)

    @Test
    func coverOnBlankPaperInsideTheFieldKeepsIt() throws {
        let field = Self.box(10, 20, 110, 40)
        let sample = try Self.sample(fields: [(kind: "price", text: "1", box: field)])
        // Thick enough that the ink is at least 5% of the field: the darkest 5% stands for the ink (design §1.1).
        let image = Self.image([Self.ink(62, 24, 68, 36), Self.ink(80, 24, 86, 36)])
        let result = Self.scored(sample, Self.judged([Self.box(10, 20, 60, 40)], image))
        #expect(result.retention["price"] == EvalScore(total: 1, retained: 1, ranged: 1))
        #expect(result.retentionArea["price"] == EvalScore(total: 1, retained: 0, ranged: 1))
    }

    /// Ten strokes, one per character-width column (half the field's height). Covering one column covers exactly 10% of the ink,
    /// so the share rule passes, and the column rule is what fails the field.
    @Test
    func coveringOneCharacterColumnLosesTheField() throws {
        let field = Self.box(10, 20, 110, 40)
        let sample = try Self.sample(fields: [(kind: "price", text: "1", box: field)])
        let strokes = (0..<10).map { Self.ink(15 + 10 * $0, 23, 17 + 10 * $0, 37) }
        let result = Self.scored(sample, Self.judged([Self.box(20, 20, 30, 40)], Self.image(strokes)))
        #expect(result.retention["price"]?.retained == 0)
    }

    @Test
    func itemCodeIsCutOffTheItemRange() throws {
        // The text has 15 characters, the first 13 of them the code, so the name starts at 13 / 15 of the box (x 96.67).
        let sample = try Self.sample(fields: [(kind: "item", text: "4901234567890 茶", box: Self.box(10, 20, 110, 40))])
        let image = Self.image([Self.ink(105, 23, 107, 37)])
        let result = Self.scored(sample, Self.judged([Self.box(10, 20, 97, 40)], image))
        #expect(result.retention["item"]?.retained == 1)
        #expect(result.retentionArea["item"]?.retained == 0)
        #expect(result.itemCodes == EvalCodeSummary(long: 1, longCovered: 1, short: 0, shortCovered: 0))
    }

    @Test
    func trailingItemCodeIsCutOffTheItemRangeToo() throws {
        // The name is "茶 " (weight 3 of 16); the 13-digit code after it is cut off the right end.
        let sample = try Self.sample(fields: [(kind: "item", text: "茶 4901234567890", box: Self.box(10, 20, 110, 40))])
        let result = Self.scored(sample, Self.judged([Self.box(29, 20, 110, 40)], Self.image([Self.ink(15, 23, 17, 37)])))
        #expect(result.retention["item"]?.retained == 1)
        #expect(result.retentionArea["item"]?.retained == 0)
        #expect(result.itemCodes == EvalCodeSummary(long: 1, longCovered: 1, short: 0, shortCovered: 0))
    }

    /// The GT cuts an item's box by character count, not by width: `ingcrowd_to_gt.py` gives the name the span `(0, len(name))`
    /// of `len(text)`. With a full-width character in the line, a width rule would start the name at 13 / 20 of the box instead of
    /// 13 / 17. The stroke at x 78 lies in the name under the width rule and in the code under the character rule.
    @Test
    func itemRangeIsCutByCharacterCountAsTheGroundTruthIs() throws {
        let sample = try Self.sample(fields: [(kind: "item", text: "4901234567890 茶茶茶", box: Self.box(10, 20, 110, 40))])
        let image = Self.image([Self.ink(78, 23, 80, 37), Self.ink(95, 23, 97, 37), Self.ink(105, 23, 107, 37)])
        let result = Self.scored(sample, Self.judged([Self.box(10, 20, 80, 40)], image))
        #expect(result.retention["item"]?.retained == 1)
    }

    @Test
    func itemCodeCutFollowsTheCharacterCount() {
        let box = Self.box(10, 20, 110, 40)
        let cut = EvalItemCut(text: "4901234567890 茶茶茶", box: box)
        // Seventeen characters, of which the first 13 are the code: the name starts at 13 / 17 of the box.
        #expect(abs(cut.name.minX - (box.minX + box.width * 13 / 17)) < 1e-12)
        #expect(cut.codes.map(\.digits) == [13])
    }

    @Test(arguments: [("12345678 茶", 1, 0), ("1234567 茶", 0, 0)])
    func eightDigitsMakeACodeAndSevenDoNot(text: String, short: Int, long: Int) throws {
        let sample = try Self.sample(fields: [(kind: "item", text: text, box: Self.box(10, 20, 110, 40))])
        let result = Self.scored(sample, Self.judged([], Self.image([Self.ink(95, 23, 97, 37)])))
        #expect(result.itemCodes.short == short)
        #expect(result.itemCodes.long == long)
        #expect(result.itemCodes.shortCovered == 0)
    }

    // MARK: Ink definition v2 (design §1.1, red-first)

    /// The paper is read from the range itself (P90). The surround is 180, the box inside it is 151: the 151 is paper, not ink.
    @Test
    func paperIsReadFromTheBoxNotFromItsSurround() throws {
        let sample = try Self.sample(sensitive: [(Self.box(10, 20, 50, 40), "pan")])
        var values = [UInt8](repeating: 180, count: Self.side * Self.side)
        for y in 20..<40 { for x in 10..<50 { values[y * Self.side + x] = 151 } }
        for y in 24..<36 { for x in 12..<16 { values[y * Self.side + x] = 40 } }
        let luminance = EvalLuminance(width: Self.side, height: Self.side, values: values)!
        let result = Self.scored(sample, Self.judged([Self.box(10, 20, 30, 40)], luminance))
        #expect(result.leaks == 0)
        #expect(result.leakKindsByClass["pan"] == ["margin_only": 1])
    }

    /// A range is the pixels whose centres lie inside the box. The box ends at 49.4, so column 49 (centre 49.5) is outside
    /// it: the ink there is not in the range, and the region is not a leak.
    @Test
    func rangeLeavesOutAPixelWhoseCentreIsOutsideTheBox() throws {
        let box = CGRect(x: 10.0 / 128, y: 88.0 / 128, width: 39.4 / 128, height: 20.0 / 128)
        let sample = try Self.sample(sensitive: [(box, "pan")])
        let result = Self.scored(sample, Self.judged([Self.box(10, 20, 30, 40)],
                                                   Self.image([Self.ink(12, 24, 16, 36), Self.ink(49, 24, 50, 36)])))
        #expect(result.leaks == 0)
        #expect(result.leakKindsByClass["pan"] == ["margin_only": 1])
    }

    /// The same edge at 49.6 puts column 49 (centre 49.5) inside the box, so its ink is a leak.
    @Test
    func rangeTakesAPixelWhoseCentreIsInsideTheBox() throws {
        let box = CGRect(x: 10.0 / 128, y: 88.0 / 128, width: 39.6 / 128, height: 20.0 / 128)
        let sample = try Self.sample(sensitive: [(box, "pan")])
        let result = Self.scored(sample, Self.judged([Self.box(10, 20, 30, 40)],
                                                   Self.image([Self.ink(12, 24, 16, 36), Self.ink(49, 24, 50, 36)])))
        #expect(result.leaks == 1)
        #expect(result.leakKindsByClass["pan"] == ["leak_partial": 1])
    }

    /// A range whose contrast C is under 32 (here 230 − 210 = 20, so D = 10) cannot be judged by ink: its uncovered
    /// dark strip is a leak the area rule decides, not an ink count.
    @Test
    func shallowRangeIsUnverifiableNotJudgedByInk() throws {
        let sample = try Self.sample(sensitive: [(Self.box(10, 20, 50, 40), "pan")])
        var values = [UInt8](repeating: 230, count: Self.side * Self.side)
        for y in 20..<26 { for x in 40..<50 { values[y * Self.side + x] = 210 } }
        let luminance = EvalLuminance(width: Self.side, height: Self.side, values: values)!
        let result = Self.scored(sample, Self.judged([Self.box(10, 20, 30, 40)], luminance))
        #expect(result.leakKindsByClass["pan"] == ["leak_unverifiable": 1])
    }

    @Test
    func shallowRangeIsNotCountedAsDetectedBySelfCheck() throws {
        let sample = try Self.sample(sensitive: [(Self.box(10, 20, 50, 40), "pan")])
        var values = [UInt8](repeating: 230, count: Self.side * Self.side)
        for y in 20..<26 { for x in 40..<50 { values[y * Self.side + x] = 210 } }
        let luminance = EvalLuminance(width: Self.side, height: Self.side, values: values)!
        let check = try #require(Self.scored(sample, Self.judged([], luminance)).inkSelfCheck)
        #expect(check.sensitive == EvalInkCount(total: 1, detected: 0))
    }

    @Test
    func shallowFieldIsJudgedByTheAreaRule() throws {
        let sample = try Self.sample(fields: [(kind: "price", text: "1", box: Self.box(10, 20, 50, 40))])
        var values = [UInt8](repeating: 230, count: Self.side * Self.side)
        for y in 20..<26 { for x in 40..<50 { values[y * Self.side + x] = 210 } }
        let luminance = EvalLuminance(width: Self.side, height: Self.side, values: values)!
        let result = Self.scored(sample, Self.judged([Self.box(10, 20, 30, 40)], luminance))
        #expect(result.retentionFallback["price"] == 1)
        #expect(result.retention["price"]?.retained == 0)
    }

    // MARK: Ink definition v2: depth, edges and the calibration (design §1.1, §1.5)

    /// Counts for a range from `(level, count, uncovered)` runs. The range is masked when any of its pixels is covered.
    private static func range(_ levels: [(level: Int, count: Int, uncovered: Bool)]) -> EvalRegionInk {
        var counts = [Int](repeating: 0, count: 256)
        var uncovered = [Int](repeating: 0, count: 256)
        for entry in levels {
            counts[entry.level] += entry.count
            if entry.uncovered { uncovered[entry.level] += entry.count }
        }
        return EvalRegionInk(counts: counts, uncovered: uncovered, masked: levels.contains { !$0.uncovered })
    }

    private static func calibrationRegion(_ file: String, _ index: Int, strict: Bool = false,
                                          _ levels: [(level: Int, count: Int, uncovered: Bool)]) -> EvalInkCalibration.Region {
        EvalInkCalibration.Region(id: EvalRegionID(file: file, index: index), strictlyCovered: strict, ink: range(levels))
    }

    /// The depth is Δ, capped at half the range's contrast. Paper 200 and darkest ink 150 give C = 50, so D = min(64, 25) = 25,
    /// and a fragment 30 levels deep (170) is still ink at Δ = 64.
    @Test
    func depthIsCappedAtHalfTheContrastSoAFaintFragmentStaysInk() {
        let region = Self.range([(200, 900, true), (150, 100, false), (170, 10, true)])
        #expect(region.paper == 200)
        #expect(region.floor == 150)
        #expect(region.depth(64) == 25)
        #expect(region.residual(64) == 10)
        #expect(region.kind(64) == .leakPartial)
    }

    /// A range is measured by the pixels whose centres lie inside it. On a 10-pixel row, a right edge at 4.4 leaves column 4
    /// (centre 4.5) out, and an edge at 4.6 takes it in. A left edge at 0.4 takes column 0 in, and one at 0.6 leaves it out.
    @Test
    func rangeEdgesDecideByThePixelCentre() {
        let luminance = EvalLuminance(width: 10, height: 10, values: [UInt8](repeating: 255, count: 100))!
        #expect(EvalInkMap.rangePixelRect(of: CGRect(x: 0, y: 0, width: 0.44, height: 1), in: luminance)?.x1 == 4)
        #expect(EvalInkMap.rangePixelRect(of: CGRect(x: 0, y: 0, width: 0.46, height: 1), in: luminance)?.x1 == 5)
        #expect(EvalInkMap.rangePixelRect(of: CGRect(x: 0.04, y: 0, width: 0.96, height: 1), in: luminance)?.x0 == 0)
        #expect(EvalInkMap.rangePixelRect(of: CGRect(x: 0.06, y: 0, width: 0.94, height: 1), in: luminance)?.x0 == 1)
    }

    /// The bottom edge is counted in the bottom-left space: 0.06 leaves row 0 (centre 0.5) out, 0.04 takes it in.
    /// The rows are then flipped, so row 0 of the bottom is row 9 from the top.
    @Test
    func rangeRowsAreCountedFromTheBottomBeforeTheFlip() {
        let luminance = EvalLuminance(width: 10, height: 10, values: [UInt8](repeating: 255, count: 100))!
        let taken = EvalInkMap.rangePixelRect(of: CGRect(x: 0, y: 0.04, width: 1, height: 0.96), in: luminance)
        let left = EvalInkMap.rangePixelRect(of: CGRect(x: 0, y: 0.06, width: 1, height: 0.94), in: luminance)
        #expect(taken == EvalPixelRect(x0: 0, y0: 0, x1: 10, y1: 10))
        #expect(left == EvalPixelRect(x0: 0, y0: 0, x1: 10, y1: 9))
    }

    /// Edges exactly on a half pixel give the same number of rows when the image is flipped: the count is the edges' difference.
    /// Eight rows, with the box running from 1.5 to 5.5 from the bottom (four rows) and from 2.5 to 6.5 after the flip (four rows).
    @Test
    func halfPixelEdgesGiveTheSameCountWhenFlipped() {
        let luminance = EvalLuminance(width: 8, height: 8, values: [UInt8](repeating: 255, count: 64))!
        let box = CGRect(x: 0, y: 1.5 / 8, width: 1, height: 4.0 / 8)
        let flipped = CGRect(x: 0, y: 2.5 / 8, width: 1, height: 4.0 / 8)
        let rows = EvalInkMap.rangePixelRect(of: box, in: luminance).map { $0.y1 - $0.y0 }
        let mirrored = EvalInkMap.rangePixelRect(of: flipped, in: luminance).map { $0.y1 - $0.y0 }
        #expect(rows == 4)
        #expect(mirrored == 4)
    }

    /// The contrast of a range with paper 230 and darkest ink 210 is 20, so its depth is 10 and it cannot be judged by ink.
    @Test
    func contrastBelowThirtyTwoIsNotDetectableAtAnyDelta() {
        let region = Self.range([(230, 740, true), (210, 60, false)])
        #expect(region.contrast == 20)
        for delta in EvalInkCalibration.deltas {
            #expect(!region.detectable(delta))
            #expect(region.kind(delta) == .leakUnverifiable)
        }
    }

    /// Whatever the paper and the ink, the uncovered ink of a range never rises as Δ rises (design §1.5).
    @Test
    func uncoveredInkNeverRisesWithDelta() {
        var random = SplitMix(state: 1548)
        for _ in 0..<500 {
            var levels: [(level: Int, count: Int, uncovered: Bool)] = []
            for _ in 0..<random.int(1...12) {
                levels.append((level: random.int(0...255), count: random.int(1...60), uncovered: random.unit() < 0.5))
            }
            let region = Self.range(levels)
            var previousResidual = Int.max
            var previousInk = Int.max
            for delta in EvalInkCalibration.minDelta...EvalInkCalibration.maxDelta {
                #expect(region.residual(delta) <= previousResidual)
                #expect(region.ink(delta) <= previousInk)
                previousResidual = region.residual(delta)
                previousInk = region.ink(delta)
            }
        }
    }

    @Test
    func calibrationPicksTheLeastDeltaThatSatisfiesNone() throws {
        // The none region has 4 uncovered pixels 18 levels deep and C = 80: Δ = 16 counts them, Δ = 20 does not.
        let none = Self.calibrationRegion("a.jpg", 0, [(230, 700, true), (150, 100, false), (212, 4, true)])
        let ink = Self.calibrationRegion("a.jpg", 1, [(230, 700, true), (150, 100, false), (150, 10, true)])
        let known = EvalKnownRegions(none: [EvalRegionID(file: "a.jpg", index: 0)], unresolved: [])
        let report = try EvalInkCalibration.calibrate(known: known, knownSHA256: "abc", regions: [none, ink])
        #expect(report.rows.first { $0.delta == 16 }?.noneUnsatisfied == [EvalRegionID(file: "a.jpg", index: 0)])
        #expect(report.rows.first { $0.delta == 16 }?.noneUnsatisfiedMaxResidual == 4)
        #expect(report.selectedDelta == 20)
        #expect(report.stopReason == nil)
        #expect(report.knownCounts == EvalKnownCounts(none: 1, unresolved: 0, ink: 1))
        #expect(report.knownSHA256 == "abc")
    }

    /// A none region capped at half its contrast (here C = 20, so D = 10) is listed, but it does not keep Δ from being chosen.
    @Test
    func cappedNoneRegionIsListedAndNotUsedToChooseDelta() throws {
        let none = Self.calibrationRegion("a.jpg", 0, [(230, 740, true), (210, 60, false), (200, 5, true)])
        let ink = Self.calibrationRegion("a.jpg", 1, [(230, 700, true), (150, 100, false), (150, 10, true)])
        let known = EvalKnownRegions(none: [EvalRegionID(file: "a.jpg", index: 0)], unresolved: [])
        let report = try EvalInkCalibration.calibrate(known: known, knownSHA256: "abc", regions: [none, ink])
        let first = try #require(report.rows.first)
        #expect(first.noneUnsatisfied.isEmpty)
        #expect(first.noneCappedLeaking == [EvalRegionID(file: "a.jpg", index: 0)])
        #expect(report.selectedDelta == 16)
    }

    /// An ink region that does not leak as partial or unmasked at the candidate Δ blocks it: Δ* is null and the region is listed.
    @Test
    func inkRegionThatDoesNotLeakBlocksDelta() throws {
        let ink = Self.calibrationRegion("a.jpg", 1, [(230, 700, true), (150, 100, false)])
        let known = EvalKnownRegions(none: [], unresolved: [])
        let report = try EvalInkCalibration.calibrate(known: known, knownSHA256: "abc", regions: [ink])
        #expect(report.selectedDelta == nil)
        #expect(report.stopReason == "ink_not_leaking_at_candidate")
        #expect(report.blockingRegions == [EvalRegionID(file: "a.jpg", index: 1)])
    }

    /// A none region whose uncovered ink is deeper than Δ can ever be (70 levels, and Δ stops at 64) keeps Δ* null for all 13 Δ.
    @Test
    func noneRegionUnsatisfiedUpTo64GivesNull() throws {
        let none = Self.calibrationRegion("a.jpg", 0, [(230, 700, true), (30, 100, false), (160, 5, true)])
        let known = EvalKnownRegions(none: [EvalRegionID(file: "a.jpg", index: 0)], unresolved: [])
        let report = try EvalInkCalibration.calibrate(known: known, knownSHA256: "abc", regions: [none])
        #expect(EvalInkCalibration.deltas.count == 13)
        #expect(report.rows.count == 13)
        #expect(report.rows.allSatisfy { $0.noneUnsatisfied == [EvalRegionID(file: "a.jpg", index: 0)] })
        #expect(report.selectedDelta == nil)
        #expect(report.stopReason == "none_unsatisfied_up_to_64")
    }

    @Test
    func knownRegionThatIsNotAV1LeakOfTheRunIsRefused() {
        let covered = Self.calibrationRegion("a.jpg", 0, strict: true, [(230, 800, true)])
        let known = EvalKnownRegions(none: [EvalRegionID(file: "a.jpg", index: 0)], unresolved: [])
        #expect(throws: EvalCalibrationError.unknownRegion(EvalRegionID(file: "a.jpg", index: 0))) {
            try EvalInkCalibration.calibrate(known: known, knownSHA256: "abc", regions: [covered])
        }
    }

    @Test
    func knownSetsDecodeFromTheDocumentedShape() throws {
        let known = try JSONDecoder().decode(EvalKnownRegions.self, from: Data(#"""
        {"none": [{"file": "a.jpg", "index": 0}], "unresolved": [{"file": "b.jpg", "index": 2}]}
        """#.utf8))
        #expect(known == EvalKnownRegions(none: [EvalRegionID(file: "a.jpg", index: 0)],
                                          unresolved: [EvalRegionID(file: "b.jpg", index: 2)]))
    }

    // MARK: Baseline and report carry the ink parameters (design §1.4)

    @Test
    func reportCarriesTheInkParameters() throws {
        let object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(EvalAccumulator().finish())) as? [String: Any])
        let parameters = try #require(object["inkParameters"] as? [String: Any])
        #expect(parameters["delta"] as? Int == 36)
        #expect(parameters["minDepth"] as? Int == 16)
        #expect(parameters["depthShare"] as? Double == 0.5)
        #expect(parameters["paperPercentile"] as? Double == 0.9)
        #expect(parameters["inkPercentile"] as? Double == 0.05)
        #expect(parameters["minPixels"] as? Int == 3)
    }

    @Test
    func baselineOfTheSameInkParametersIsAccepted() throws {
        let report = EvalAccumulator().finish(includeSamples: true)
        _ = try EvalBaseline.decode(JSONEncoder().encode(report))
    }

    @Test
    func baselineWithOtherInkParametersIsRefused() {
        let json = #"{"inkParameters": {"delta": 20, "minDepth": 16, "depthShare": 0.5, "paperPercentile": 0.9, "inkPercentile": 0.05, "minPixels": 3}, "perSample": []}"#
        #expect(throws: (any Error).self) { try EvalBaseline.decode(Data(json.utf8)) }
    }

    @Test
    func baselineWithoutInkParametersIsRefused() {
        #expect(throws: (any Error).self) { try EvalBaseline.decode(Data(#"{"perSample": []}"#.utf8)) }
    }

    // MARK: Report, baseline and ink self-check

    @Test
    func inkSelfCheckCountsSensitiveRegionsAndBoxedFieldsWithInk() throws {
        let sample = try Self.sample(sensitive: [(Self.box(10, 20, 50, 40), "pan"), (Self.box(60, 20, 100, 40), "phone")],
                                     fields: [(kind: "price", text: "1", box: Self.box(10, 20, 50, 40))])
        let result = Self.scored(sample, Self.judged([], Self.image([Self.ink(10, 24, 20, 36)])))
        let check = try #require(result.inkSelfCheck)
        #expect(check.sensitive == EvalInkCount(total: 2, detected: 1))
        #expect(check.fields["price"] == EvalInkCount(total: 1, detected: 1))
    }

    @Test
    func inkSelfCheckIsAbsentWithoutLuminance() throws {
        let sample = try Self.sample(sensitive: [(Self.box(10, 20, 50, 40), "pan")])
        #expect(Self.scored(sample, Self.judged([], nil)).inkSelfCheck == nil)
    }

    @Test
    func newLeaksAreRegionsThatWereNotLeakingInTheBaseline() throws {
        let baseline = try EvalBaseline.decode(Data(#"""
        {"inkParameters": \#(Self.inkParametersJSON), "perSample": [{"file": "a.jpg", "regions": [
          {"index": 0, "sensitiveClass": "pan", "kind": "covered"},
          {"index": 1, "sensitiveClass": "postal", "kind": "leak_unmasked"}]}]}
        """#.utf8))
        let sample = try Self.sample(sensitive: [(Self.box(10, 20, 50, 40), "pan"), (Self.box(60, 20, 100, 40), "postal")])
        var accumulator = EvalAccumulator()
        accumulator.add(sample, Self.judged([], nil))
        let result = accumulator.finish(baseline: baseline)
        #expect(result.leaks == 2)
        #expect(result.newLeaks == 1)
        #expect(result.newLeakRegions == [EvalNewLeak(file: "a.jpg", index: 0, sensitiveClass: "pan")])
        #expect(result.gates["newLeaks"] == false)
        #expect(result.failedGates.contains("newLeaks"))
    }

    @Test
    func newLeaksAreAbsentWithoutABaseline() throws {
        let sample = try Self.sample(sensitive: [(Self.box(10, 20, 50, 40), "pan")])
        let result = Self.scored(sample, Self.judged([], nil))
        #expect(result.newLeaks == nil)
        #expect(result.gates["newLeaks"] == nil)
    }

    @Test
    func baselineWithoutPerSampleRecordsIsRefused() {
        #expect(throws: (any Error).self) { try EvalBaseline.decode(Data(#"{"leaks": 0}"#.utf8)) }
    }

    @Test
    func perSampleRecordsCarryClassesAndKindsButNoCoordinatesOrText() throws {
        let sample = try Self.sample(sensitive: [(Self.box(10, 20, 50, 40), "pan")],
                                     fields: [(kind: "total", text: "SECRETTOTAL", box: nil)])
        var accumulator = EvalAccumulator()
        accumulator.add(sample, Self.judged([], nil, text: ["SECRETTOTAL"]))
        let encoded = try JSONEncoder().encode(accumulator.finish(includeSamples: true))
        let text = try #require(String(data: encoded, encoding: .utf8))
        #expect(text.contains(#""regions""#))
        #expect(text.contains(#""kind":"leak_unverifiable""#))
        #expect(!text.contains("SECRETTOTAL"))
        #expect(!text.contains(#""box""#))
    }

    // MARK: Safety properties over random boxes, masks and pixels

    private struct SplitMix {
        var state: UInt64

        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }

        mutating func unit() -> Double {
            Double(next() >> 11) / Double(1 << 53)
        }

        mutating func int(_ range: ClosedRange<Int>) -> Int {
            range.lowerBound + Int(next() % UInt64(range.count))
        }
    }

    private static func randomRect(_ random: inout SplitMix) -> CGRect {
        let x = random.unit() * 0.9
        let y = random.unit() * 0.9
        let width = 0.02 + random.unit() * 0.5
        let height = 0.02 + random.unit() * 0.5
        return CGRect(x: x, y: y, width: min(width, 1 - x), height: min(height, 1 - y))
    }

    @Test
    func safetyPropertiesHoldForRandomBoxesMasksAndPixels() {
        var random = SplitMix(state: 548)
        var marginOnly = 0
        var partial = 0
        for iteration in 0..<2000 {
            let width = random.int(16...48)
            let height = random.int(16...48)
            let paper = random.int(190...250)
            var values = [UInt8](repeating: UInt8(paper), count: width * height)
            for index in values.indices where random.unit() < 0.05 {
                values[index] = UInt8(max(0, paper - random.int(0...80)))
            }
            let luminance = EvalLuminance(width: width, height: height, values: values)!
            let box = Self.randomRect(&random)
            let masks = (0..<random.int(0...3)).map { _ in Self.randomRect(&random) }

            let covered = EvalGeometry.covered(box, by: masks)
            let map = EvalInkMap(luminance: luminance, masks: masks)
            let kind = EvalAccumulator.classify(box, strictlyCovered: covered, map)
            // Property 1: a v2 leak is always a v1 leak.
            #expect(!kind.isLeak || !covered, "v2 leak without a v1 leak at \(iteration)")
            // Property 2: a v1 leak that v2 does not count has fewer than 3 uncovered ink pixels.
            if !covered {
                if let rect = EvalInkMap.rangePixelRect(of: box, in: luminance) {
                    let residual = map.stats(of: rect).residual
                    if kind.isLeak {
                        partial += 1
                    } else {
                        marginOnly += 1
                        #expect(residual < EvalInk.minPixels, "margin-only with \(residual) ink pixels at \(iteration)")
                    }
                }
            } else {
                #expect(kind == .covered, "covered by v1 but classified as \(kind) at \(iteration)")
            }
        }
        // The properties must have been exercised, not passed vacuously.
        #expect(marginOnly > 0)
        #expect(partial > 0)
    }

    /// The rows a mask paints, as `KMVisionRedactor.renderImage` paints them: it rounds the mask in a bottom-left context,
    /// and only then are the rows counted from the top.
    private static func redactorPixels(of mask: CGRect, width: Int, height: Int) -> EvalPixelRect {
        let w = CGFloat(width)
        let h = CGFloat(height)
        let pixels = CGRect(x: mask.minX * w, y: mask.minY * h, width: mask.width * w, height: mask.height * h)
        let filled = pixels.integral.intersection(CGRect(x: 0, y: 0, width: w, height: h))
        return EvalPixelRect(x0: Int(filled.minX), y0: height - Int(filled.maxY),
                             x1: Int(filled.maxX), y1: height - Int(filled.minY))
    }

    @Test
    func maskEdgeOnWholePixelRoundsOutwardAsTheRedactorDoes() {
        // Ten rows, and the mask runs from 0.2 to 0.8 of the height from the bottom: both edges are whole pixel lines.
        // The redactor paints rows 2..<8 from the top. Converting the top edge first, 1 - (0.2 + 0.6) is a little under 0.2
        // in binary, so the same mask also reached row 1.
        let luminance = EvalLuminance(width: 10, height: 10, values: [UInt8](repeating: 255, count: 100))!
        let mask = CGRect(x: 0.2, y: 0.2, width: 0.5, height: 0.6)
        #expect(EvalInkMap.maskPixelRect(of: mask, in: luminance) == EvalPixelRect(x0: 2, y0: 2, x1: 7, y1: 8))
    }

    @Test
    func maskPixelRectMatchesTheRedactorForEveryWholePixelEdge() {
        // Edges on whole pixel lines are where float error can move a row, so every pair of such edges
        // is checked up to 40 rows high.
        var mismatches: [String] = []
        for height in 1...40 {
            let luminance = EvalLuminance(width: 10, height: height, values: [UInt8](repeating: 255, count: 10 * height))!
            for lower in 0..<height {
                for upper in (lower + 1)...height {
                    let mask = CGRect(x: 0.1, y: Double(lower) / Double(height), width: 0.6,
                                      height: Double(upper - lower) / Double(height))
                    let expected = Self.redactorPixels(of: mask, width: 10, height: height)
                    if EvalInkMap.maskPixelRect(of: mask, in: luminance) != expected {
                        mismatches.append("\(height) rows, edges \(lower)..<\(upper) from the bottom")
                    }
                }
            }
        }
        #expect(mismatches.isEmpty, "\(mismatches.count) edge pairs differ from the redactor, first: \(mismatches.first ?? "")")
    }

    // MARK: Rotated GT boxes (Issue #548, red-first)

    private static func rectIn(_ x0: Int, _ y0: Int, _ x1: Int, _ y1: Int, width: Int, height: Int) -> CGRect {
        CGRect(x: Double(x0) / Double(width), y: Double(height - y1) / Double(height),
               width: Double(x1 - x0) / Double(width), height: Double(y1 - y0) / Double(height))
    }

    private static func rectImage(width: Int, height: Int, strokes: [(x0: Int, y0: Int, x1: Int, y1: Int, level: UInt8)]) -> EvalLuminance {
        var values = [UInt8](repeating: paper, count: width * height)
        for stroke in strokes {
            for y in stroke.y0..<stroke.y1 {
                for x in stroke.x0..<stroke.x1 { values[y * width + x] = stroke.level }
            }
        }
        return EvalLuminance(width: width, height: height, values: values)!
    }

    private static func rotatedSample(
        sensitive: [(box: CGRect, cls: String, rotation: Double?)] = [],
        fields: [(kind: String, text: String, box: CGRect?, rotation: Double?)] = []
    ) throws -> EvalSample {
        let regions = sensitive.map { entry -> String in
            let rot = entry.rotation.map { #", "rotation": \#($0)"# } ?? ""
            return #"{"box": \#(json(entry.box)), "class": "\#(entry.cls)"\#(rot)}"#
        }.joined(separator: ", ")
        let items = fields.map { field -> String in
            let box = field.box.map { #", "box": \#(json($0))"# } ?? ""
            let rot = field.rotation.map { #", "rotation": \#($0)"# } ?? ""
            return #"{"kind": "\#(field.kind)", "text": "\#(field.text)"\#(box)\#(rot)}"#
        }.joined(separator: ", ")
        let text = #"[{"file": "a.jpg", "fields": [\#(items)], "sensitive": [\#(regions)]}]"#
        return try EvalGroundTruth.decode(Data(text.utf8))[0]
    }

    /// A 90-degree clockwise rotated sensitive box (pivot at unrotated top-left (20, 40), size 60x20) covers x in 0..<20, y in 40..<100.
    /// Ink inside the unrotated rect (20..<80, 40..<60) is outside the rotated box and must not be treated as a leak.
    @Test
    func rotatedSensitiveRegionMeasuresOnlyInkInsideTheRotatedBox() throws {
        let sample = try Self.rotatedSample(sensitive: [(Self.box(20, 40, 80, 60), "pan", 90)])
        let luminance = Self.image([Self.ink(4, 70, 16, 86), Self.ink(40, 44, 60, 56)])

        let maskedRotated = Self.scored(sample, Self.judged([Self.box(0, 40, 20, 100)], luminance))
        #expect(maskedRotated.leaks == 0)
        #expect(maskedRotated.leakKindsByClass["pan"] == ["covered": 1])

        let maskedUnrotated = Self.scored(sample, Self.judged([Self.box(20, 40, 80, 60)], luminance))
        #expect(maskedUnrotated.leaks == 1)
        #expect(maskedUnrotated.leakKindsByClass["pan"] == ["leak_unmasked": 1])
    }

    /// A 30-degree clockwise rotated sensitive box (pivot (32, 48), size 48x16) contains ink at (59..<67, 70..<78)
    /// and excludes decoy ink at (68..<76, 50..<58) that lies inside the unrotated rect.
    @Test
    func rotatedSensitiveRegionUsesExactPixelCenterAtTiltedAngle() throws {
        let sample = try Self.rotatedSample(sensitive: [(Self.box(32, 48, 80, 64), "pan", 30)])
        let luminance = Self.image([Self.ink(59, 70, 67, 78), Self.ink(68, 50, 76, 58)])

        let maskedRotatedInk = Self.scored(sample, Self.judged([Self.box(58, 69, 68, 79)], luminance))
        #expect(maskedRotatedInk.leaks == 0)
        #expect(maskedRotatedInk.leakKindsByClass["pan"] == ["margin_only": 1])

        let maskedUnrotatedOnly = Self.scored(sample, Self.judged([Self.box(32, 48, 80, 64)], luminance))
        #expect(maskedUnrotatedOnly.leaks == 1)
        #expect(maskedUnrotatedOnly.leakKindsByClass["pan"] == ["leak_partial": 1])
    }

    /// Retention for a rotated field measures ink inside the rotated box and applies the half-column rule along local columns.
    /// Box pivot (40, 20), size 80x16, rotation 90° CW -> covers x in 24..<40, y in 20..<100 with 10 local columns of height 8 along y.
    @Test
    func rotatedFieldRetentionMeasuresRotatedInkAndLocalColumns() throws {
        let sample = try Self.rotatedSample(fields: [(kind: "price", text: "1200", box: Self.box(40, 20, 120, 36), rotation: 90)])
        var strokes = (0..<10).map { Self.ink(27, 20 + 8 * $0 + 3, 37, 20 + 8 * $0 + 5) }
        strokes.append(Self.ink(60, 24, 100, 32))
        let luminance = Self.image(strokes)

        // Masking decoy ink inside the unrotated box does not hurt the rotated field.
        let decoyMasked = Self.scored(sample, Self.judged([Self.box(50, 20, 120, 36)], luminance))
        #expect(decoyMasked.retention["price"]?.retained == 1)

        // Covering one local column (10% of total ink, 100% of that local column) fails via the local half-column rule.
        let oneLocalColumnMasked = Self.scored(sample, Self.judged([Self.box(24, 36, 40, 44)], luminance))
        #expect(oneLocalColumnMasked.retention["price"]?.retained == 0)
    }

    /// Item code cutting applies along the box's local reading axis in pixel space, including on non-square images.
    /// Image 128x256, box pivot (40, 20), size 150x20, rotation 90° CW -> x in 20..<40, y in 20..<170.
    /// Text "4901234567890 茶" (15 chars): 13-digit code occupies y in 20..<150, name "茶" occupies y in 150..<170.
    @Test
    func rotatedItemCutAppliesInLocalCoordinatesOnNonSquareImage() throws {
        let width = 128
        let height = 256
        let itemBox = Self.rectIn(40, 20, 190, 40, width: width, height: height)
        let sample = try Self.rotatedSample(fields: [(kind: "item", text: "4901234567890 茶", box: itemBox, rotation: 90)])
        let luminance = Self.rectImage(width: width, height: height, strokes: [
            Self.ink(24, 30, 36, 140),
            Self.ink(24, 154, 36, 166),
        ])

        let codeMasked = Self.scored(sample, Self.judged([Self.rectIn(20, 20, 40, 150, width: width, height: height)], luminance))
        #expect(codeMasked.retention["item"]?.retained == 1)
        #expect(codeMasked.itemCodes == EvalCodeSummary(long: 1, longCovered: 1, short: 0, shortCovered: 0))

        let nameMasked = Self.scored(sample, Self.judged([Self.rectIn(20, 150, 40, 170, width: width, height: height)], luminance))
        #expect(nameMasked.retention["item"]?.retained == 0)
    }

    /// Rule-field overlap counts ink inside the rotated field box and ignores decoy ink in the unrotated box.
    @Test
    func rotatedFieldRuleOverlapCountsOnlyInkInsideRotatedBox() throws {
        let sample = try Self.rotatedSample(fields: [(kind: "date", text: "2026/12/05", box: Self.box(20, 40, 80, 60), rotation: 90)])
        let luminance = Self.image([Self.ink(4, 70, 16, 86), Self.ink(40, 44, 60, 56)])
        let masks = [Self.box(40, 44, 60, 56), Self.box(4, 70, 16, 86)]
        let rules: [Set<String>] = [["digits_ge12"], ["phone"]]
        let report = Self.scored(sample, EvalOutcome(stop: nil, masks: masks, finalText: [], seconds: 1,
                                                     luminance: luminance, maskRules: rules, renderedMasks: masks))
        #expect(report.maskRuleFieldCounts == ["phone": ["date": 1]])
    }

    /// Explicit rotation 0 matches omitted rotation in every metric.
    @Test
    func zeroRotationMatchesOmittedRotation() throws {
        let omitted = try Self.rotatedSample(
            sensitive: [(Self.box(10, 20, 50, 40), "pan", nil)],
            fields: [(kind: "price", text: "100", box: Self.box(10, 60, 90, 80), rotation: nil)]
        )
        let explicitZero = try Self.rotatedSample(
            sensitive: [(Self.box(10, 20, 50, 40), "pan", 0)],
            fields: [(kind: "price", text: "100", box: Self.box(10, 60, 90, 80), rotation: 0)]
        )
        let luminance = Self.image([Self.ink(12, 24, 20, 36), Self.ink(15, 64, 25, 76)])
        let masks = [Self.box(10, 20, 30, 40)]
        let outcome = EvalOutcome(stop: nil, masks: masks, finalText: [], seconds: 1,
                                  luminance: luminance, maskRules: [["phone"]], renderedMasks: masks)
        #expect(Self.scored(omitted, outcome) == Self.scored(explicitZero, outcome))
    }
}
