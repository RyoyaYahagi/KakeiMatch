import CoreGraphics
import Foundation
import ImageIO
import Testing
@testable import KMReceiptRedactionEvalKit

/// `--only` picks one file of a set. `--crops-dir` writes the sensitive regions of the masked image, never the whole image.
struct KMRedactionEvalOnlyCropsTests {
    private static let groundTruth = #"""
    [{"file": "a.jpg", "fields": [], "sensitive": [{"box": [[0.25, 0.25], [0.5, 0.5]], "class": "pan"}]},
     {"file": "dir/b c.jpg", "fields": [], "sensitive": []}]
    """#

    /// A white JPEG of the given size. The crops only have to decode and have the right size, so the picture is blank.
    private static func whiteJPEG(width: Int, height: Int) throws -> Data {
        let context = try #require(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try #require(context.makeImage()), nil)
        try #require(CGImageDestinationFinalize(destination))
        return data as Data
    }

    private static func scratchDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("km-crops-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test
    func onlyKeepsTheNamedFile() throws {
        let samples = try EvalGroundTruth.decode(Data(Self.groundTruth.utf8))
        let selected = try EvalSelection.only("dir/b c.jpg", in: samples)
        #expect(selected.map(\.file) == ["dir/b c.jpg"])
    }

    /// A name that is not in the set is an error, not an empty run that would look like a pass.
    @Test
    func onlyRejectsAFileOutsideTheSet() throws {
        let samples = try EvalGroundTruth.decode(Data(Self.groundTruth.utf8))
        #expect(throws: EvalSelectionError.notInGroundTruth("missing.jpg")) {
            try EvalSelection.only("missing.jpg", in: samples)
        }
    }

    /// Crop names go into the lane's output, so they hold only `[A-Za-z0-9_-]`; the directory part is kept as `_`
    /// so that two files in different folders do not get the same name.
    @Test
    func cropNamesUseOnlyPlainCharacters() {
        #expect(EvalCrops.fileName(file: "dir/b c.jpg", index: 2) == "dir_b_c__2.jpg")
        #expect(EvalCrops.fileName(file: "a.jpg", index: 0) == "a__0.jpg")
    }

    @Test
    func cropsCoverOnlyTheSensitiveRegions() throws {
        let directory = try Self.scratchDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let masked = try Self.whiteJPEG(width: 200, height: 100)
        // The box covers the middle half of the width and of the height: 100 by 50 pixels.
        let box = EvalOrientedBox(rect: CGRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5))
        let failed = EvalCrops.write(masked: masked, file: "a.jpg", boxes: [(index: 0, box: box)], into: directory)
        #expect(failed.isEmpty)
        // Only the region is written: no file of the whole image.
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == ["a__0.jpg"])
        let source = try #require(CGImageSourceCreateWithURL(directory.appendingPathComponent("a__0.jpg") as CFURL, nil))
        let crop = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(crop.width == 100)
        #expect(crop.height == 50)
    }

    /// A crop that cannot be written is named in the result and does not throw, so the evaluation goes on.
    @Test
    func aCropThatCannotBeWrittenIsReportedAndDoesNotStopTheRun() throws {
        let parent = try Self.scratchDirectory()
        defer { try? FileManager.default.removeItem(at: parent) }
        // A regular file where the crops directory should be: nothing can be created inside it.
        let blocked = parent.appendingPathComponent("blocked")
        try Data().write(to: blocked)
        let masked = try Self.whiteJPEG(width: 200, height: 100)
        let box = EvalOrientedBox(rect: CGRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5))
        let failed = EvalCrops.write(masked: masked, file: "a.jpg", boxes: [(index: 0, box: box)], into: blocked)
        #expect(failed == ["a__0.jpg"])
    }

    /// Whatever the redactor decides for a blank picture, a crop that exists is a crop of a.jpg's own region.
    @Test
    func aRunOnOneFileWithCropsDirectoryWritesNothingElse() async throws {
        let images = try Self.scratchDirectory()
        defer { try? FileManager.default.removeItem(at: images) }
        try Self.whiteJPEG(width: 200, height: 100).write(to: images.appendingPathComponent("a.jpg"))
        let crops = images.appendingPathComponent("crops", isDirectory: true)
        let samples = try EvalSelection.only("a.jpg", in: try EvalGroundTruth.decode(Data(Self.groundTruth.utf8)))
        let accumulator = try await EvalRunner.run(directory: images, samples: samples, diagnostics: false, cropsDirectory: crops)
        #expect(accumulator.finish().samples == 1)
        let written = (try? FileManager.default.contentsOfDirectory(atPath: crops.path)) ?? []
        #expect(Set(written).isSubset(of: ["a__0.jpg"]))
    }
}
