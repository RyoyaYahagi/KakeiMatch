#if canImport(ImageIO)
import CoreGraphics
import Foundation
import ImageIO

/// The crops that `--crops-dir` writes: each sensitive region of the masked image, and never the whole image.
/// ImageIO exists on Apple platforms only, so the Linux build of the kit leaves this out (as it does `EvalRunner`).
public enum EvalCrops {
    private static let plain = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-")

    /// `<file without its extension>__<GT index>.jpg`. Every character outside `[A-Za-z0-9_-]` becomes `_`, folders included:
    /// the lane's output accepts only plain names, and a name must never carry a path.
    public static func fileName(file: String, index: Int) -> String {
        let stem = file.lastIndex(of: ".").map { String(file[..<$0]) } ?? file
        let mapped = String(stem.map { plain.contains($0) ? $0 : "_" })
        return "\(mapped)__\(index).jpg"
    }

    /// Writes one crop per box, cut from the masked JPEG the redactor returned. Returns the names that were not written.
    /// It never throws: a crop that cannot be written is reported, and the evaluation goes on.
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
        guard !FileManager.default.fileExists(atPath: url.path),
              let destination = CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil) else {
            return false
        }
        CGImageDestinationAddImage(destination, image, nil)
        if CGImageDestinationFinalize(destination) { return true }
        try? FileManager.default.removeItem(at: url)
        return false
    }
}
#endif
