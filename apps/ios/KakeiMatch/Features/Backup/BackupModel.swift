import Foundation
import Observation

/// Drives the backup/restore screen. All data access goes through the existing
/// `KMSQLiteStore` backup API: exportNativeBackup / importBackup / returnToPreviousProfile.
/// The model never writes household data itself and never bypasses backup validation.
@MainActor @Observable
final class KMBackupModel {
    private let noticeStore: KMReconciledImportNoticeStore
    private(set) var lastExportAt: Date?
    private(set) var lastBackupSavedAt: Date?
    private(set) var backupSizeEstimate: KMBackupSizeEstimate?
    private(set) var generations: [KMBackupGenerationSummary] = []
    private(set) var canRestorePrevious = false

    var switchableGenerations: [KMBackupGenerationSummary] {
        generations.filter { $0.role != .current }
    }
    var previousGeneration: KMBackupGenerationSummary? {
        generations.first { $0.role == .previous }
    }
    var nextOlderGeneration: KMBackupGenerationSummary? {
        generations.first { $0.role == .older }
    }
    private(set) var canRestoreOlder = false
    private(set) var isLoading = true
    private(set) var isWorking = false
    private(set) var exportedFileURL: URL?
    private(set) var exportStatus: String?
    private(set) var importStatus: String?
    private(set) var previousStatus: String?
    private(set) var reconciledImportImpact: KMReconciledImportImpact?
    /// nil when counts could not be read back; the restore itself still succeeded then.
    private(set) var restoreSummary: String?

    init(noticeStore: KMReconciledImportNoticeStore = KMReconciledImportNoticeStore()) {
        self.noticeStore = noticeStore
    }

    var reconciledProtectionNoticeCopy: KMReconciledProtectionNoticeCopy? {
        guard let impact = reconciledImportImpact else { return nil }
        return .backup(affectedCount: impact.totalAffectedCount)
    }

    func load(_ repositories: KMRepositories?) async {
        isLoading = true
        defer { isLoading = false }
        guard let repositories else {
            reconciledImportImpact = nil
            return
        }
        do {
            let settings = try await repositories.settings.settings()
            lastExportAt = settings.lastExportAt
            lastBackupSavedAt = settings.lastBackupSavedAt
            backupSizeEstimate = await repositories.backupStore?.backupSizeEstimate()
            generations = await repositories.backupStore?.backupGenerations() ?? []
            refreshProfileAvailability(repositories)
        } catch {
            exportStatus = "保存状況を確認できません。\(error.localizedDescription)"
        }
        reconciledImportImpact = await repositories.backupStore?.detectReconciledImportImpact()
    }

    /// Generates the backup and returns its file, which the screen hands straight to the share
    /// sheet. Returns nil (with `exportStatus` set) when nothing was generated.
    @discardableResult
    func export(_ repositories: KMRepositories?) async -> URL? {
        guard !isWorking else { return nil }
        guard let repositories, let store = repositories.backupStore else {
            exportStatus = KMBackupPresentation.storeUnavailable
            return nil
        }
        isWorking = true
        exportStatus = nil
        defer { isWorking = false }
        do {
            let generated = try await store.exportNativeBackup()
            let renamed = generated.deletingLastPathComponent()
                .appendingPathComponent(KMBackupPresentation.exportFileName(now: Date()))
            var output = generated
            if (try? FileManager.default.moveItem(at: generated, to: renamed)) != nil { output = renamed }
            if let previous = exportedFileURL, previous != output { try? FileManager.default.removeItem(at: previous) }
            exportedFileURL = output
            let settings = try? await repositories.settings.settings()
            lastExportAt = settings?.lastExportAt ?? Date()
            lastBackupSavedAt = settings?.lastBackupSavedAt
            backupSizeEstimate = await store.backupSizeEstimate()
            generations = await store.backupGenerations()
            exportStatus = KMBackupPresentation.exported
            return output
        } catch {
            exportStatus = KMBackupPresentation.exportFailure(error)
            return nil
        }
    }

    /// Records completion only when the iOS share/save sheet reports `completed == true` without error.
    /// Cancelling leaves `lastBackupSavedAt` untouched so the 30-day reminder is not suppressed.
    func handleShareCompletion(completed: Bool, error: (any Error)?, repositories: KMRepositories?, now: Date = Date()) async {
        if let error {
            exportStatus = KMBackupPresentation.exportFailure(error)
            return
        }
        guard completed else {
            exportStatus = KMBackupPresentation.shareCancelled
            return
        }
        guard let repositories else {
            exportStatus = KMBackupPresentation.shareCompleted
            return
        }
        do {
            var settings = try await repositories.settings.settings()
            settings.lastBackupSavedAt = now
            try await repositories.settings.saveSettings(settings)
            lastBackupSavedAt = now
            exportStatus = KMBackupPresentation.shareCompleted
        } catch {
            exportStatus = KMBackupPresentation.exportFailure(error)
        }
    }

    /// Restores a picked `.kmib`/`.kmb` file. The store validates the whole file and only
    /// switches the profile pointer after a verified readback; on failure the current
    /// household (and the active pointer) stay exactly as they were.
    @discardableResult
    func restore(from url: URL, repositories: KMRepositories?, confirmed: Bool) async -> Bool {
        guard confirmed else { return false }
        guard !isWorking else { return false }
        guard let repositories, let store = repositories.backupStore else {
            importStatus = KMBackupPresentation.storeUnavailable
            return false
        }
        isWorking = true
        importStatus = nil
        previousStatus = nil
        restoreSummary = nil
        defer { isWorking = false }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            try await store.importBackup(from: url)
            let settings = try? await repositories.settings.settings()
            lastExportAt = settings?.lastExportAt
            lastBackupSavedAt = settings?.lastBackupSavedAt
            backupSizeEstimate = await store.backupSizeEstimate()
            generations = await store.backupGenerations()
            refreshProfileAvailability(repositories)
            noticeStore.clear()
            reconciledImportImpact = await store.detectReconciledImportImpact()
            importStatus = KMBackupPresentation.restored
            restoreSummary = await summarizeRestored(store)
            return true
        } catch {
            importStatus = KMBackupPresentation.restoreFailure(error)
            return false
        }
    }

    @discardableResult
    func restorePrevious(_ repositories: KMRepositories?) async -> Bool {
        guard !isWorking else { return false }
        guard let repositories, let store = repositories.backupStore else {
            previousStatus = KMBackupPresentation.storeUnavailable
            return false
        }
        isWorking = true
        previousStatus = nil
        defer { isWorking = false }
        do {
            try await store.returnToPreviousProfile()
            let settings = try? await repositories.settings.settings()
            lastExportAt = settings?.lastExportAt
            lastBackupSavedAt = settings?.lastBackupSavedAt
            backupSizeEstimate = await store.backupSizeEstimate()
            generations = await store.backupGenerations()
            refreshProfileAvailability(repositories)
            noticeStore.clear()
            reconciledImportImpact = await store.detectReconciledImportImpact()
            previousStatus = KMBackupPresentation.previousRestored
            return true
        } catch {
            previousStatus = KMBackupPresentation.previousFailure(error)
            return false
        }
    }

    /// 変更前より古い世代へ戻す。戻す先も、今のデータも消さずに入れ替える。
    @discardableResult
    func restoreOlder(_ repositories: KMRepositories?) async -> Bool {
        guard !isWorking else { return false }
        guard let repositories, let store = repositories.backupStore else {
            previousStatus = KMBackupPresentation.storeUnavailable
            return false
        }
        isWorking = true
        previousStatus = nil
        defer { isWorking = false }
        do {
            try await store.returnToOlderProfile()
            let settings = try? await repositories.settings.settings()
            lastExportAt = settings?.lastExportAt
            lastBackupSavedAt = settings?.lastBackupSavedAt
            backupSizeEstimate = await store.backupSizeEstimate()
            generations = await store.backupGenerations()
            refreshProfileAvailability(repositories)
            noticeStore.clear()
            reconciledImportImpact = await store.detectReconciledImportImpact()
            previousStatus = KMBackupPresentation.olderRestored
            return true
        } catch {
            previousStatus = KMBackupPresentation.previousFailure(error)
            return false
        }
    }

    @discardableResult
    func switchGeneration(id: UUID, repositories: KMRepositories?) async -> Bool {
        guard !isWorking else { return false }
        guard let repositories, let store = repositories.backupStore else {
            previousStatus = KMBackupPresentation.storeUnavailable
            return false
        }
        isWorking = true
        previousStatus = nil
        defer { isWorking = false }
        do {
            try await store.switchToProfile(id: id)
            importStatus = nil
            restoreSummary = nil
            let settings = try? await repositories.settings.settings()
            lastExportAt = settings?.lastExportAt
            lastBackupSavedAt = settings?.lastBackupSavedAt
            backupSizeEstimate = await store.backupSizeEstimate()
            generations = await store.backupGenerations()
            refreshProfileAvailability(repositories)
            noticeStore.clear()
            reconciledImportImpact = await store.detectReconciledImportImpact()
            previousStatus = KMBackupPresentation.previousRestored
            return true
        } catch {
            previousStatus = KMBackupPresentation.previousFailure(error)
            return false
        }
    }

    /// Counts the profile that is now active. A transfer is stored as two rows, so only its outflow side counts.
    private func summarizeRestored(_ store: any KMHouseholdBackupStore) async -> String? {
        guard let rows = try? await store.transactions(matching: .init(limit: nil)),
              let receipts = try? await store.receipts() else { return nil }
        let records = rows.filter { $0.kind != .transfer || $0.amountYen < 0 }
        let scheduled = records.filter { KMRecurringScheduleService.isScheduleGenerated(importedId: $0.importedId) }.count
        return KMBackupPresentation.restoreSummary(transactionCount: records.count, scheduledCount: scheduled, receiptCount: receipts.count)
    }

    private func refreshProfileAvailability(_ repositories: KMRepositories) {
        canRestorePrevious = repositories.backupStore?.hasPreviousProfile ?? false
        canRestoreOlder = repositories.backupStore?.hasOlderProfile ?? false
    }
}
