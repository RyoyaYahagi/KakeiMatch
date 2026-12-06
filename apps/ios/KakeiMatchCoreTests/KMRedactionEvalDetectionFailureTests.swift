import Foundation
import Testing
@testable import KMReceiptRedactionEvalKit

struct KMRedactionEvalDetectionFailureTests {
    private static let groundTruth = #"""
    [{"file": "a.jpg",
      "fields": [{"kind": "total", "text": "1200"}, {"kind": "date", "text": "2026/11/24"},
                 {"kind": "merchant", "text": "Market"}, {"kind": "item", "text": "Apples"}],
      "sensitive": []}]
    """#

    /// Only a `detection_error` stop has a failure to report; another stop keeps none even when one is handed in.
    @Test
    func otherStopsKeepNoFailure() throws {
        let failure = EvalDetectionFailure(
            errorType: "KakeiMatchCoreTests.KMSyntheticDetectionFailure",
            domain: "KakeiMatchCoreTests.KMSyntheticDetectionFailure",
            code: 1, description: "unused", ocrPasses: 1
        )
        let samples = try EvalGroundTruth.decode(Data(Self.groundTruth.utf8))
        var accumulator = EvalAccumulator()
        accumulator.add(samples[0], EvalOutcome(stop: .unreadable, masks: [], finalText: [], seconds: 1,
                                                detectionFailure: failure))
        let report = accumulator.finish(includeSamples: true)
        #expect(report.stopReasons == ["unreadable": 1])
        #expect(report.perSample?.first?.detectionFailure == nil)
    }

    /// The output check accepts identifier-shaped strings only, so whatever an error says, its form must pass that check.
    @Test
    func failureTextIsCutToTheIdentifierFormTheOutputCheckAccepts() {
        let inputs = [
            "The operation couldn’t be completed. (Vision error 3.)",
            String(repeating: "a", count: 200),
            "日本語の説明 with spaces\nand a line break",
            "",
            "1st.error",
        ]
        for input in inputs {
            let description = EvalDetectionFailure.identifierForm(input, keepDots: false)
            #expect(description.wholeMatch(of: /[A-Za-z][A-Za-z0-9_-]{0,63}/) != nil)
            let dotted = EvalDetectionFailure.identifierForm(input, keepDots: true)
            #expect(dotted.wholeMatch(of: /[A-Za-z][A-Za-z0-9_-]{0,63}(\.[A-Za-z][A-Za-z0-9_-]{0,63})*/) != nil)
        }
        #expect(EvalDetectionFailure.identifierForm(String(repeating: "a", count: 200), keepDots: false).count == 64)
    }
}
