import Foundation

// TS: src/lib/local-backup-format.ts date / apps/pwa/src/local-monthly-dashboard.ts monthEnd.
/// A Gregorian calendar day in Asia/Tokyo, never an instant or a device-local Date.
struct KMDate: RawRepresentable, Codable, Hashable, Comparable, Sendable, CustomStringConvertible {
    let rawValue: String
    init(rawValue: String) { precondition(Self.isValid(rawValue), "Invalid calendar day"); self.rawValue = rawValue }
    init(_ value: String) throws {
        guard Self.isValid(value) else { throw KMDataError.invalidData("日付が不正です。") }
        rawValue = value
    }
    init(instant: Date) {
        let parts = Self.calendar.dateComponents([.year, .month, .day], from: instant)
        rawValue = String(format: "%04d-%02d-%02d", parts.year!, parts.month!, parts.day!)
    }
    // Built once: Calendar/TimeZone construction dominated list screens that convert thousands of instants.
    static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = Locale(identifier: "en_US_POSIX")
        calendar.timeZone = TimeZone(identifier: "Asia/Tokyo")!
        return calendar
    }()
    // The prefix of an already validated day is a valid year-month, so skip the second validation.
    var yearMonth: KMYearMonth { KMYearMonth(validated: String(rawValue.prefix(7))) }
    var description: String { rawValue }
    static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
    init(from decoder: any Decoder) throws { try self.init(decoder.singleValueContainer().decode(String.self)) }
    func encode(to encoder: any Encoder) throws { var container = encoder.singleValueContainer(); try container.encode(rawValue) }
    // Byte-wise instead of a regular expression: this runs for every decoded row and was a hot spot.
    private static func isValid(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        guard bytes.count == 10, bytes[4] == 0x2D, bytes[7] == 0x2D else { return false }
        func digits(_ range: Range<Int>) -> Int? {
            var number = 0
            for byte in bytes[range] {
                guard (0x30...0x39).contains(byte) else { return nil }
                number = number * 10 + Int(byte - 0x30)
            }
            return number
        }
        guard let year = digits(0..<4), let month = digits(5..<7), let day = digits(8..<10),
              year != 0, (1...12).contains(month) else { return false }
        return (1...KMYearMonth.daysIn(year: year, month: month)).contains(day)
    }
}

// TS: src/lib/actual-ledger.ts ActualMonthlySummary.yearMonth / local-monthly-dashboard.ts shiftMonth.
struct KMYearMonth: RawRepresentable, Codable, Hashable, Comparable, Sendable, CustomStringConvertible {
    let rawValue: String
    init(rawValue: String) { precondition(Self.isValid(rawValue), "Invalid year-month"); self.rawValue = rawValue }
    fileprivate init(validated rawValue: String) { self.rawValue = rawValue }
    init(_ value: String) throws {
        guard Self.isValid(value) else { throw KMDataError.invalidData("年月が不正です。") }
        rawValue = value
    }
    var year: Int { Int(rawValue.prefix(4))! }
    var month: Int { Int(rawValue.suffix(2))! }
    var daysInMonth: Int { Self.daysIn(year: year, month: month) }
    static func daysIn(year: Int, month: Int) -> Int {
        let leap = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)
        return [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31][month - 1]
    }
    var firstDay: KMDate { KMDate(rawValue: rawValue + "-01") }
    var lastDay: KMDate { KMDate(rawValue: rawValue + String(format: "-%02d", daysInMonth)) }
    func shifted(by offset: Int) -> Self {
        let (total, overflow) = (year * 12 + month - 1).addingReportingOverflow(offset)
        guard !overflow, total >= 12, total < 120000 else { return self }
        return Self(rawValue: String(format: "%04d-%02d", total / 12, total % 12 + 1))
    }
    var description: String { rawValue }
    static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
    init(from decoder: any Decoder) throws { try self.init(decoder.singleValueContainer().decode(String.self)) }
    func encode(to encoder: any Encoder) throws { var container = encoder.singleValueContainer(); try container.encode(rawValue) }
    private static func isValid(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        guard bytes.count == 7, bytes[4] == 0x2D else { return false }
        let isDigit = { (byte: UInt8) in (0x30...0x39).contains(byte) }
        guard bytes[0..<4].allSatisfy(isDigit), isDigit(bytes[5]), isDigit(bytes[6]) else { return false }
        let month = Int(bytes[5] - 0x30) * 10 + Int(bytes[6] - 0x30)
        return (1...12).contains(month) && bytes[0..<4] != [0x30, 0x30, 0x30, 0x30]
    }
}

// Swift boundary errors; no TS serialized equivalent (repository/service failures).
enum KMDataError: Error, Equatable, LocalizedError, Sendable {
    case invalidData(String), amountOverflow, notFound(String), unsupported(String), staleProfile, staleRevision, migratedToSwiftData
    var errorDescription: String? {
        switch self {
        case .invalidData(let message), .notFound(let message), .unsupported(let message): message
        case .amountOverflow: "金額を安全に計算できません。"
        case .staleProfile: "別の画面で家計データが切り替わりました。再読み込みしてから操作してください。変更内容は保存されていません。"
        case .staleRevision: "別の操作または同期で家計データが更新されました。再読み込みしてから操作してください。変更内容は保存されていません。"
        case .migratedToSwiftData: "家計データは新しい保存形式へ移行済みのため、旧データベースには保存できません。アプリを再起動してから操作してください。変更内容は保存されていません。"
        }
    }
}

/// Preserve the PWA Number.isSafeInteger boundary even on 64-bit Swift Int.
enum KMYen {
    static let maxSafe = 9_007_199_254_740_991
    static func checked(_ amount: Int) throws -> Int {
        guard amount >= -maxSafe, amount <= maxSafe else { throw KMDataError.amountOverflow }
        return amount
    }
    static func add(_ lhs: Int, _ rhs: Int) throws -> Int {
        _ = try checked(lhs); _ = try checked(rhs)
        let (sum, overflow) = lhs.addingReportingOverflow(rhs)
        guard !overflow else { throw KMDataError.amountOverflow }
        return try checked(sum)
    }
}

/// ISO8601DateFormatter is expensive to create and was built once per date, which made decoding a ledger cost seconds.
/// The lock keeps the shared instances safe across the store's concurrent readers.
private final class KMISO8601Codec: @unchecked Sendable {
    static let shared = KMISO8601Codec()
    private let lock = NSLock()
    private let fractional: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
    private let plain: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()
    private let utcFractional: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter
    }()
    func date(from value: String) -> Date? {
        lock.lock(); defer { lock.unlock() }
        return fractional.date(from: value) ?? plain.date(from: value)
    }
    func string(from date: Date) -> String {
        lock.lock(); defer { lock.unlock() }
        return utcFractional.string(from: date)
    }
}

/// PWA timestamps accept ISO8601 offsets, with or without fractional seconds. Never use JSONDecoder's numeric Date default.
enum KMJSON {
    static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let value = try decoder.singleValueContainer().decode(String.self)
            guard let date = KMISO8601Codec.shared.date(from: value) else { throw KMDataError.invalidData("日時が不正です。") }
            return date
        }
        return decoder
    }
    static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .custom { value, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(KMISO8601Codec.shared.string(from: value))
        }
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }
}
