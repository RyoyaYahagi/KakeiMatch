import Foundation
import LocalAuthentication

protocol KMRelayBiometricAuthenticating: Sendable {
    func authenticate(reason: String) async -> Bool
}

struct KMRelayBiometricAuthenticator: KMRelayBiometricAuthenticating {
    init() {}

    func authenticate(reason: String) async -> Bool {
        let context = LAContext()
        context.localizedCancelTitle = "キャンセル"

        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
            return false
        }

        do {
            return try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
        } catch {
            return false
        }
    }
}
