import Foundation
import Testing
@testable import KakeiMatchCore

/// Temporary: prints wall-clock timings so a before/after can be read from the log. Removed before merge.
struct KMTmpHotPathBenchmark {
    private struct Row: Codable { var at: Date; var day: KMDate }

    @Test func printTimings() throws {
        let clock = ContinuousClock()
        let rows = (0..<20_000).map { Row(at: Date(timeIntervalSince1970: 1_700_000_000 + Double($0)), day: KMDate(rawValue: "2026-03-14")) }
        var encoded: [Data] = []
        let encode = try clock.measure { for row in rows { encoded.append(try KMJSON.encoder().encode(row)) } }
        let decode = try clock.measure { for data in encoded { _ = try KMJSON.decoder().decode(Row.self, from: data) } }
        var sink = 0
        let validate = clock.measure { for index in 0..<200_000 { sink += KMDate(rawValue: "2026-03-14").rawValue.count + index & 1 } }
        let day = KMDate(rawValue: "2026-03-14")
        let yearMonth = clock.measure { for _ in 0..<200_000 { sink += day.yearMonth.rawValue.count } }
        let calendar = clock.measure { for _ in 0..<20_000 { sink += KMDate(instant: Date(timeIntervalSince1970: 1_700_000_000)).rawValue.count } }
        print("KMBENCH encode20k=\(encode) decode20k=\(decode) dateValidate200k=\(validate) yearMonth200k=\(yearMonth) instant20k=\(calendar) sink=\(sink)")
    }
}
