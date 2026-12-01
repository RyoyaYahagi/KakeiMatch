import CoreGraphics
import Foundation
import ImageIO
import Testing
@testable import KakeiMatch

/// The receipt masking switch decides, per photo, whether the masking check runs before upload.
/// `redact` is the only seam: on must call it exactly as before, off must never call it.
struct ReceiptMaskingToggleTests {
    private static func syntheticPNG() throws -> Data {
        let context = try #require(CGContext(data: nil, width: 320, height: 120, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 320, height: 120))
        context.setFillColor(gray: 0, alpha: 1)
        context.fill(CGRect(x: 20, y: 40, width: 200, height: 20))
        let bytes = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(bytes, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try #require(context.makeImage()), nil)
        #expect(CGImageDestinationFinalize(destination))
        return bytes as Data
    }

    @Test func newSettingsKeepTheMaskingCheckOn() {
        #expect(KMAppSettings().receiptMaskingEnabled == true)
    }

    @Test func maskingOnRunsTheCheckOnceOnTheCleanJPEGAndSendsItsResult() async throws {
        let png = try Self.syntheticPNG()
        var checked: [Data] = []
        let image = try await KMRedactedReceiptImage.prepare(data: png, contentType: "image/png", maskingEnabled: true) { data in
            checked.append(data)
            return .init(data: data, masks: [], finalText: [])
        }
        #expect(checked.count == 1)
        #expect(image.upload.contentType == "image/jpeg")
        #expect(image.upload.data == checked.first)
    }

    @Test func maskingOnIsTheDefaultAndStillStopsWhenTheCheckFails() async throws {
        let png = try Self.syntheticPNG()
        await #expect(throws: KMVisionRedactor.Failure.self) {
            _ = try await KMRedactedReceiptImage.prepare(data: png, contentType: "image/png") { _ in
                throw KMVisionRedactor.Failure(preview: nil)
            }
        }
    }

    @Test func maskingOffSkipsTheCheckAndStillSendsAMetadataFreeJPEG() async throws {
        let png = try Self.syntheticPNG()
        var checks = 0
        let image = try await KMRedactedReceiptImage.prepare(data: png, contentType: "image/png", maskingEnabled: false) { _ in
            checks += 1
            throw KMVisionRedactor.Failure(preview: nil)
        }
        #expect(checks == 0)
        #expect(image.upload.contentType == "image/jpeg")
        #expect(Array(image.upload.data.prefix(3)) == [0xff, 0xd8, 0xff])
        let clean = try KMUploadImage.prepareReceipt(data: png, contentType: "image/png")
        #expect(image.upload.data == clean.data)
    }

    @Test func maskingOffStillRejectsAnUnreadableImage() async throws {
        await #expect(throws: KMAPIError.self) {
            _ = try await KMRedactedReceiptImage.prepare(data: Data("not an image".utf8), contentType: "image/png", maskingEnabled: false)
        }
    }
}
