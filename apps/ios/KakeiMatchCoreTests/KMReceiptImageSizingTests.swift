import CoreGraphics
import Foundation
import ImageIO
import Testing
@testable import KakeiMatchCore

/// A photo is shrunk before it is read and sent: a 12 MP original costs upload time, Vision passes and Worker memory
/// without making small print any easier to read.
struct KMReceiptImageSizingTests {
    private static func stripedJPEG(width: Int, height: Int) throws -> Data {
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let context = try #require(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: colorSpace, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(red: 0, green: 0, blue: 0, alpha: 1)
        for row in stride(from: 0, to: height, by: 40) { context.fill(CGRect(x: 0, y: row, width: width, height: 12)) }
        let image = try #require(context.makeImage())
        let encoded = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(encoded, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        #expect(CGImageDestinationFinalize(destination))
        return encoded as Data
    }

    private static func size(of data: Data) throws -> (width: Int, height: Int) {
        let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        let properties = try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any])
        return (try #require(properties[kCGImagePropertyPixelWidth as String] as? Int),
                try #require(properties[kCGImagePropertyPixelHeight as String] as? Int))
    }

    @Test func aLandscapePhotoIsCappedAtTheLongEdgeKeepingItsAspect() throws {
        let input = try Self.stripedJPEG(width: 6000, height: 4000)
        let prepared = try KMVisionRedactor.prepareJPEG(data: input, contentType: "image/jpeg")
        let size = try Self.size(of: prepared)
        #expect(max(size.width, size.height) <= 3200)
        #expect(abs(Double(size.width) / Double(size.height) - 1.5) < 0.01)
    }

    @Test func aTallReceiptIsCappedAtTheLongEdgeToo() throws {
        let input = try Self.stripedJPEG(width: 1500, height: 6000)
        let size = try Self.size(of: try KMVisionRedactor.prepareJPEG(data: input, contentType: "image/jpeg"))
        #expect(max(size.width, size.height) <= 3200)
        #expect(abs(Double(size.width) / Double(size.height) - 0.25) < 0.01)
    }

    @Test func aPhotoWithinTheCapIsNeverEnlarged() throws {
        let input = try Self.stripedJPEG(width: 3200, height: 2000)
        let size = try Self.size(of: try KMVisionRedactor.prepareJPEG(data: input, contentType: "image/jpeg"))
        #expect(size.width == 3200 && size.height == 2000)
    }
}
