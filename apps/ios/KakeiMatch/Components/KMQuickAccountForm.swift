import SwiftUI

struct KMQuickAccountForm: View {
    let bankOnly: Bool
    let select: (KMAccount) -> Void
    @Environment(\.repositories) private var repositories
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var type = KMAccountType.cash
    @State private var error: String?
    @State private var saving = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: KMSpacing.space3) {
                Text(bankOnly ? "入金先を追加" : "支払元を追加").font(KMTypography.heading)
                if !bankOnly {
                    Picker("種類", selection: $type) {
                        Text("現金").tag(KMAccountType.cash)
                        Text("カード").tag(KMAccountType.creditCard)
                        Text("銀行口座").tag(KMAccountType.bank)
                    }.pickerStyle(.segmented).accessibilityIdentifier("quickAccount.type")
                }
                Text("名前")
                TextField("名前", text: $name).textFieldStyle(.roundedBorder).accessibilityIdentifier("quickAccount.name")
                Text("読み取った内容はそのまま残ります。").font(KMTypography.note)
                if let error { Text(error).foregroundStyle(KMColor.danger) }
                Button("追加して選ぶ") { Task { await save() } }
                    .buttonStyle(KMButtonStyle(role: .primary)).accessibilityIdentifier("quickAccount.save")
                Button("やめる") { dismiss() }.buttonStyle(KMButtonStyle(role: .text))
                    .accessibilityIdentifier("quickAccount.cancel")
            }.padding().disabled(saving)
        }.interactiveDismissDisabled(saving).presentationDetents([.medium, .large])
    }

    private func save() async {
        guard !saving, let repositories else { return }
        saving = true
        defer { saving = false }
        let account = KMAccount(id: UUID().uuidString, name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                                accountType: bankOnly ? .bank : type)
        do {
            try await repositories.accounts.createAccount(account, startingBalanceYen: 0,
                                                           startingDate: KMDate(instant: repositories.currentDate))
            select(account)
            dismiss()
        } catch { self.error = error.localizedDescription }
    }
}
