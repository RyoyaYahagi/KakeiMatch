#if canImport(Vision)
import CoreGraphics
import Foundation
import ImageIO
import Testing
import Vision

/// Temporary diagnostic (PR #560, D date retention): prints whether `boundingBox(for:)` gives a box for the digit runs of the
/// glued synthetic receipts, and what box it gives. Removed again once the cause is settled.
struct KMBoxForRangeProbeTests {
    @Test(arguments: ["d28-date-glued-16-digits.jpg", "d32-item-name-glued-jan.jpg", "d10-columns-small-print-heavy.jpg"])
    func probe(_ file: String) async throws {
        let url = KMRedactionSyntheticSetsTests.root.appendingPathComponent("d-synthetic/images/\(file)")
        let data = try Data(contentsOf: url)
        let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        var textRequest = RecognizeTextRequest()
        textRequest.recognitionLevel = .accurate
        textRequest.recognitionLanguages = [Locale.Language(identifier: "ja-JP"), Locale.Language(identifier: "en-US")]
        textRequest.usesLanguageCorrection = false
        let observations = try await textRequest.perform(on: image)
        for observation in observations {
            guard let candidate = observation.topCandidates(1).first else { continue }
            let text = candidate.string
            print("PROBE \(file) observation=\(text) observationBox=\(observation.boundingBox.cgRect)")
            var start = text.startIndex
            while start < text.endIndex {
                if text[start].isWhitespace {
                    start = text.index(after: start)
                    continue
                }
                var end = start
                while end < text.endIndex && !text[end].isWhitespace { end = text.index(after: end) }
                let token = start..<end
                let box = candidate.boundingBox(for: token)?.boundingBox.cgRect
                print("PROBE \(file) token=\(text[token]) tokenBox=\(box.map { "\($0)" } ?? "nil")")
                // the digit runs inside the token, as the rules see them
                var runStart: String.Index? = nil
                var index = token.lowerBound
                while index <= token.upperBound {
                    let isDigit = index < token.upperBound && text[index].wholeNumberValue != nil
                    if isDigit, runStart == nil { runStart = index }
                    if !isDigit, let from = runStart {
                        let run = from..<index
                        if text.distance(from: from, to: index) >= 4 {
                            let runBox = candidate.boundingBox(for: run)?.boundingBox.cgRect
                            print("PROBE \(file) run=\(text[run]) runBox=\(runBox.map { "\($0)" } ?? "nil")")
                        }
                        runStart = nil
                    }
                    if index < token.upperBound { index = text.index(after: index) } else { break }
                }
                start = end
            }
        }
    }
}
#endif
