import SwiftUI

/// 画面を離れる操作（タブ切替・キャンセル・入力の差し替え）が、未保存の作業を黙って捨てないための確認の種類。
enum KMLeaveBlocker: Equatable {
    /// 登録前の入力画面（支出・収入・振替・給与）に入力が残っている。
    case entryDraft
    /// 記録詳細で編集した内容が保存されていない。
    case recordEdit
    case budgetDraft

    var title: String {
        switch self {
        case .entryDraft: "入力した内容は消えます。破棄しますか？"
        case .recordEdit: "変更が保存されていません"
        case .budgetDraft: "予算の入力を破棄しますか？"
        }
    }

    var message: String {
        switch self {
        case .entryDraft: "まだ登録していません。破棄すると元に戻せません。"
        case .recordEdit: "保存せずに戻ると、編集した内容は消えます。"
        case .budgetDraft: "入力を破棄しても、保存済みの予算は変わりません。"
        }
    }
}

/// 画面の外（AppShell）から、いま表示中の画面に「離れると失われる作業があるか」を聞くための窓口。
///
/// 画面ごとのモデルは各 View が `@State` で持っていて、AppShell からは見えない。AppShell が所有者を
/// 差し替えて持ち上げるより、View が自分の判定を登録し、離れる操作の時点で AppShell が問い合わせるほうが
/// 既存の画面構成を崩さずに済む。値を押し上げる方式（フラグの同期）にしていないのは、画面が消える
/// タイミングと次の画面が現れるタイミングの前後関係に依存して古いフラグが残るのを避けるため。
@MainActor
final class KMUnsavedWork {
    private var entryChecks: [KMEntryDestination: @MainActor () -> Bool] = [:]
    private struct RecordEditHooks {
        let isDirty: @MainActor () -> Bool
        let save: @MainActor () async -> Bool
    }
    private var recordEdit: RecordEditHooks?
    private var budgetEdit: (id: UUID, isDirty: @MainActor () -> Bool)?

    /// 入力画面が現れるたびに、その画面のモデルを指す判定で上書きする。
    /// 画面ごと（destination ごと）に持つので、判定を登録しない画面（レシート）に前の画面の判定が混ざらない。
    func registerEntry(_ destination: KMEntryDestination, isDirty: @escaping @MainActor () -> Bool) {
        entryChecks[destination] = isDirty
    }

    func registerRecordEdit(isDirty: @escaping @MainActor () -> Bool, save: @escaping @MainActor () async -> Bool) {
        recordEdit = RecordEditHooks(isDirty: isDirty, save: save)
    }

    func registerBudgetEdit(id: UUID, isDirty: @escaping @MainActor () -> Bool) {
        budgetEdit = (id, isDirty)
    }

    func unregisterBudgetEdit(id: UUID) {
        if budgetEdit?.id == id { budgetEdit = nil }
    }

    func hasUnsavedEntry(_ entry: KMEntryDestination?) -> Bool {
        guard let entry else { return false }
        return entryChecks[entry]?() == true
    }

    /// `entry` は現在開いている入力画面。`recordsVisible` は記録タブの詳細が実際に画面にあって、
    /// かつこの操作でそこから離れるとき。どちらも呼び出し側が現在の画面状態から決める。
    func blocker(entry: KMEntryDestination?, recordsVisible: Bool, settingsVisible: Bool = false) -> KMLeaveBlocker? {
        if hasUnsavedEntry(entry) { return .entryDraft }
        if recordsVisible, recordEdit?.isDirty() == true { return .recordEdit }
        if settingsVisible, budgetEdit?.isDirty() == true { return .budgetDraft }
        return nil
    }

    /// 保存して未保存の編集が残らなかったときだけ true。失敗は記録画面側のエラー表示に出る。
    func saveRecordEdit() async -> Bool {
        guard let recordEdit else { return false }
        return await recordEdit.save()
    }
}

private struct KMUnsavedWorkKey: EnvironmentKey {
    static let defaultValue: KMUnsavedWork? = nil
}

extension EnvironmentValues {
    /// 未設定のとき（プレビューや単体表示）は確認なしで動く。AppShell だけが注入する。
    var unsavedWork: KMUnsavedWork? {
        get { self[KMUnsavedWorkKey.self] }
        set { self[KMUnsavedWorkKey.self] = newValue }
    }
}
