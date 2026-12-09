import Foundation
import XCTest

struct KMPerformanceSplitMix64: Sendable {
    private var state: UInt64

    init(seed: UInt64) {
        self.state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

enum KMPerformanceMeasure {
    // CI の単体テスト時間枠（ios.yml の 10 分、test-local.sh の 1 テスト 60 秒）に収めつつ
    // 中央値で共有ランナーの一時スパイクを吸収するため反復回数を 5 回に揃える。
    static func options(iterations: Int = 5) -> XCTMeasureOptions {
        let options = XCTMeasureOptions()
        options.iterationCount = iterations
        return options
    }

    static func seconds(from duration: Duration) -> Double {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) * 1e-18
    }

    static func median(_ samples: [Double]) -> Double {
        let sorted = samples.sorted()
        precondition(!sorted.isEmpty)
        let mid = sorted.count / 2
        if sorted.count.isMultiple(of: 2) {
            return (sorted[mid - 1] + sorted[mid]) / 2.0
        }
        return sorted[mid]
    }
}

private final class SendableExpectation: @unchecked Sendable {
    // XCTestExpectation.fulfill() はスレッドセーフだが SDK によって Sendable 準拠が揺れるため
    // Swift 6 の厳格並行性チェック下でも MainActor Task から安全に通知できるよう包む。
    let raw: XCTestExpectation

    init(_ raw: XCTestExpectation) {
        self.raw = raw
    }
}

extension XCTestCase {
    // XCTestCase.measure のクロージャは同期実行のため、DispatchSemaphore でメインスレッドを止めると
    // @MainActor 処理がデッドロックする。wait(for:timeout:) はメイン RunLoop を回すため安全に待機できる。
    func runOnMainActor(
        timeout: TimeInterval = 30.0,
        _ operation: @escaping @MainActor () async throws -> Void
    ) {
        let done = SendableExpectation(expectation(description: "main-actor-performance-step"))
        Task { @MainActor in
            defer { done.raw.fulfill() }
            do {
                try await operation()
            } catch {
                XCTFail("Unexpected error during performance test: \(error)")
            }
        }
        wait(for: [done.raw], timeout: timeout)
    }
}
