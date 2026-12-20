import Foundation
import SwiftData

// MARK: - Schema & CloudKit-gated ModelConfiguration Factory

enum KMSwiftDataSchema {
    static let syncModels: [any PersistentModel.Type] = [
        SDHouseholdMeta.self,
        SDAccount.self,
        SDCategoryGroup.self,
        SDCategory.self,
        SDPayee.self,
        SDTransaction.self,
        SDReceipt.self,
        SDReceiptDraft.self,
        SDStatementImport.self,
        SDStatementTransaction.self,
        SDReconciliationRun.self,
        SDReconciliationResolution.self,
        SDSuspectedStatement.self,
        SDRecurringTransaction.self,
        SDPayrollRecord.self,
        SDCategoryLearningRule.self,
        SDCategoryRuleOverride.self,
        SDSingletonState.self,
        SDArtifact.self,
    ]

    static let localModels: [any PersistentModel.Type] = [
        SDLocalDeviceSettings.self,
        SDProvenance.self,
    ]

    static var syncSchema: Schema { Schema(syncModels) }
    static var localSchema: Schema { Schema(localModels) }
    static var combinedSchema: Schema { Schema(syncModels + localModels) }

    static let syncStoreFileName = "household-sync.store"
    static let localStoreFileName = "household-local.store"
}

extension KMCloudKitGate {
    /// Sole factory for creating `household-sync` `ModelConfiguration`.
    /// Enforces `cloudKitDatabase: .none` unless every gate condition passes.
    static func makeSyncConfiguration(
        storeDirectory: URL,
        role: KMCloudKitStoreRole = .householdSync,
        state: KMStorageState,
        policy: KMCloudKitPolicy
    ) -> ModelConfiguration {
        let decision = resolve(role: role, state: state, policy: policy)
        let url = storeDirectory.appendingPathComponent(KMSwiftDataSchema.syncStoreFileName)
        switch decision {
        case .none:
            return ModelConfiguration(
                KMCloudKitStoreRole.householdSync.rawValue,
                schema: KMSwiftDataSchema.syncSchema,
                url: url,
                cloudKitDatabase: .none
            )
        case .privateContainer(let containerID):
            return ModelConfiguration(
                KMCloudKitStoreRole.householdSync.rawValue,
                schema: KMSwiftDataSchema.syncSchema,
                url: url,
                cloudKitDatabase: .private(containerID)
            )
        }
    }

    /// Sole factory for creating `household-local` `ModelConfiguration`.
    /// Always enforces `cloudKitDatabase: .none` regardless of policy or storage state.
    static func makeLocalConfiguration(storeDirectory: URL) -> ModelConfiguration {
        let url = storeDirectory.appendingPathComponent(KMSwiftDataSchema.localStoreFileName)
        return ModelConfiguration(
            KMCloudKitStoreRole.householdLocal.rawValue,
            schema: KMSwiftDataSchema.localSchema,
            url: url,
            cloudKitDatabase: .none
        )
    }
}

// MARK: - household-sync Models (CloudKit-compatible: no @Attribute(.unique), all non-Optional have defaults)

@Model final class SDHouseholdMeta {
    var recordId: String = "meta"
    var budgetId: String = ""
    var revision: Int = 0
    var revisionToken: String = ""
    var schemaVersion: Int = 4
    var legacyProfileId: String? = nil
    var updatedAt: Date = Date()

    init(
        recordId: String = "meta",
        budgetId: String = "",
        revision: Int = 0,
        revisionToken: String = "",
        schemaVersion: Int = 4,
        legacyProfileId: String? = nil,
        updatedAt: Date = Date()
    ) {
        self.recordId = recordId
        self.budgetId = budgetId
        self.revision = revision
        self.revisionToken = revisionToken
        self.schemaVersion = schemaVersion
        self.legacyProfileId = legacyProfileId
        self.updatedAt = updatedAt
    }
}

@Model final class SDAccount {
    var recordId: String = ""
    var ordinal: Int = 0
    var name: String = ""
    var closed: Bool = false
    var accountTypeRaw: String = KMAccountType.other.rawValue
    var balanceYen: Int = 0
    var statementProviderRaw: String? = nil
    var offbudget: Bool? = nil
    var domainUpdatedAt: Date? = nil
    var updatedAt: Date = Date()

    init(
        recordId: String = "",
        ordinal: Int = 0,
        name: String = "",
        closed: Bool = false,
        accountTypeRaw: String = KMAccountType.other.rawValue,
        balanceYen: Int = 0,
        statementProviderRaw: String? = nil,
        offbudget: Bool? = nil,
        domainUpdatedAt: Date? = nil,
        updatedAt: Date = Date()
    ) {
        self.recordId = recordId
        self.ordinal = ordinal
        self.name = name
        self.closed = closed
        self.accountTypeRaw = accountTypeRaw
        self.balanceYen = balanceYen
        self.statementProviderRaw = statementProviderRaw
        self.offbudget = offbudget
        self.domainUpdatedAt = domainUpdatedAt
        self.updatedAt = updatedAt
    }
}

@Model final class SDCategoryGroup {
    var recordId: String = ""
    var ordinal: Int = 0
    var name: String = ""
    var isIncome: Bool = false
    var hidden: Bool = false
    var categoryIdsJSON: Data = Data()
    var updatedAt: Date = Date()

    init(
        recordId: String = "",
        ordinal: Int = 0,
        name: String = "",
        isIncome: Bool = false,
        hidden: Bool = false,
        categoryIdsJSON: Data = Data(),
        updatedAt: Date = Date()
    ) {
        self.recordId = recordId
        self.ordinal = ordinal
        self.name = name
        self.isIncome = isIncome
        self.hidden = hidden
        self.categoryIdsJSON = categoryIdsJSON
        self.updatedAt = updatedAt
    }
}

@Model final class SDCategory {
    var recordId: String = ""
    var ordinal: Int = 0
    var name: String = ""
    var isIncome: Bool = false
    var hidden: Bool = false
    var groupName: String = "支出"
    var groupId: String? = nil
    var toneRaw: String? = nil
    var usageCount: Int = 0
    var domainUpdatedAt: Date? = nil
    var updatedAt: Date = Date()

    init(
        recordId: String = "",
        ordinal: Int = 0,
        name: String = "",
        isIncome: Bool = false,
        hidden: Bool = false,
        groupName: String = "支出",
        groupId: String? = nil,
        toneRaw: String? = nil,
        usageCount: Int = 0,
        domainUpdatedAt: Date? = nil,
        updatedAt: Date = Date()
    ) {
        self.recordId = recordId
        self.ordinal = ordinal
        self.name = name
        self.isIncome = isIncome
        self.hidden = hidden
        self.groupName = groupName
        self.groupId = groupId
        self.toneRaw = toneRaw
        self.usageCount = usageCount
        self.domainUpdatedAt = domainUpdatedAt
        self.updatedAt = updatedAt
    }
}

@Model final class SDPayee {
    var recordId: String = ""
    var ordinal: Int = 0
    var name: String = ""
    var transferAccountId: String? = nil
    var updatedAt: Date = Date()

    init(
        recordId: String = "",
        ordinal: Int = 0,
        name: String = "",
        transferAccountId: String? = nil,
        updatedAt: Date = Date()
    ) {
        self.recordId = recordId
        self.ordinal = ordinal
        self.name = name
        self.transferAccountId = transferAccountId
        self.updatedAt = updatedAt
    }
}

@Model final class SDTransaction {
    var recordId: String = ""
    var ordinal: Int = 0
    var date: String = ""
    var amountYen: Int = 0
    var kindRaw: String = KMTransactionKind.expense.rawValue
    var payeeName: String? = nil
    var categoryName: String? = nil
    var accountId: String = ""
    var cleared: Bool = false
    var excludedFromSpending: Bool? = nil
    var categoryId: String? = nil
    var memo: String? = nil
    var importedId: String? = nil
    var isSplit: Bool? = nil
    var transferAccountId: String? = nil
    var transferId: String? = nil
    var splitsJSON: Data? = nil
    var reconciled: Bool? = nil
    var payeeId: String? = nil
    var domainUpdatedAt: Date? = nil
    var updatedAt: Date = Date()
    var deletedAt: Date? = nil

    init(
        recordId: String = "",
        ordinal: Int = 0,
        date: String = "",
        amountYen: Int = 0,
        kindRaw: String = KMTransactionKind.expense.rawValue,
        payeeName: String? = nil,
        categoryName: String? = nil,
        accountId: String = "",
        cleared: Bool = false,
        excludedFromSpending: Bool? = nil,
        categoryId: String? = nil,
        memo: String? = nil,
        importedId: String? = nil,
        isSplit: Bool? = nil,
        transferAccountId: String? = nil,
        transferId: String? = nil,
        splitsJSON: Data? = nil,
        reconciled: Bool? = nil,
        payeeId: String? = nil,
        domainUpdatedAt: Date? = nil,
        updatedAt: Date = Date(),
        deletedAt: Date? = nil
    ) {
        self.recordId = recordId
        self.ordinal = ordinal
        self.date = date
        self.amountYen = amountYen
        self.kindRaw = kindRaw
        self.payeeName = payeeName
        self.categoryName = categoryName
        self.accountId = accountId
        self.cleared = cleared
        self.excludedFromSpending = excludedFromSpending
        self.categoryId = categoryId
        self.memo = memo
        self.importedId = importedId
        self.isSplit = isSplit
        self.transferAccountId = transferAccountId
        self.transferId = transferId
        self.splitsJSON = splitsJSON
        self.reconciled = reconciled
        self.payeeId = payeeId
        self.domainUpdatedAt = domainUpdatedAt
        self.updatedAt = updatedAt
        self.deletedAt = deletedAt
    }
}

@Model final class SDReceipt {
    var recordId: String = ""
    var ordinal: Int = 0
    var createdAt: Date = Date()
    var updatedAt: Date = Date()
    var registrationStatusRaw: String = KMReceipt.RegistrationStatus.pending.rawValue
    var actualTransactionId: String? = nil
    var imageBlobId: String? = nil
    var payloadJSON: Data = Data()

    init(
        recordId: String = "",
        ordinal: Int = 0,
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        registrationStatusRaw: String = KMReceipt.RegistrationStatus.pending.rawValue,
        actualTransactionId: String? = nil,
        imageBlobId: String? = nil,
        payloadJSON: Data = Data()
    ) {
        self.recordId = recordId
        self.ordinal = ordinal
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.registrationStatusRaw = registrationStatusRaw
        self.actualTransactionId = actualTransactionId
        self.imageBlobId = imageBlobId
        self.payloadJSON = payloadJSON
    }
}

@Model final class SDReceiptDraft {
    var recordId: String = ""
    var ordinal: Int = 0
    var kindRaw: String = KMLocalDataKind.receiptMetadata.rawValue
    var updatedAt: Date = Date()
    var payloadJSON: Data = Data()

    init(
        recordId: String = "",
        ordinal: Int = 0,
        kindRaw: String = KMLocalDataKind.receiptMetadata.rawValue,
        updatedAt: Date = Date(),
        payloadJSON: Data = Data()
    ) {
        self.recordId = recordId
        self.ordinal = ordinal
        self.kindRaw = kindRaw
        self.updatedAt = updatedAt
        self.payloadJSON = payloadJSON
    }
}

@Model final class SDStatementImport {
    var recordId: String = ""
    var ordinal: Int = 0
    var kindRaw: String = KMLocalDataKind.statementImport.rawValue
    var providerRaw: String = KMStatementProvider.smbcCard.rawValue
    var updatedAt: Date = Date()
    var payloadJSON: Data = Data()

    init(
        recordId: String = "",
        ordinal: Int = 0,
        kindRaw: String = KMLocalDataKind.statementImport.rawValue,
        providerRaw: String = KMStatementProvider.smbcCard.rawValue,
        updatedAt: Date = Date(),
        payloadJSON: Data = Data()
    ) {
        self.recordId = recordId
        self.ordinal = ordinal
        self.kindRaw = kindRaw
        self.providerRaw = providerRaw
        self.updatedAt = updatedAt
        self.payloadJSON = payloadJSON
    }
}

@Model final class SDStatementTransaction {
    var recordId: String = ""
    var ordinal: Int = 0
    var importId: String = ""
    var providerRaw: String = KMStatementProvider.smbcCard.rawValue
    var usedDate: String = ""
    var amountYen: Int = 0
    var merchant: String = ""
    var payloadJSON: Data = Data()
    var updatedAt: Date = Date()

    init(
        recordId: String = "",
        ordinal: Int = 0,
        importId: String = "",
        providerRaw: String = KMStatementProvider.smbcCard.rawValue,
        usedDate: String = "",
        amountYen: Int = 0,
        merchant: String = "",
        payloadJSON: Data = Data(),
        updatedAt: Date = Date()
    ) {
        self.recordId = recordId
        self.ordinal = ordinal
        self.importId = importId
        self.providerRaw = providerRaw
        self.usedDate = usedDate
        self.amountYen = amountYen
        self.merchant = merchant
        self.payloadJSON = payloadJSON
        self.updatedAt = updatedAt
    }
}

@Model final class SDReconciliationRun {
    var recordId: String = ""
    var ordinal: Int = 0
    var createdAt: Date = Date()
    var completedAt: Date = Date()
    var payloadJSON: Data = Data()

    init(
        recordId: String = "",
        ordinal: Int = 0,
        createdAt: Date = Date(),
        completedAt: Date = Date(),
        payloadJSON: Data = Data()
    ) {
        self.recordId = recordId
        self.ordinal = ordinal
        self.createdAt = createdAt
        self.completedAt = completedAt
        self.payloadJSON = payloadJSON
    }
}

@Model final class SDReconciliationResolution {
    var recordId: String = ""
    var ordinal: Int = 0
    var runId: String = ""
    var statementId: String = ""
    var statusRaw: String = KMReconciliationResolution.Status.pending.rawValue
    var createdAt: Date = Date()
    var updatedAt: Date = Date()
    var payloadJSON: Data = Data()

    init(
        recordId: String = "",
        ordinal: Int = 0,
        runId: String = "",
        statementId: String = "",
        statusRaw: String = KMReconciliationResolution.Status.pending.rawValue,
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        payloadJSON: Data = Data()
    ) {
        self.recordId = recordId
        self.ordinal = ordinal
        self.runId = runId
        self.statementId = statementId
        self.statusRaw = statusRaw
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.payloadJSON = payloadJSON
    }
}

@Model final class SDSuspectedStatement {
    var recordId: String = ""
    var ordinal: Int = 0
    var statementId: String = ""
    var markedAt: Date = Date()

    init(
        recordId: String = "",
        ordinal: Int = 0,
        statementId: String = "",
        markedAt: Date = Date()
    ) {
        self.recordId = recordId
        self.ordinal = ordinal
        self.statementId = statementId
        self.markedAt = markedAt
    }
}

@Model final class SDRecurringTransaction {
    var recordId: String = ""
    var ordinal: Int = 0
    var name: String = ""
    var kindRaw: String = KMRecurringTransaction.Kind.expense.rawValue
    var amountYen: Int = 0
    var categoryId: String = ""
    var accountId: String = ""
    var payloadJSON: Data = Data()
    var updatedAt: Date = Date()

    init(
        recordId: String = "",
        ordinal: Int = 0,
        name: String = "",
        kindRaw: String = KMRecurringTransaction.Kind.expense.rawValue,
        amountYen: Int = 0,
        categoryId: String = "",
        accountId: String = "",
        payloadJSON: Data = Data(),
        updatedAt: Date = Date()
    ) {
        self.recordId = recordId
        self.ordinal = ordinal
        self.name = name
        self.kindRaw = kindRaw
        self.amountYen = amountYen
        self.categoryId = categoryId
        self.accountId = accountId
        self.payloadJSON = payloadJSON
        self.updatedAt = updatedAt
    }
}

@Model final class SDPayrollRecord {
    var recordId: String = ""
    var ordinal: Int = 0
    var actualTransactionId: String? = nil
    var statusRaw: String = KMPayrollRecord.Status.pending.rawValue
    var createdAt: Date = Date()
    var updatedAt: Date = Date()
    var payloadJSON: Data = Data()

    init(
        recordId: String = "",
        ordinal: Int = 0,
        actualTransactionId: String? = nil,
        statusRaw: String = KMPayrollRecord.Status.pending.rawValue,
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        payloadJSON: Data = Data()
    ) {
        self.recordId = recordId
        self.ordinal = ordinal
        self.actualTransactionId = actualTransactionId
        self.statusRaw = statusRaw
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.payloadJSON = payloadJSON
    }
}

@Model final class SDCategoryLearningRule {
    var recordId: String = ""
    var ordinal: Int = 0
    var targetTypeRaw: String = KMCategoryRuleStats.TargetType.merchant.rawValue
    var normalizedName: String = ""
    var categoryId: String = ""
    var payloadJSON: Data = Data()
    var updatedAt: Date = Date()

    init(
        recordId: String = "",
        ordinal: Int = 0,
        targetTypeRaw: String = KMCategoryRuleStats.TargetType.merchant.rawValue,
        normalizedName: String = "",
        categoryId: String = "",
        payloadJSON: Data = Data(),
        updatedAt: Date = Date()
    ) {
        self.recordId = recordId
        self.ordinal = ordinal
        self.targetTypeRaw = targetTypeRaw
        self.normalizedName = normalizedName
        self.categoryId = categoryId
        self.payloadJSON = payloadJSON
        self.updatedAt = updatedAt
    }
}

@Model final class SDCategoryRuleOverride {
    var recordId: String = ""
    var ordinal: Int = 0
    var targetTypeRaw: String = KMCategoryRuleStats.TargetType.merchant.rawValue
    var normalizedName: String = ""
    var payloadJSON: Data = Data()
    var updatedAt: Date = Date()

    init(
        recordId: String = "",
        ordinal: Int = 0,
        targetTypeRaw: String = KMCategoryRuleStats.TargetType.merchant.rawValue,
        normalizedName: String = "",
        payloadJSON: Data = Data(),
        updatedAt: Date = Date()
    ) {
        self.recordId = recordId
        self.ordinal = ordinal
        self.targetTypeRaw = targetTypeRaw
        self.normalizedName = normalizedName
        self.payloadJSON = payloadJSON
        self.updatedAt = updatedAt
    }
}

@Model final class SDSingletonState {
    var key: String = ""
    var payloadJSON: Data = Data()
    var updatedAt: Date = Date()

    init(key: String = "", payloadJSON: Data = Data(), updatedAt: Date = Date()) {
        self.key = key
        self.payloadJSON = payloadJSON
        self.updatedAt = updatedAt
    }
}

@Model final class SDArtifact {
    var recordId: String = ""
    var ownerKind: String = ""
    var ownerId: String = ""
    var contentType: String = ""
    var createdAt: Date = Date()
    var metadataJSON: Data = Data()
    @Attribute(.externalStorage) var payload: Data = Data()
    var sha256: String = ""

    init(
        recordId: String = "",
        ownerKind: String = "",
        ownerId: String = "",
        contentType: String = "",
        createdAt: Date = Date(),
        metadataJSON: Data = Data(),
        payload: Data = Data(),
        sha256: String = ""
    ) {
        self.recordId = recordId
        self.ownerKind = ownerKind
        self.ownerId = ownerId
        self.contentType = contentType
        self.createdAt = createdAt
        self.metadataJSON = metadataJSON
        self.payload = payload
        self.sha256 = sha256
    }
}

// MARK: - household-local Models (always cloudKitDatabase: .none)

@Model final class SDLocalDeviceSettings {
    var recordId: String = "device"
    var themeRaw: String = KMThemePreference.system.rawValue
    var receiptMaskingEnabled: Bool = true
    var updatedAt: Date = Date()

    init(
        recordId: String = "device",
        themeRaw: String = KMThemePreference.system.rawValue,
        receiptMaskingEnabled: Bool = true,
        updatedAt: Date = Date()
    ) {
        self.recordId = recordId
        self.themeRaw = themeRaw
        self.receiptMaskingEnabled = receiptMaskingEnabled
        self.updatedAt = updatedAt
    }
}

@Model final class SDProvenance {
    var recordId: String = ""
    @Attribute(.externalStorage) var payload: Data = Data()
    var sha256: String = ""
    var updatedAt: Date = Date()

    init(
        recordId: String = "",
        payload: Data = Data(),
        sha256: String = "",
        updatedAt: Date = Date()
    ) {
        self.recordId = recordId
        self.payload = payload
        self.sha256 = sha256
        self.updatedAt = updatedAt
    }
}
