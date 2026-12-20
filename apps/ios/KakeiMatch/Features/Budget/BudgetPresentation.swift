import Foundation

/// 予算画面の編集対象。KMBudgetModel は UI 層で simulator なしの core ビルドに入らないため、
/// core 側の Presentation が参照できるようここに置き、KMBudgetModel.Mode は別名で公開する。
enum KMBudgetMode: Equatable { case `default`, monthly }

enum KMBudgetPresentation {
    static func groupedYenInput(_ input: String) -> String {
        guard !input.isEmpty, input.utf8.allSatisfy({ (48...57).contains($0) }) else { return input }
        let digits = Array(input)
        return digits.enumerated().map { index, digit in
            (index > 0 && (digits.count - index).isMultiple(of: 3) ? "," : "") + String(digit)
        }.joined()
    }

    static func parseYen(_ input: String, label: String) throws -> Int {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, let number = Double(value), number.isFinite, number >= 0,
              number.rounded(.towardZero) == number, number <= Double(KMYen.maxSafe) else {
            throw KMDataError.invalidData("\(label)は0円以上の整数で入力してください。")
        }
        let amount = Int(number)
        guard KMMonthlyBudgetSettings.validAmount(amount) else { throw KMDataError.invalidData("\(label)は0円以上の整数で入力してください。") }
        return amount
    }

    struct ResetConfirmation: Equatable {
        let title: String
        let message: String
        let confirmLabel: String
    }

    /// 戻す操作が消す範囲を明示する。基本予算の削除は月ごとの個別設定に、月ごとの戻しは基本予算に及ばない（clearingDefaultPlan / resettingMonthlyPlan の実挙動）。
    static func resetConfirmation(mode: KMBudgetMode, month: KMYearMonth) -> ResetConfirmation {
        switch mode {
        case .default:
            ResetConfirmation(
                title: "予算を未設定に戻しますか？",
                message: "毎月の基本予算（全体とカテゴリ別）を削除します。月ごとに変更した予算は残ります。",
                confirmLabel: "未設定に戻す")
        case .monthly:
            ResetConfirmation(
                title: "基本予算に戻しますか？",
                message: "\(monthLabel(month))だけ変更した予算（全体とカテゴリ別）を削除し、毎月の基本予算に戻します。",
                confirmLabel: "基本予算に戻す")
        }
    }

    static func monthLabel(_ month: KMYearMonth) -> String { "\(month.year)年\(month.month)月" }

    static func amountLine(budget: Int, spent: Int, remaining: Int, usageRatio: Decimal?) -> String {
        let remainingText = remaining < 0 ? "超過 \(KMAmountFormatter.yen(-remaining))" : "残り \(KMAmountFormatter.yen(remaining))"
        let ratioText = usageRatio.map { " · \(percentage($0))" } ?? ""
        return "\(signedYen(spent)) / \(KMAmountFormatter.yen(budget)) · \(remainingText)\(ratioText)"
    }

    private static func signedYen(_ amount: Int) -> String {
        "\(amount < 0 ? "−" : "")\(KMAmountFormatter.yen(amount))"
    }

    private static func percentage(_ ratio: Decimal) -> String {
        var tenths = ratio * 1_000
        var rounded = Decimal()
        NSDecimalRound(&rounded, &tenths, 0, .plain)
        let value = NSDecimalNumber(decimal: rounded).intValue
        let magnitude = abs(value)
        return "\(value < 0 ? "−" : "")\(magnitude / 10).\(magnitude % 10)%"
    }

    static func checkedSum(_ values: [Int]) throws -> Int {
        try values.reduce(0) { try KMYen.add($0, $1) }
    }
}
