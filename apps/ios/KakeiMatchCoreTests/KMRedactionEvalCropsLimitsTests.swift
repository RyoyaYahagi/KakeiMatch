import CoreGraphics
import Foundation
import ImageIO
import Testing
@testable import KMReceiptRedactionEvalKit

/// The Mac lane (`crops`) rejects the whole run when one crop is over its limits, so `--crops-dir` must write only crops inside them.
/// The numbers below are the lane's own (mac-lanes `CROP_MAX_*`), written out here on purpose: they are the contract, not a copy of a constant.
struct KMRedactionEvalCropsLimitsTests {
    private static let maxWidth = 1200
    private static let maxHeight = 400
    private static let maxPixels = 240_000
    private static let maxBytes = 153_600

    /// A JPEG of random pixels. Noise is the worst case for the byte limit, so a crop that fits here fits a receipt.
    private static func noisyJPEG(width: Int, height: Int) throws -> Data {
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        var state: UInt32 = 0x1234_5678
        for offset in stride(from: 0, to: pixels.count, by: 4) {
            for channel in 0..<3 {
                state = state &* 1_664_525 &+ 1_013_904_223
                pixels[offset + channel] = UInt8(truncatingIfNeeded: state >> 24)
            }
        }
        return try pixels.withUnsafeMutableBytes { buffer in
            let context = try #require(CGContext(
                data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            ))
            let data = NSMutableData()
            let destination = try #require(CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil))
            CGImageDestinationAddImage(destination, try #require(context.makeImage()), nil)
            try #require(CGImageDestinationFinalize(destination))
            return data as Data
        }
    }

    private static func scratchDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("km-crops-limits-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Reads a written crop the way the lane does: the JPEG markers, the byte limit, then the size limits.
    private static func cropSize(at url: URL) throws -> (width: Int, height: Int) {
        let bytes = try Data(contentsOf: url)
        #expect(bytes.prefix(2) == Data([0xFF, 0xD8]))
        #expect(bytes.suffix(2) == Data([0xFF, 0xD9]))
        #expect(bytes.count <= maxBytes)
        let source = try #require(CGImageSourceCreateWithData(bytes as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(image.width <= maxWidth)
        #expect(image.height <= maxHeight)
        #expect(image.width * image.height <= maxPixels)
        return (image.width, image.height)
    }

    /// A band wider than the width limit is scaled down to it, and keeps its proportions.
    @Test
    func aWideCropIsShrunkToTheWidthLimit() throws {
        let directory = try Self.scratchDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        // 90% of 1800 by 10% of 1200 = 1620 by 120 pixels, over the width limit.
        let masked = try Self.noisyJPEG(width: 1800, height: 1200)
        let box = EvalOrientedBox(rect: CGRect(x: 0.05, y: 0.4, width: 0.9, height: 0.1))
        let failed = EvalCrops.write(masked: masked, file: "wide.jpg", boxes: [(index: 0, box: box)], into: directory)
        #expect(failed.isEmpty)
        let size = try Self.cropSize(at: directory.appendingPathComponent("wide__0.jpg"))
        // Only the width limit binds here, so the crop is not made smaller than the limit.
        #expect(size.width == Self.maxWidth)
        #expect(abs(Double(size.width) / Double(size.height) - 1620.0 / 120.0) < 0.5)
    }

    /// A tall, large crop of detailed content has to fit the height, area and byte limits at once.
    @Test
    func aLargeCropOfNoiseFitsEveryLimit() throws {
        let directory = try Self.scratchDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        // The middle half of 1800 by 1200 = 900 by 600 pixels, over the height and the area limit.
        let masked = try Self.noisyJPEG(width: 1800, height: 1200)
        let box = EvalOrientedBox(rect: CGRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5))
        let failed = EvalCrops.write(masked: masked, file: "big.jpg", boxes: [(index: 0, box: box)], into: directory)
        #expect(failed.isEmpty)
        let size = try Self.cropSize(at: directory.appendingPathComponent("big__0.jpg"))
        #expect(abs(Double(size.width) / Double(size.height) - 1.5) < 0.05)
    }
}
