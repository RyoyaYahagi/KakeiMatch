import Foundation

/// Runtime policy controlling whether CloudKit sync is permitted for the current build/user.
struct KMCloudKitPolicy: Codable, Equatable, Sendable {
    var isEnabled: Bool
    var hasEntitlement: Bool
    var containerIdentifier: String?

    init(isEnabled: Bool = false, hasEntitlement: Bool = false, containerIdentifier: String? = nil) {
        self.isEnabled = isEnabled
        self.hasEntitlement = hasEntitlement
        self.containerIdentifier = containerIdentifier
    }

    static let disabled = KMCloudKitPolicy(isEnabled: false, hasEntitlement: false, containerIdentifier: nil)
}

/// Identifies which SwiftData store configuration is being constructed.
enum KMCloudKitStoreRole: String, Codable, Equatable, Sendable {
    case householdSync = "household-sync"
    case householdLocal = "household-local"
    case migrationStaging = "migration-staging"
}

/// Pure Foundation decision returned by `KMCloudKitGate`.
/// SwiftData configuration factories map this directly to `ModelConfiguration.CloudKitDatabase`.
enum KMCloudKitDatabaseDecision: Equatable, Sendable {
    case none
    case privateContainer(String)
}

/// Single authoritative gate for CloudKit database activation.
///
/// CloudKit private sync is enabled if and only if ALL of the following hold:
/// 1. `role == .householdSync` (`household-local` and `migration-staging` are ALWAYS `.none`)
/// 2. `state.activeBackend == .swiftData`
/// 3. `state.verificationPassed == true`
/// 4. `state.cloudKitGate == .eligible`
/// 5. `policy.isEnabled == true`
/// 6. `policy.hasEntitlement == true` and `policy.containerIdentifier` is non-empty
enum KMCloudKitGate {
    static func resolve(
        role: KMCloudKitStoreRole,
        state: KMStorageState,
        policy: KMCloudKitPolicy
    ) -> KMCloudKitDatabaseDecision {
        guard role == .householdSync else { return .none }
        guard state.activeBackend == .swiftData,
              state.verificationPassed,
              state.cloudKitGate == .eligible,
              policy.isEnabled,
              policy.hasEntitlement,
              let rawIdentifier = policy.containerIdentifier else {
            return .none
        }
        let containerID = rawIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !containerID.isEmpty else { return .none }
        return .privateContainer(containerID)
    }

    static func canActivateSync(state: KMStorageState, policy: KMCloudKitPolicy) -> Bool {
        if case .privateContainer = resolve(role: .householdSync, state: state, policy: policy) {
            return true
        }
        return false
    }
}
