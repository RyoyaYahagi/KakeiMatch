import Foundation

struct KMReconciledImportImpact: Equatable, Sendable {
    let profileId: UUID
    let affectedTransactionCount: Int
    let affectedSplitCount: Int

    var totalAffectedCount: Int { affectedTransactionCount + affectedSplitCount }
    var isAffected: Bool { totalAffectedCount > 0 }
}

enum KMReconciledImportDetector {
    /// Returns `true` only when no transaction or split has `reconciled == true` and at least one
    /// has `reconciled == false` (the signature of imports created before PR #596).
    static func needsProvenanceInspection(transactions: [KMTransaction]) -> Bool {
        var hasFalse = false
        for tx in transactions {
            if tx.reconciled == true { return false }
            if tx.reconciled == false { hasFalse = true }
            for split in tx.splits ?? [] {
                if split.reconciled == true { return false }
                if split.reconciled == false { hasFalse = true }
            }
        }
        return hasFalse
    }

    static func detectImpact(
        profileId: UUID,
        transactions: [KMTransaction],
        reconciledRootIds: Set<String>,
        reconciledSplitIds: Set<String>
    ) -> KMReconciledImportImpact? {
        var affectedTransactionCount = 0
        var affectedSplitCount = 0
        for tx in transactions {
            if reconciledRootIds.contains(tx.id), tx.reconciled == false {
                affectedTransactionCount += 1
            }
            for split in tx.splits ?? [] {
                if reconciledSplitIds.contains(split.id), split.reconciled == false {
                    affectedSplitCount += 1
                }
            }
        }
        let impact = KMReconciledImportImpact(
            profileId: profileId,
            affectedTransactionCount: affectedTransactionCount,
            affectedSplitCount: affectedSplitCount
        )
        return impact.isAffected ? impact : nil
    }
}

@MainActor struct KMReconciledImportNoticeStore {
    static let dismissedProfileIdKey = "km.backup.reconciledImportNotice.dismissedProfileId"

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func isDismissed(for profileId: UUID) -> Bool {
        defaults.string(forKey: Self.dismissedProfileIdKey) == profileId.uuidString
    }

    func dismiss(profileId: UUID) {
        defaults.set(profileId.uuidString, forKey: Self.dismissedProfileIdKey)
    }

    func clear() {
        defaults.removeObject(forKey: Self.dismissedProfileIdKey)
    }
}

struct KMReconciledProtectionNoticeCopy: Equatable, Sendable {
    let title: String
    let message: String
    let caution: String
    let actionTitle: String?
    let dismissTitle: String?

    static func reconciliation(affectedCount: Int) -> KMReconciledProtectionNoticeCopy {
        KMReconciledProtectionNoticeCopy(
            title: "照合済みの保護についてお知らせ",
            message: "以前の版で取り込んだバックアップのうち、照合済みの取引 \(affectedCount)件で上書きを防ぐ保護が外れています。家計簿のデータ自体は壊れていません。元のバックアップ（.kmb）を取り込み直すと保護が戻ります。",
            caution: "※ 取り込み直すと、初回取り込み後にこの端末で追加・変更した内容は置き換わります（元のデータに戻すこともできます）。",
            actionTitle: "バックアップと復元を開く",
            dismissTitle: "閉じる"
        )
    }

    static func backup(affectedCount: Int) -> KMReconciledProtectionNoticeCopy {
        KMReconciledProtectionNoticeCopy(
            title: "照合済みの保護を戻すには",
            message: "以前の版で取り込んだバックアップのうち、照合済みの取引 \(affectedCount)件で上書きを防ぐ保護が外れています。家計簿のデータ自体は壊れていません。下の「復元する」から元のバックアップ（.kmb）を選び直すと保護が戻ります。",
            caution: "※ 復元すると、初回取り込み後にこの端末で追加・変更した内容は引き継がれません。必要に応じて「変更前のデータに戻す」から1つ前の状態に戻せます。",
            actionTitle: nil,
            dismissTitle: nil
        )
    }
}
