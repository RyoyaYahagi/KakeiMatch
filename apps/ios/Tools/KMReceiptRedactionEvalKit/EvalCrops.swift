#if canImport(ImageIO)
import CoreGraphics
import Foundation
import ImageIO

/// The crops that `--crops-dir` writes: each sensitive region of the masked image, and never the whole image.
/// ImageIO exists on Apple platforms only, so the Linux build of the kit leaves this out (as it does `EvalRunner`).
public enum EvalCrops {
    // The Mac lane (mac-lanes `CROP_MAX_*`) rejects the whole `crops` run when one crop is over these, so a crop is shrunk to fit
    // instead of being written at the size of the GT box. The lane is not loosened: these only have to stay within it.
    static let maxWidth = 1200
    static let maxHeight = 400
    static let maxPixels = 240_000
    // The lane's own limit is 153_600. It then re-encodes each crop at JPEG quality 70 and checks again, and a crop that was
    // written at a lower quality can come out larger, so this keeps room below the limit.
    static let maxBytes = 120_000
    // Highest first: the quality is lowered only as far as the byte budget needs, because the crop is read to judge a leak.
    static let qualities: [Double] = [0.8, 0.7, 0.6, 0.5, 0.4]

    private static let plain = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-")

    /// `<file without its extension>__<GT index>.jpg`. Every character outside `[A-Za-z0-9_-]` becomes `_`, folders included:
    /// the lane's output accepts only plain names, and a name must never carry a path.
    public static func fileName(file: String, index: Int) -> String {
        let stem = file.lastIndex(of: ".").map { String(file[..<$0]) } ?? file
        let mapped = String(stem.map { plain.contains($0) ? $0 : "_" })
        return "\(mapped)__\(index).jpg"
    }

    static func fittedSize(width: Int, height: Int) -> (width: Int, height: Int) {
        let w = Double(width)
        let h = Double(height)
        let scale = min(1, Double(maxWidth) / w, Double(maxHeight) / h, (Double(maxPixels) / (w * h)).squareRoot())
        // The epsilon keeps 1200.0 from becoming 1199 through rounding error in the scale; the loop below catches the opposite error.
        var fitted = (width: max(1, Int(w * scale + 1e-6)), height: max(1, Int(h * scale + 1e-6)))
        while fitted.width > maxWidth || fitted.height > maxHeight || fitted.width * fitted.height > maxPixels {
            if fitted.width >= fitted.height { fitted.width -= 1 } else { fitted.height -= 1 }
        }
        return fitted
    }

    /// Writes one crop per box, cut from the masked JPEG the redactor returned. Returns the names that were not written.
    /// It never throws: a crop that cannot be written is reported, and the evaluation goes on.
    /// A crop that cannot be brought within the lane's limits is reported as failed: one crop over a limit costs the whole lane run.
    public static func write(masked: Data, file: String, boxes: [(index: Int, box: EvalOrientedBox)],
                             into directory: URL) -> [String] {
        let names = boxes.map { fileName(file: file, index: $0.index) }
        guard let source = CGImageSourceCreateWithData(masked as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              // The pixel rule reads only the size of the image, so a blank map of that size gives the same rectangles
              // that the ink measurement uses for the same boxes.
              let map = EvalLuminance(width: image.width, height: image.height,
                                      values: [UInt8](repeating: 0, count: image.width * image.height)) else {
            return names
        }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var failed: [String] = []
        for (index, box) in boxes {
            let name = fileName(file: file, index: index)
            guard let region = EvalInkMap.rangePixelRegion(of: box, in: map),
                  let crop = image.cropping(to: pixelRect(region.bounds)),
                  writeJPEG(crop, to: directory.appendingPathComponent(name)) else {
                failed.append(name)
                continue
            }
        }
        return failed
    }

    private static func pixelRect(_ rect: EvalPixelRect) -> CGRect {
        CGRect(x: rect.x0, y: rect.y0, width: rect.x1 - rect.x0, height: rect.y1 - rect.y0)
    }

    private static func writeJPEG(_ image: CGImage, to url: URL) -> Bool {
        // An existing file is never replaced: two GT files can map to one name, and the first crop must survive.
        guard !FileManager.default.fileExists(atPath: url.path), let data = encode(image) else { return false }
        do {
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    /// Costs the reader least first: the size limits are fixed by the lane, then the quality drops, and only then the picture shrinks further.
    static func encode(_ image: CGImage) -> Data? {
        var size = fittedSize(width: image.width, height: image.height)
        while size.width >= 1, size.height >= 1 {
            guard let fitted = resized(image, to: size) else { return nil }
            for quality in qualities {
                if let data = jpegData(fitted, quality: quality), data.count <= maxBytes { return data }
            }
            size = (width: size.width * 4 / 5, height: size.height * 4 / 5)
        }
        return nil
    }

    private static func resized(_ image: CGImage, to size: (width: Int, height: Int)) -> CGImage? {
        if image.width == size.width && image.height == size.height { return image }
        guard let context = CGContext(
            data: nil, width: size.width, height: size.height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return nil }
        // Receipts are mostly thin text; without high interpolation a reduction by half drops strokes the reader needs.
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: size.width, height: size.height))
        return context.makeImage()
    }

    private static func jpegData(_ image: CGImage, quality: Double) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }
}
#endif
