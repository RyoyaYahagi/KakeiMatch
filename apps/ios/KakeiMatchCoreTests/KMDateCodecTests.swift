import Foundation
import Testing
@testable import KakeiMatchCore

/// Characterization of the date validation and ISO8601 codec that the data layer sits on.
/// These pass on the previous regex/per-call-formatter implementation too; they pin behavior across the optimization.
struct KMDateCodecTests {
    @Test(arguments: ["2026-03-14", "2024-02-29", "2000-02-29", "0001-01-01", "9999-12-31", "2026-04-30"])
    func acceptsRealCalendarDays(_ value: String) throws {
        #expect(try KMDate(value).rawValue == value)
    }

    @Test(arguments: [
        "", "2026-3-14", "2026/03/14", "2026-03-14\n", " 2026-03-14", "2026-03-1４", "２０２６-03-14",
        "2026-13-01", "2026-00-10", "2026-02-29", "1900-02-29", "2026-04-31", "2026-03-00", "2026-03-32", "0000-01-01", "2026-03-1a",
    ])
    func rejectsInvalidDays(_ value: String) {
        #expect(throws: KMDataError.self) { try KMDate(value) }
    }

    @Test(arguments: ["2026-03", "0001-12", "9999-01"])
    func acceptsYearMonths(_ value: String) throws {
        #expect(try KMYearMonth(value).rawValue == value)
    }

    @Test(arguments: ["", "2026-3", "2026-13", "2026-00", "0000-05", "2026-03\n", "2026/03", "２０２６-03", "2026-0a"])
    func rejectsInvalidYearMonths(_ value: String) {
        #expect(throws: KMDataError.self) { try KMYearMonth(value) }
    }

    @Test func yearMonthOfADayIsItsPrefixAndLeapMonthsHaveTheirLastDay() throws {
        #expect(try KMDate("2026-03-14").yearMonth == KMYearMonth("2026-03"))
        #expect(try KMYearMonth("2024-02").lastDay.rawValue == "2024-02-29")
        #expect(try KMYearMonth("2100-02").lastDay.rawValue == "2100-02-28")
    }

    @Test func instantUsesTokyoCalendarDay() {
        // 15:00Z is midnight in Asia/Tokyo, so the day flips at exactly that instant.
        #expect(KMDate(instant: Date(timeIntervalSince1970: 1_773_500_400)).rawValue == "2026-03-15")
        #expect(KMDate(instant: Date(timeIntervalSince1970: 1_773_500_399)).rawValue == "2026-03-14")
    }

    @Test func decodesFractionalPlainAndOffsetTimestampsToTheSameInstant() throws {
        let decode = { (text: String) throws -> Date in try KMJSON.decoder().decode(Date.self, from: Data("\"\(text)\"".utf8)) }
        let plain = try decode("2026-10-03T01:02:03Z")
        #expect(try decode("2026-10-03T10:02:03+09:00") == plain)
        #expect(try decode("2026-10-03T01:02:03.500Z").timeIntervalSince(plain) == 0.5)
        #expect(throws: KMDataError.self) { try decode("2026-10-03") }
    }

    @Test func encodesUTCWithMilliseconds() throws {
        let date = Date(timeIntervalSince1970: 1_790_000_000.25)
        let text = String(decoding: try KMJSON.encoder().encode(["at": date]), as: UTF8.self)
        #expect(text == #"{"at":"2026-09-21T14:13:20.250Z"}"#)
    }

    @Test func sharedFormattersAreSafeAcrossThreads() async throws {
        let date = Date(timeIntervalSince1970: 1_790_000_000.25)
        let results = await withTaskGroup(of: Bool.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    for _ in 0..<500 {
                        guard let data = try? KMJSON.encoder().encode(["at": date]),
                              let back = try? KMJSON.decoder().decode([String: Date].self, from: data),
                              back["at"] == date else { return false }
                    }
                    return true
                }
            }
            return await group.reduce(into: [Bool]()) { $0.append($1) }
        }
        #expect(results.allSatisfy { $0 })
    }
}
