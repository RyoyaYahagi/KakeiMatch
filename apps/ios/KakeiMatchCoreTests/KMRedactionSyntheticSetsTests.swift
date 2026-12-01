import Foundation
import Testing
import KMReceiptRedactionEvalKit

/// Checks the committed synthetic sets (`apps/ios/eval/redaction/c-attack`, `d-synthetic`) without running any detection.
struct KMRedactionSyntheticSetsTests {
    static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("eval/redaction", isDirectory: true)

    private static func load(_ set: String) throws -> (samples: [EvalSample], images: URL) {
        let directory = root.appendingPathComponent(set, isDirectory: true)
        let samples = try EvalGroundTruth.decode(Data(contentsOf: directory.appendingPathComponent("gt.json")))
        return (samples, directory.appendingPathComponent("images", isDirectory: true))
    }

    @Test(arguments: ["c-attack", "d-synthetic"])
    func setMatchesItsImages(_ set: String) throws {
        let (samples, images) = try Self.load(set)
        #expect(Set(samples.map(\.file)).count == samples.count, "each image appears once")
        let onDisk = Set(try FileManager.default.contentsOfDirectory(atPath: images.path))
        #expect(onDisk == Set(samples.map(\.file)), "images and GT entries must match one to one")
        for sample in samples {
            let bytes = try Data(contentsOf: images.appendingPathComponent(sample.file)).prefix(3)
            #expect(Array(bytes) == [0xff, 0xd8, 0xff], "\(sample.file) is not a JPEG")
            // The four original kinds are required by the gate, so every image needs them to be gradable.
            let kinds = Set(sample.fields.map(\.kind))
            #expect(kinds.isSuperset(of: [.total, .date, .merchant, .item]), "\(sample.file) lacks a required kind")
            #expect(sample.fields.allSatisfy { $0.box != nil }, "\(sample.file) has a field without a range")
            #expect(sample.sensitive.allSatisfy { $0.sensitiveClass != .unclassified }, "\(sample.file) has an unclassified region")
        }
    }

    @Test
    func attackSetCoversEveryClassAndNewKinds() throws {
        let (samples, _) = try Self.load("c-attack")
        let classes = Set(samples.flatMap { $0.sensitive.map(\.sensitiveClass) })
        #expect(classes == Set(EvalSensitiveClass.allCases).subtracting([.unclassified]))
        #expect(samples.count >= 30)
    }

    @Test
    func regressionSetCoversTheNewFieldKinds() throws {
        let (samples, _) = try Self.load("d-synthetic")
        let kinds = Set(samples.flatMap { $0.fields.map(\.kind) })
        #expect(kinds == Set(EvalFieldKind.allCases))
        #expect(samples.count >= 20)
    }
}
