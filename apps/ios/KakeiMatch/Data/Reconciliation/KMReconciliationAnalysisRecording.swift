import Foundation

enum KMReconciliationAnalysisRecording {
#if KM_PERSONAL
    static let defaultsKey = "km.reconciliation.analysisRecording"

    static func setEnabled(_ enabled: Bool, defaults: UserDefaults = .standard) {
        defaults.set(enabled, forKey: defaultsKey)
    }
#endif

    static func isEnabled(defaults: UserDefaults = .standard) -> Bool {
#if KM_PERSONAL
        guard defaults.object(forKey: defaultsKey) != nil else { return true }
        return defaults.bool(forKey: defaultsKey)
#else
        return false
#endif
    }
}
