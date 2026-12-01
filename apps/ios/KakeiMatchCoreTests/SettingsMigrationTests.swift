import Foundation
import Testing
@testable import KakeiMatchCore

/// Settings written before the app-lock removal can still contain lock keys. `KMAppSettings`
/// ignores unknown keys, so an upgraded device must open the household instead of failing to
/// decode its stored settings.
struct SettingsMigrationTests {
    @Test func legacyScreenLockKeysInStoredSettingsAreIgnored() throws {
        let data = Data(#"""
        {"theme":"dark","lastExportAt":"2026-10-14T03:30:00.000Z","screenLockEnabled":true,"screenLockBiometric":true,"screenLockSecret":"synthetic-only"}
        """#.utf8)
        let settings = try KMJSON.decoder().decode(KMAppSettings.self, from: data)
        #expect(settings.theme == .dark)
        #expect(settings.lastExportAt == ISO8601DateFormatter().date(from: "2026-10-14T03:30:00Z"))
    }

    @Test func lockOnlySettingsFallBackToTheThemeAlreadyStored() throws {
        let data = Data(#"{"theme":"light","screenLock":{"enabled":true,"biometric":true}}"#.utf8)
        let settings = try KMJSON.decoder().decode(KMAppSettings.self, from: data)
        #expect(settings.theme == .light)
        #expect(settings.lastExportAt == nil)
    }

    @Test func statementProviderDefaultMigrationFlagIsTrueForNewAndFalseForSettingsStoredWithoutIt() throws {
        #expect(KMAppSettings().statementProviderDefaultMigrated == true)
        let legacy = try KMJSON.decoder().decode(KMAppSettings.self, from: Data(#"{"theme":"light"}"#.utf8))
        #expect(legacy.statementProviderDefaultMigrated == false)
        let migrated = try KMJSON.decoder().decode(KMAppSettings.self, from: Data(#"{"theme":"light","statementProviderDefaultMigrated":true}"#.utf8))
        #expect(migrated.statementProviderDefaultMigrated == true)
        let reloaded = try KMJSON.decoder().decode(KMAppSettings.self, from: try KMJSON.encoder().encode(KMAppSettings()))
        #expect(reloaded.statementProviderDefaultMigrated == true)
    }

    @Test func newSettingsDefaultToRequiringSamePaymentSourceForAutoMatch() {
        let settings = KMAppSettings()
        #expect(settings.requireSamePaymentSourceForAutoMatch == true)
        #expect(settings.requireSamePaymentSourceForAutoMatchDefaultMigrated == true)
    }

    @Test func missingAutoMatchKeyFallsBackToTrue() throws {
        let legacy = Data(#"{"theme":"dark"}"#.utf8)
        let decodedLegacy = try KMJSON.decoder().decode(KMAppSettings.self, from: legacy)
        #expect(decodedLegacy.requireSamePaymentSourceForAutoMatch == true)
        #expect(decodedLegacy.requireSamePaymentSourceForAutoMatchDefaultMigrated == true)
        #expect(decodedLegacy.theme == .dark)

        let migratedMissing = Data(#"{"theme":"light","requireSamePaymentSourceForAutoMatchDefaultMigrated":true}"#.utf8)
        let decodedMigrated = try KMJSON.decoder().decode(KMAppSettings.self, from: migratedMissing)
        #expect(decodedMigrated.requireSamePaymentSourceForAutoMatch == true)
        #expect(decodedMigrated.requireSamePaymentSourceForAutoMatchDefaultMigrated == true)
        #expect(decodedMigrated.theme == .light)
    }

    @Test func storedFalseMigratesOnceToTrueAndExplicitOffAfterMigrationIsPreserved() throws {
        let preMigration = Data(#"{"theme":"dark","requireSamePaymentSourceForAutoMatch":false}"#.utf8)
        let migrated = try KMJSON.decoder().decode(KMAppSettings.self, from: preMigration)
        #expect(migrated.requireSamePaymentSourceForAutoMatch == true)
        #expect(migrated.requireSamePaymentSourceForAutoMatchDefaultMigrated == true)
        #expect(migrated.theme == .dark)

        var turnedOff = migrated
        turnedOff.requireSamePaymentSourceForAutoMatch = false
        let encoded = try KMJSON.encoder().encode(turnedOff)
        let reloaded = try KMJSON.decoder().decode(KMAppSettings.self, from: encoded)
        #expect(reloaded.requireSamePaymentSourceForAutoMatch == false)
        #expect(reloaded.requireSamePaymentSourceForAutoMatchDefaultMigrated == true)
        #expect(reloaded.theme == .dark)
    }

    @Test func receiptMaskingDefaultsToOnForNewAndLegacySettings() throws {
        #expect(KMAppSettings().receiptMaskingEnabled == true)
        let legacy = try KMJSON.decoder().decode(KMAppSettings.self, from: Data(#"{"theme":"dark"}"#.utf8))
        #expect(legacy.receiptMaskingEnabled == true)
        let otherKeysOnly = try KMJSON.decoder().decode(KMAppSettings.self,
            from: Data(#"{"theme":"light","requireSamePaymentSourceForAutoMatchDefaultMigrated":true,"requireSamePaymentSourceForAutoMatch":false}"#.utf8))
        #expect(otherKeysOnly.receiptMaskingEnabled == true)
    }

    @Test func receiptMaskingOffSurvivesEncodeAndDecodeWithoutTouchingOtherSettings() throws {
        var settings = KMAppSettings()
        settings.theme = .dark
        settings.requireSamePaymentSourceForAutoMatch = false
        settings.receiptMaskingEnabled = false
        let reloaded = try KMJSON.decoder().decode(KMAppSettings.self, from: try KMJSON.encoder().encode(settings))
        #expect(reloaded.receiptMaskingEnabled == false)
        #expect(reloaded.theme == .dark)
        #expect(reloaded.requireSamePaymentSourceForAutoMatch == false)

        let explicitOn = try KMJSON.decoder().decode(KMAppSettings.self, from: Data(#"{"theme":"light","receiptMaskingEnabled":true}"#.utf8))
        #expect(explicitOn.receiptMaskingEnabled == true)
        let explicitOff = try KMJSON.decoder().decode(KMAppSettings.self, from: Data(#"{"theme":"light","receiptMaskingEnabled":false}"#.utf8))
        #expect(explicitOff.receiptMaskingEnabled == false)
    }
}
