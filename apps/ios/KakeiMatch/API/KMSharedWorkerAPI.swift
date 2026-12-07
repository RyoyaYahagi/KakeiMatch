import Foundation

/// One client for every AI screen. Each screen used to build its own, so the 600-second access token
/// was never reused and every first request paid the full challenge/attest/token round trips again.
@MainActor
enum KMSharedWorkerAPI {
    private static var client: KMWorkerAPI?

    static func current() throws -> KMWorkerAPI {
        if let client { return client }
        let created = KMWorkerAPI(configuration: try KMAPIConfiguration())
        client = created
        return created
    }
}
