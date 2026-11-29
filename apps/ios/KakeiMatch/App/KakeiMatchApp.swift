import SwiftUI

@main
struct KakeiMatchApp: App {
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
private struct KMRootView: View {
    let repositories: KMRepositories

    var body: some View {
        AppShell()
            .environment(\.repositories, repositories)
    }
}
