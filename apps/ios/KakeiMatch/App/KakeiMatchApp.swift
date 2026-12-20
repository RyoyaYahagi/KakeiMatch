import SwiftUI
import UIKit
import UserNotifications

@main
struct KakeiMatchApp: App {
#if KM_PERSONAL
    @UIApplicationDelegateAdaptor(KMRelayAppDelegate.self) private var relayAppDelegate
#endif
    private let repositories: Result<KMRepositories, Error>

    init() { repositories = Result { try KMFixtureLoader.launch() } }

    var body: some Scene {
        WindowGroup {
            Group {
                switch repositories {
                case .success(let value):
                    KMRootView(repositories: value)
                case .failure(let error):
                    Text(error.localizedDescription).accessibilityIdentifier("data.fixtureError")
                }
            }
        }
    }
}

@MainActor
final class KMRelayAppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        return true
    }

    func application(
        _ application: UIApplication,
        didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
    ) {
        let hexToken = deviceToken.map { String(format: "%02x", $0) }.joined()
        KMRelayConfigurationStore.shared.saveAPNsDeviceToken(hexToken)
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        let userInfo = response.notification.request.content.userInfo
        let commandId = userInfo["commandId"] as? String
        let deepLinkString = userInfo["deepLink"] as? String
        let targetURL: URL?
        if let deepLinkString, let url = URL(string: deepLinkString) {
            targetURL = url
        } else if let commandId, !commandId.isEmpty {
            targetURL = URL(string: "kakeimatch://relay/approve?commandId=\(commandId)")
        } else {
            targetURL = URL(string: "kakeimatch://approve")
        }
        guard let targetURL else { return }
        await MainActor.run {
            NotificationCenter.default.post(name: .kmRelayDeepLinkReceived, object: targetURL)
        }
    }
}

extension Notification.Name {
    static let kmRelayDeepLinkReceived = Notification.Name("jp.kakeimatch.relay.deepLinkReceived")
}

@MainActor
private struct KMRootView: View {
    let repositories: KMRepositories

    var body: some View {
        AppShell()
            .environment(\.repositories, repositories)
#if KM_PERSONAL
            .onOpenURL { url in
                Task {
                    await KMRelayApprovalCoordinator.shared.handleDeepLink(url, repositories: repositories)
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .kmRelayDeepLinkReceived)) { notification in
                guard let url = notification.object as? URL else { return }
                Task {
                    await KMRelayApprovalCoordinator.shared.handleDeepLink(url, repositories: repositories)
                }
            }
#endif
    }
}
