import Foundation

// TS: apps/pwa/src/theme-settings.ts / apps/pwa/index.html kakeimatch-theme.
enum KMThemePreference: String, Codable, CaseIterable, Sendable { case system, light, dark }

// TS: apps/pwa/src/theme-settings.ts and src/lib/local-backup-format.ts settings:backup (separate stores in PWA).
/// Device appearance is not household backup/sync data. No Cloud credentials here.
struct KMAppSettings: Codable, Equatable, Sendable {
    var theme: KMThemePreference = .system
    var lastExportAt: Date? = nil
    /// On (the default) limits automatic matches to pairs whose payment sources agree. Off keeps the legacy behavior.
    var requireSamePaymentSourceForAutoMatch = true
    /// Marks whether this household has already applied the one-time default migration to `true`.
    var requireSamePaymentSourceForAutoMatchDefaultMigrated = true
    /// Marks whether the one-time `statementProvider` default (from the account name) has been applied to existing accounts.
    /// A new household has nothing to migrate, so it starts `true`; settings stored before the key existed decode as `false`.
    var statementProviderDefaultMigrated = true
    /// On (the default) runs the on-device masking check before a receipt photo is sent for AI reading.
    /// Off skips the check and sends the photo as is. Device-local like `theme`: not carried by backups.
    var receiptMaskingEnabled = true
}

extension KMAppSettings {
    /// Settings stored before the default switched to `true` have no migration marker; they migrate
    /// once to `true` (even if they stored the previous default `false`). Once migrated, explicit
    /// `false` is preserved across reloads. Missing setting keys also fall back to `true`.
    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        theme = try container.decodeIfPresent(KMThemePreference.self, forKey: .theme) ?? .system
        lastExportAt = try container.decodeIfPresent(Date.self, forKey: .lastExportAt)
        let migrated = try container.decodeIfPresent(Bool.self, forKey: .requireSamePaymentSourceForAutoMatchDefaultMigrated) ?? false
        if migrated {
            requireSamePaymentSourceForAutoMatch = try container.decodeIfPresent(Bool.self, forKey: .requireSamePaymentSourceForAutoMatch) ?? true
        } else {
            requireSamePaymentSourceForAutoMatch = true
        }
        requireSamePaymentSourceForAutoMatchDefaultMigrated = true
        statementProviderDefaultMigrated = try container.decodeIfPresent(Bool.self, forKey: .statementProviderDefaultMigrated) ?? false
        receiptMaskingEnabled = try container.decodeIfPresent(Bool.self, forKey: .receiptMaskingEnabled) ?? true
    }

    /// Household-synced projection of `KMAppSettings` with device-local fields
    /// (`theme`, `receiptMaskingEnabled`) pinned to canonical defaults so that
    /// `SDSingletonState("settings")` never carries or diffs device-local state.
    var syncedHouseholdSettings: KMAppSettings {
        var copy = self
        copy.theme = .system
        copy.receiptMaskingEnabled = true
        return copy
    }

    func hasSyncedHouseholdChanges(comparedTo other: KMAppSettings) -> Bool {
        syncedHouseholdSettings != other.syncedHouseholdSettings
    }

    func hasDeviceLocalChanges(comparedTo other: KMAppSettings) -> Bool {
        theme != other.theme || receiptMaskingEnabled != other.receiptMaskingEnabled
    }
}
