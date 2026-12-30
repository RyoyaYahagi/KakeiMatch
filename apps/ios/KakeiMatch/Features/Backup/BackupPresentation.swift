import Foundation

/// PWA backup/restore copy, ordering, and date formatting without view or storage access.
/// Screens the iOS-only `.kmib` backup in place of the PWA `.kmb` export; the PWA file can
/// still be imported here. See apps/pwa/src/local-backup-ui.ts.
enum KMBackupPresentation {
    static let title = "バックアップと復元"
    static let exportButton = "バックアップを書き出す"
    static let restoreButton = "復元する"
    static let previousButton = "変更前のデータに戻す"
    static let olderButton = "さらに前のデータに戻す"
    static let aboutSummary = "バックアップについて"
    static let noExport = "まだバックアップを書き出していません。"
    static let noSavedBackup = "まだ保存操作の完了を確認していません。"
    static let processing = "処理しています。この画面を閉じずにお待ちください。"
    static let exported = "バックアップを生成しました。共有画面からFilesなどへ保存してください。"
    static let shareCompleted = "共有・保存の操作を完了しました。保存先にファイルが残っているか確認してください。"
    static let shareCancelled = "保存がキャンセルされました。通知の基準日時は更新していません。"
    static let restored = "バックアップを復元しました。"
    static let previousRestored = "変更前のデータに戻しました。"
    static let olderRestored = "さらに前のデータに戻しました。"
    static let storeUnavailable = "端末の保存領域を開けませんでした。アプリを開き直してください。"

    /// Empty-state copy and the exact PWA format: toLocaleString('ja-JP', { timeZone: 'Asia/Tokyo' }).
    static let exportedContent = "書き出す内容：家計簿の取引・支払元・カテゴリ、レシートの確認値と解析情報、明細の取込情報と取引行、照合結果と判断・再試行状態、店舗の対応・端末設定、残っている画像とCSV原本。削除済みの原本は含まれません。アカウント・ログイン情報・AI利用量・支払情報は含みません。"
    static let formatNotice = "iOS用バックアップは暗号化されていない .kmib ファイルです。Filesなどへ保存し、他人に渡さないでください。生成日時はファイルを作った日時、保存操作の完了日時は共有画面で操作が終わった日時です。保存先のアプリやクラウドへの永続保存まではアプリ側で保証できません。"
    static let iosOnlyNotice = "iOS用バックアップは、iOSのKakeiMatchでのみ復元できます。PWA（ブラウザー版）へは取り込めません。PWAのバックアップ（.kmb）は、この画面から取り込めます。"
    static let restoreNotice = "読み込みは新しい家計データとして復元します。現在のデータと合併しません。復元に成功した後に切り替え、元のデータも端末に残します。ほかのタブでの家計操作を終えてから実行してください。"
    static let restoreFormats = "復元できるファイルは、iOS用バックアップ（.kmib）とPWAのバックアップ（.kmb）です。壊れたファイルや未対応の形式は取り込まず、現在の家計データも変更しません。"
    static let storageTitle = "保存先"
    static let storageDevice = "この端末"
    static let storageDescription = "家計簿・レシート・明細・照合結果は、この端末に保存されています。"
    static let storageCloud = "家計データはCloudflareに保存しません。AIアカウントの認証や利用枠の情報はCloudflareで管理します。AIを利用する場合だけ、処理に必要な情報をAIサービスへ送信します。"
    static let storageRisk = "端末の紛失やアプリの削除で、家計データが失われることがあります。バックアップを別の場所に保存してください。"

    static let restoreConfirm = "バックアップを新しい保存先へ復元し、成功後に切り替えますか？元の家計データは端末に残ります。"
    static let previousConfirm = "変更前のデータに戻しますか？現在のデータも端末に残ります。"
    static let olderConfirm = "さらに前のデータに戻しますか？現在のデータも端末に残り、「変更前のデータに戻す」で戻せます。"

    static func generationTimestampText(_ date: Date?) -> String {
        guard let date else { return "日時不明" }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ja_JP")
        formatter.timeZone = TimeZone(identifier: "Asia/Tokyo")
        formatter.dateFormat = "yyyy/M/d H:mm"
        return formatter.string(from: date)
    }

    static func generationRowText(_ generation: KMBackupGenerationSummary) -> String {
        "\(generationTimestampText(generation.lastUpdatedAt)) · 取引 \(generation.transactionCount)件 · レシート \(generation.receiptCount)件"
    }

    static func switchConfirm(to generation: KMBackupGenerationSummary?) -> String {
        guard let generation else { return previousConfirm }
        let when = generation.lastUpdatedAt.map { "\(generationTimestampText($0)) のデータ" } ?? "選択したデータ"
        return "\(when)（取引 \(generation.transactionCount)件・レシート \(generation.receiptCount)件）に切り替えますか？現在のデータも端末に残ります。"
    }

    static func previousConfirm(target: KMBackupGenerationSummary?) -> String {
        guard let target else { return previousConfirm }
        let when = target.lastUpdatedAt.map { "\(generationTimestampText($0)) のデータ" } ?? "変更前のデータ"
        return "\(when)（取引 \(target.transactionCount)件・レシート \(target.receiptCount)件）に戻しますか？現在のデータも端末に残ります。"
    }

    static func olderConfirm(target: KMBackupGenerationSummary?) -> String {
        guard let target else { return olderConfirm }
        let when = target.lastUpdatedAt.map { "\(generationTimestampText($0)) のデータ" } ?? "さらに前のデータ"
        return "\(when)（取引 \(target.transactionCount)件・レシート \(target.receiptCount)件）に切り替えますか？現在のデータも端末に残ります。"
    }

    /// 変更前のデータが既にあるとき、復元でそれが押し出されることを先に伝える。
    /// 「元の家計データは端末に残ります」だけでは、2回目の復元で最初のデータも残るかが読み取れない。
    static func restoreConfirm(hasPreviousProfile: Bool) -> String {
        guard hasPreviousProfile else { return restoreConfirm }
        return "バックアップを新しい保存先へ復元し、成功後に切り替えますか？今のデータは「変更前のデータ」として、今の「変更前のデータ」は「さらに前のデータ」として端末に残り、どれも戻せます。"
    }

    /// 復元後に実際に読み戻した件数だけを出す。定期の自動登録は手入力・取り込みと分けて数える。
    static func restoreSummary(transactionCount: Int, scheduledCount: Int, receiptCount: Int) -> String {
        let other = max(0, transactionCount - scheduledCount)
        return "復元した内容：取引 \(transactionCount)件（手入力・取り込み \(other)件、定期の自動登録 \(scheduledCount)件）、レシート \(receiptCount)件。"
    }

    static func lastExportText(_ date: Date?) -> String {
        guard let date else { return noExport }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ja_JP")
        formatter.timeZone = TimeZone(identifier: "Asia/Tokyo")
        formatter.dateFormat = "yyyy/M/d H:mm:ss"
        return "最終書き出し生成日時：\(formatter.string(from: date))（日本時間）"
    }

    static func lastSavedText(_ date: Date?) -> String {
        guard let date else { return noSavedBackup }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ja_JP")
        formatter.timeZone = TimeZone(identifier: "Asia/Tokyo")
        formatter.dateFormat = "yyyy/M/d H:mm:ss"
        return "最終保存操作の完了日時：\(formatter.string(from: date))（日本時間）"
    }

    static func sizeSummaryText(_ estimate: KMBackupSizeEstimate) -> String {
        let current = formatMegabytes(estimate.estimatedTotalBytes)
        let limit = formatMegabytes(estimate.maxTotalBytes)
        if estimate.isOverLimit {
            return "現在のバックアップ目安容量：\(current)（上限 \(limit) を超えています。不要なレシート写真を整理してください）"
        }
        let remaining = formatMegabytes(estimate.remainingBytes)
        return "現在のバックアップ目安容量：\(current)（上限 \(limit)・残り約 \(remaining)）"
    }

    private static func formatMegabytes(_ bytes: Int) -> String {
        if bytes < 1024 * 1024 {
            let kb = max(1, (bytes + 1023) / 1024)
            return "\(kb) KB"
        }
        let mb = Double(bytes) / (1024.0 * 1024.0)
        return String(format: mb >= 10 ? "%.0f MB" : "%.1f MB", mb)
    }

    /// PWA: `KakeiMatch-${new Date().toISOString().replace(/[:.]/g, '-')}.kmb`.
    static func exportFileName(now: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd'T'HH-mm-ss-SSS'Z'"
        return "KakeiMatch-\(formatter.string(from: now)).kmib"
    }

    static func exportFailure(_ error: Error) -> String {
        userFacingFailure(error)
    }

    static func restoreFailure(_ error: Error) -> String {
        userFacingFailure(error)
    }

    static func previousFailure(_ error: Error) -> String {
        userFacingFailure(error)
    }

    static func importFailure(_ error: Error) -> String {
        userFacingFailure(error)
    }

    /// Matches the PWA's rule: show Japanese domain errors, but hide low-level system errors.
    private static func userFacingFailure(_ error: Error) -> String {
        let message = error.localizedDescription
        return message.range(of: "[ぁ-んァ-ヶ一-龠]", options: .regularExpression) != nil
            ? message
            : "処理に失敗しました。元のデータを確認してください。"
    }
}
