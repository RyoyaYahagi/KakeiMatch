import Foundation

enum KMRecordKind: String, CaseIterable, Sendable {
    case expense, income, transfer
}

/// record-row.ts signedAmount: sign is taken from the integer, not the kind.
/// magnitude handles Int.min without overflow; no Double or locale-dependent currency spacing.
enum KMAmountFormatter {
    static func yen(_ value: Int) -> String {
        let digits = Array(String(value.magnitude))
        return "¥" + digits.enumerated().map { index, digit in
            (index > 0 && (digits.count - index).isMultiple(of: 3) ? "," : "") + String(digit)
        }.joined()
    }

    /// Text field display for an amount being typed: "¥" and grouping are added for display only,
    /// the stored value stays plain digits (see `digitsOnly`).
    static func editableYen(_ raw: String) -> String {
        let digits = digitsOnly(raw)
        guard !digits.isEmpty else { return "" }
        return "¥" + digits.enumerated().map { index, digit in
            (index > 0 && (digits.count - index).isMultiple(of: 3) ? "," : "") + String(digit)
        }.joined()
    }

    static func digitsOnly(_ raw: String) -> String {
        raw.filter { $0.isASCII && $0.isNumber }
    }

    static func signed(_ value: Int, kind: KMRecordKind) -> String {
        let sign = kind == .transfer ? "" : value < 0 ? "−" : "+"
        return sign + yen(value)
    }
}
