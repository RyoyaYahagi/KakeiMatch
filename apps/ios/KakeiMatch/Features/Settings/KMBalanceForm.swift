import SwiftUI

extension KMAccount {
    var displayBalance: Int { accountType == .creditCard ? -balanceYen : balanceYen }
    var displayBalanceText: String { KMBalanceForm.yen(displayBalance) }
    var balanceHint: String {
        if displayBalance < 0 { return "残高がマイナスです。合わせてください" }
        return accountType == .creditCard ? "まだ支払っていない額" : "残高"
    }
}

struct KMBalanceForm: View {
    let account: KMAccount
    let apply: (Int) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var amount = ""

    static func parse(_ text: String) -> Int? {
        let normalized = text.precomposedStringWithCompatibilityMapping.replacingOccurrences(of: "−", with: "-")
            .filter { !$0.isWhitespace && !",¥円".contains($0) }
        guard let value = Int(normalized), (-KMYen.maxSafe...KMYen.maxSafe).contains(value) else { return nil }
        return value
    }

    nonisolated static func yen(_ amount: Int) -> String {
        "\(amount < 0 ? "−" : "")¥\(amount.magnitude.formatted())"
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: KMSpacing.space4) {
                Text("\(account.name)の残高を合わせる").font(KMTypography.heading)
                LabeledContent("アプリの金額", value: account.displayBalanceText)
                Text(account.accountType == .creditCard ? "まだ支払っていない額（円）" : "実際の金額（円）")
                TextField("0", text: $amount).textFieldStyle(.roundedBorder).keyboardType(.numbersAndPunctuation)
                    .accessibilityIdentifier("masters.account.actualBalance")
                let target = Self.parse(amount)
                let delta = target.flatMap { try? KMYen.add($0, -account.displayBalance) }
                LabeledContent("差額", value: delta.map { ($0 > 0 ? "+" : "") + Self.yen($0) } ?? "数字を入力してください")
                Text("差額は「残高の調整」として残ります。支出や収入の合計には入りません。").font(KMTypography.note)
                Button("この金額に合わせる") {
                    guard let target, delta != nil else { return }
                    apply(account.accountType == .creditCard ? -target : target)
                    dismiss()
                }.buttonStyle(KMButtonStyle(role: .primary)).disabled(delta == nil)
                    .accessibilityIdentifier("masters.account.applyBalance")
                Button("やめる") { dismiss() }.buttonStyle(KMButtonStyle(role: .text))
                    .accessibilityIdentifier("masters.account.cancelBalance")
            }.padding()
        }.presentationDetents([.medium, .large])
    }
}
