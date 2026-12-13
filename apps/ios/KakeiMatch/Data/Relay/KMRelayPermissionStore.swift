import Foundation
import Observation

/// リレー連携の監査ログを保持するストア（最新最大500件）
@MainActor
@Observable
final class KMRelayAuditLogStore {
    static let shared = KMRelayAuditLogStore()
    static let maxEntries = 500

    private(set) var entries: [KMRelayAuditEntry]

    @ObservationIgnored private let userDefaults: UserDefaults
    @ObservationIgnored private let storageKey: String

    init(
        userDefaults: UserDefaults = .standard,
        storageKey: String = "km.relay.audit.v1"
    ) {
        self.userDefaults = userDefaults
        self.storageKey = storageKey
        self.entries = Self.loadEntries(from: userDefaults, key: storageKey)
    }

    func record(
        action: String,
        commandId: String? = nil,
        commandType: String? = nil,
        status: String,
        summary: String,
        at date: Date = Date()
    ) {
        let entry = KMRelayAuditEntry(
            timestamp: date,
            action: action,
            commandId: commandId,
            commandType: commandType,
            status: status,
            summary: summary
        )
        entries.insert(entry, at: 0)
        if entries.count > Self.maxEntries {
            entries = Array(entries.prefix(Self.maxEntries))
        }
        persist()
    }

    func clear() {
        entries = []
        userDefaults.removeObject(forKey: storageKey)
    }

    private func persist() {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(entries) {
            userDefaults.set(data, forKey: storageKey)
        }
    }

    private static func loadEntries(from userDefaults: UserDefaults, key: String) -> [KMRelayAuditEntry] {
        guard let data = userDefaults.data(forKey: key) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let decoded = try? decoder.decode([KMRelayAuditEntry].self, from: data) else {
            return []
        }
        return Array(decoded.prefix(maxEntries))
    }
}

/// リレー連携の明示的同意（既定オフ）・キルスイッチ・個別能力権限・D1クランプ・監査ログを管理するストア
@MainActor
@Observable
final class KMRelayPermissionStore {
    static let shared = KMRelayPermissionStore(auditLog: .shared)

    private(set) var consentEnabled: Bool
    private(set) var consentGrantedAt: Date?
    private(set) var killSwitchEnabled: Bool
    private(set) var permissions: [KMRelayCapability: KMRelayPermissionLevel]

    @ObservationIgnored private let userDefaults: UserDefaults
    @ObservationIgnored private let keyPrefix: String
    @ObservationIgnored private let auditLog: KMRelayAuditLogStore?

    private var consentEnabledKey: String { "\(keyPrefix).consentEnabled" }
    private var consentGrantedAtKey: String { "\(keyPrefix).consentGrantedAt" }
    private var killSwitchEnabledKey: String { "\(keyPrefix).killSwitchEnabled" }
    private var capabilitiesKey: String { "\(keyPrefix).capabilities" }

    init(
        userDefaults: UserDefaults = .standard,
        keyPrefix: String = "km.relay.permissions.v1",
        auditLog: KMRelayAuditLogStore? = nil
    ) {
        self.userDefaults = userDefaults
        self.keyPrefix = keyPrefix
        self.auditLog = auditLog

        self.consentEnabled = userDefaults.bool(forKey: "\(keyPrefix).consentEnabled")
        if let timestamp = userDefaults.object(forKey: "\(keyPrefix).consentGrantedAt") as? Double {
            self.consentGrantedAt = Date(timeIntervalSince1970: timestamp)
        } else {
            self.consentGrantedAt = nil
        }
        self.killSwitchEnabled = userDefaults.bool(forKey: "\(keyPrefix).killSwitchEnabled")
        self.permissions = Self.loadPermissions(
            from: userDefaults,
            key: "\(keyPrefix).capabilities"
        )
    }

    /// ストアに保存されている個別権限レベル（D1クランプ済み）を返す
    func level(for capability: KMRelayCapability) -> KMRelayPermissionLevel {
        capability.clamped(permissions[capability] ?? capability.defaultLevel)
    }

    /// 明示的同意・キルスイッチ・契約上限（D1）を考慮した実効権限レベルを返す
    func effectiveLevel(for capability: KMRelayCapability) -> KMRelayPermissionLevel {
        guard consentEnabled, !killSwitchEnabled else {
            return .denied
        }
        return capability.clamped(permissions[capability] ?? .denied)
    }

    /// スナップショットに含めてよい読み取り能力集合（fail-closed: 明示的に .allowed のみ）
    var allowedReadCapabilities: Set<KMRelayCapability> {
        guard consentEnabled, !killSwitchEnabled else {
            return []
        }
        return Set(
            KMRelayCapability.allCases.filter { capability in
                capability.kind == .read && effectiveLevel(for: capability) == .allowed
            }
        )
    }

    /// 個別能力の権限レベルを更新する（必ず D1 クランプし監査ログを記録する）
    @discardableResult
    func setLevel(_ level: KMRelayPermissionLevel, for capability: KMRelayCapability) -> KMRelayPermissionLevel {
        let previous = self.level(for: capability)
        let clampedLevel = capability.clamped(level)
        permissions[capability] = clampedLevel
        persistPermissions()

        auditLog?.record(
            action: "permission.changed",
            commandType: capability.rawValue,
            status: clampedLevel.rawValue,
            summary: "\(capability.displayName) の権限を「\(previous.displayName)」から「\(clampedLevel.displayName)」に変更しました"
        )
        return clampedLevel
    }

    /// 明示的同意を有効化する
    func grantConsent(at date: Date = Date()) {
        consentEnabled = true
        consentGrantedAt = date
        persistFlags()

        auditLog?.record(
            action: "consent.granted",
            status: "enabled",
            summary: "リレー連携への明示的同意を有効にしました"
        )
    }

    /// 明示的同意を撤回し、全13能力の権限を denied にリセットする
    func revokeConsent() {
        consentEnabled = false
        consentGrantedAt = nil
        permissions = Self.defaultPermissions()
        persistFlags()
        persistPermissions()

        auditLog?.record(
            action: "consent.revoked",
            status: "revoked",
            summary: "リレー連携の同意を撤回し、全能力を「不可」にリセットしました"
        )
    }

    /// キルスイッチ（「外部連携をすべて停止」）を切り替える
    func setKillSwitch(_ enabled: Bool) {
        killSwitchEnabled = enabled
        persistFlags()

        auditLog?.record(
            action: "kill_switch.toggled",
            status: enabled ? "enabled" : "disabled",
            summary: enabled
                ? "キルスイッチをオンにし、外部連携をすべて停止しました"
                : "キルスイッチをオフにしました"
        )
    }

    /// 全13能力の権限を denied にリセットする
    func resetAllToDenied() {
        permissions = Self.defaultPermissions()
        persistPermissions()

        auditLog?.record(
            action: "permission.changed",
            status: KMRelayPermissionLevel.denied.rawValue,
            summary: "全能力の権限を「不可」にリセットしました"
        )
    }

    /// リレー同期用の権限マップ（capability.rawValue: effectiveLevel.rawValue）を返す
    func permissionsPayloadForRelay() -> [String: String] {
        var payload: [String: String] = [:]
        payload.reserveCapacity(KMRelayCapability.allCases.count)
        for capability in KMRelayCapability.allCases {
            payload[capability.rawValue] = effectiveLevel(for: capability).rawValue
        }
        return payload
    }

    /// 現在有効（実効権限が denied 以外）になっている能力数
    var enabledCapabilitiesCount: Int {
        KMRelayCapability.allCases.filter { effectiveLevel(for: $0) != .denied }.count
    }

    // MARK: - Persistence

    private func persistFlags() {
        userDefaults.set(consentEnabled, forKey: consentEnabledKey)
        if let consentGrantedAt {
            userDefaults.set(consentGrantedAt.timeIntervalSince1970, forKey: consentGrantedAtKey)
        } else {
            userDefaults.removeObject(forKey: consentGrantedAtKey)
        }
        userDefaults.set(killSwitchEnabled, forKey: killSwitchEnabledKey)
    }

    private func persistPermissions() {
        var rawMap: [String: String] = [:]
        rawMap.reserveCapacity(KMRelayCapability.allCases.count)
        for capability in KMRelayCapability.allCases {
            rawMap[capability.rawValue] = level(for: capability).rawValue
        }
        if let data = try? JSONEncoder().encode(rawMap) {
            userDefaults.set(data, forKey: capabilitiesKey)
        }
    }

    private static func defaultPermissions() -> [KMRelayCapability: KMRelayPermissionLevel] {
        Dictionary(uniqueKeysWithValues: KMRelayCapability.allCases.map { ($0, $0.defaultLevel) })
    }

    private static func loadPermissions(
        from userDefaults: UserDefaults,
        key: String
    ) -> [KMRelayCapability: KMRelayPermissionLevel] {
        var result = defaultPermissions()
        guard let data = userDefaults.data(forKey: key),
              let rawMap = try? JSONDecoder().decode([String: String].self, from: data) else {
            return result
        }
        for (rawCapability, rawLevel) in rawMap {
            guard let capability = KMRelayCapability(rawValue: rawCapability),
                  let level = KMRelayPermissionLevel(rawValue: rawLevel) else {
                continue
            }
            result[capability] = capability.clamped(level)
        }
        return result
    }
}
