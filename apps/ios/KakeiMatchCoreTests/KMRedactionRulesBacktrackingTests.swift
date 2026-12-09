import CoreGraphics
import Foundation
import Testing
@testable import KakeiMatchCore

/// A long run of mask symbols (a ruled line such as "====…") must not make the rules run away.
/// The match runs on its own queue, so a rule that never returns fails the test at the time limit instead of hanging CI.
struct KMRedactionRulesBacktrackingTests {
    static let timeLimit: TimeInterval = 3

    struct Case: Sendable, CustomTestStringConvertible {
        let symbol: Character
        let grouped: Bool
        let length: Int
        let tail: String

        /// `grouped` is "==== ==== …" (four symbols, a space), otherwise one unbroken run of the symbol.
        var text: String {
            let unit = String(repeating: String(symbol), count: 4) + " "
            let body = grouped
                ? String(String(repeating: unit, count: length / unit.count + 1).prefix(length))
                : String(repeating: String(symbol), count: length)
            return body + tail
        }

        var testDescription: String { "\(grouped ? "grouped" : "run") \(symbol) x\(length) + \"\(tail)\"" }
    }

    static let cases: [Case] = {
        var result: [Case] = []
        for (symbol, grouped) in [("=", false), ("*", false), ("-", false), ("=", true)] as [(Character, Bool)] {
            for length in [40, 100] {
                // No digits, digits that complete a masked number, and digits that the lookahead rejects (a price).
                for tail in ["", "1234", "1234円"] {
                    result.append(Case(symbol: symbol, grouped: grouped, length: length, tail: tail))
                }
            }
        }
        return result
    }()

    @Test(arguments: KMRedactionRulesBacktrackingTests.cases)
    func symbolRunsFinishWithinTheTimeLimit(_ entry: Case) {
        let text = entry.text
        let outcome = Self.runWithTimeLimit { Self.detect(text) }
        print("REDACTION-BACKTRACKING \(entry.testDescription) seconds=\(outcome.map { String(format: "%.4f", $0.seconds) } ?? "timeout")")
        guard let outcome else {
            Issue.record("\(entry.testDescription) did not finish within \(Self.timeLimit) seconds")
            return
        }
        // A masked number after a mask run is still masked as a whole.
        if entry.tail == "1234", entry.symbol != "-" {
            #expect(outcome.value.contains { text[$0] == text }, "\(entry.testDescription) is not masked as a whole")
        }
    }

    @Test(arguments: [16, 20, 30, 40, 100])
    func timeDoesNotGrowWithTheLength(_ length: Int) {
        let text = String(repeating: "=", count: length)
        let outcome = Self.runWithTimeLimit { Self.detect(text) }
        print("REDACTION-BACKTRACKING-GROWTH length=\(length) seconds=\(outcome.map { String(format: "%.4f", $0.seconds) } ?? "timeout")")
        #expect(outcome != nil, "\(length) symbols did not finish within \(Self.timeLimit) seconds")
    }

    /// The other rules (digits, dates, prices, URL, e-mail, phone, name, labels) repeat their own units over long lines; none of them may run away either.
    @Test(arguments: [
        "1", "1 ", "1-", "1,", "1/", "1.", "a", "a.", "a-", ".a", "a@a.", "a.b.", "様", "様 ", "x様 ", "0(", "(0", "(", " ", "-", ":", "#",
        "会員番号", "Member ", "Card ", "EXP ", "TOTAL ", "合計 ", "http://", "www.", "〒 ", "T 1", "T1", "visa*", "x ", "●", "¥1", "1円", "2個", "0.", "0~", "0・", "0_", "+81 ",
    ])
    func otherRulesFinishOnLongRepeatedUnits(_ unit: String) {
        let text = String(String(repeating: unit, count: 400 / unit.count + 1).prefix(400))
        let outcome = Self.runWithTimeLimit {
            _ = Self.detect(text)
            _ = KMRedactionRules.expectsValue(text)
            _ = KMRedactionRules.ranges(in: text, confidence: 1, afterLabel: true)
            return true
        }
        #expect(outcome != nil, "\"\(unit)\" repeated did not finish within \(Self.timeLimit) seconds")
    }

    /// The masked-number rule keeps its outcome on short inputs: what is covered, and what is left alone.
    @Test(arguments: [
        ("******1234", "******1234"),
        ("会員 **** **** 1234 以上", "**** **** 1234"),
        ("== == == 1234", "== == == 1234"),
        ("==== 1234円", ""),
        ("==== 1234,", ""),
    ])
    func shortInputsKeepTheirOutcome(_ text: String, _ covered: String) {
        let offsets = Set(KMRedactionRules.ranges(in: text, confidence: 1, afterLabel: false).flatMap { range -> [Int] in
            Array(text.distance(from: text.startIndex, to: range.lowerBound)..<text.distance(from: text.startIndex, to: range.upperBound))
        })
        let maskedText = offsets.sorted().map { String(text[text.index(text.startIndex, offsetBy: $0)]) }.joined()
        #expect(maskedText == covered)
    }

    /// Runs every entry point that reaches the masked-number rule and returns the ranges of the plain line API.
    private static func detect(_ text: String) -> [Range<String.Index>] {
        let ranges = KMRedactionRules.ranges(in: text, confidence: 1, afterLabel: false)
        _ = KMRedactionRules.ranges(in: text, confidence: 1, afterLabel: false, lineKind: .item)
        let observation = KMOCRLineObservation(
            text: text,
            confidence: 1,
            boundingBox: CGRect(x: 0.1, y: 0.4, width: 0.8, height: 0.05)
        )
        _ = KMRedactionRules.detectRegions(in: [observation], imageSize: CGSize(width: 1000, height: 1000))
        return ranges
    }

    private final class Box<Value: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: Value?
        func set(_ value: Value) { lock.lock(); stored = value; lock.unlock() }
        func get() -> Value? { lock.lock(); defer { lock.unlock() }; return stored }
    }

    /// The work's result and seconds, or nil when it was still running at the time limit (it keeps running; the test process ends it).
    private static func runWithTimeLimit<Value: Sendable>(
        _ work: @escaping @Sendable () -> Value
    ) -> (value: Value, seconds: TimeInterval)? {
        let finished = DispatchSemaphore(value: 0)
        let box = Box<Value>()
        let start = DispatchTime.now()
        DispatchQueue(label: "km.redaction.backtracking").async {
            box.set(work())
            finished.signal()
        }
        guard finished.wait(timeout: .now() + timeLimit) == .success, let value = box.get() else { return nil }
        return (value, Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000_000)
    }
}
