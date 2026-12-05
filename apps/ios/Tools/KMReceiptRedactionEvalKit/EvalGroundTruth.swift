import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// A normalized rectangle with the origin at the bottom left. JSON form: `[[x, y], [width, height]]`.
public struct EvalBox: Codable, Equatable, Sendable {
    public let x: Double
    public let y: Double
    public let width: Double
    public let height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public init(from decoder: Decoder) throws {
        var outer = try decoder.unkeyedContainer()
        var origin = try outer.nestedUnkeyedContainer()
        var size = try outer.nestedUnkeyedContainer()
        x = try origin.decode(Double.self)
        y = try origin.decode(Double.self)
        width = try size.decode(Double.self)
        height = try size.decode(Double.self)
        guard outer.isAtEnd, origin.isAtEnd, size.isAtEnd else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Expected [[x, y], [width, height]]"))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var outer = encoder.unkeyedContainer()
        var origin = outer.nestedUnkeyedContainer()
        try origin.encode(x)
        try origin.encode(y)
        var size = outer.nestedUnkeyedContainer()
        try size.encode(width)
        try size.encode(height)
    }

    public var rect: CGRect { CGRect(x: x, y: y, width: width, height: height) }

    /// Non-empty and inside the unit square.
    var isValid: Bool { !rect.isEmpty && CGRect(x: 0, y: 0, width: 1, height: 1).contains(rect) }
}

/// A normalized rectangle with an optional clockwise rotation (in degrees) around its unrotated top-left corner in image pixel space.
/// When `rotation` is 0 (or a multiple of 360), behavior is identical to an axis-aligned `CGRect`.
public struct EvalOrientedBox: Equatable, Sendable {
    public let rect: CGRect
    /// Clockwise rotation in degrees in image pixel space (top-left origin, X right, Y down).
    public let rotation: Double

    public init(rect: CGRect, rotation: Double = 0) {
        self.rect = rect
        self.rotation = rotation
    }

    /// True when the box has a non-zero rotation (modulo 360°).
    public var isRotated: Bool {
        rotation.truncatingRemainder(dividingBy: 360) != 0
    }

    /// Unrotated boxes must be non-empty and inside the unit square. Rotated boxes must be finite and non-empty
    /// (their unrotated rect can legally extend outside `[0, 1]^2` while the rotated box lies inside the image).
    var isValid: Bool {
        guard rect.origin.x.isFinite, rect.origin.y.isFinite,
              rect.size.width.isFinite, rect.size.height.isFinite,
              rotation.isFinite,
              rect.size.width > 0, rect.size.height > 0 else { return false }
        if !isRotated {
            return CGRect(x: 0, y: 0, width: 1, height: 1).contains(rect)
        }
        return true
    }

    /// Returns the sub-box covering local horizontal fraction `[start, end]` along the box's reading axis.
    /// `aspectRatio` is `imageWidth / imageHeight` (needed because rotation is Euclidean in pixel space).
    func subbox(from start: Double, to end: Double, aspectRatio: Double = 1.0) -> EvalOrientedBox {
        if !isRotated {
            let left = rect.minX + rect.width * start
            let right = rect.minX + rect.width * end
            return EvalOrientedBox(rect: CGRect(x: left, y: rect.minY, width: right - left, height: rect.height), rotation: 0)
        }
        let radians = rotation * .pi / 180
        let dx = Double(rect.width) * start * cos(radians)
        let dy = Double(rect.width) * start * aspectRatio * sin(radians)
        return EvalOrientedBox(
            rect: CGRect(x: Double(rect.minX) + dx,
                         y: Double(rect.minY) - dy,
                         width: Double(rect.width) * (end - start),
                         height: Double(rect.height)),
            rotation: rotation
        )
    }
}

/// What a sensitive region is. `unclassified` is only for GT files written before classes existed.
public enum EvalSensitiveClass: String, Codable, CaseIterable, Sendable {
    case pan
    case maskedPan = "masked_pan"
    case brandLast4 = "brand_last4"
    case expiry
    case member
    case txnID = "txn_id"
    case account
    case name
    case email
    case phone
    case postal
    case url
    case barcode
    case unclassified
}

/// What a retained field is. The first four existed before the redesign.
public enum EvalFieldKind: String, Codable, CaseIterable, Sendable {
    case total
    case date
    case merchant
    case item
    case price
    case itemCode = "item_code"
    case quantity
    case registrationNo = "registration_no"
}

public struct EvalSample: Decodable, Sendable {
    public struct Field: Decodable, Sendable {
        public let kind: EvalFieldKind
        public let text: String
        /// When present, retention is judged by how much of this range the masks cover instead of by text.
        public let box: EvalBox?
        /// Clockwise rotation in degrees around the unrotated top-left corner in image pixel space. Defaults to 0.
        public let rotation: Double

        private enum Keys: String, CodingKey {
            case kind
            case text
            case box
            case rotation
        }

        public init(from decoder: Decoder) throws {
            let keyed = try decoder.container(keyedBy: Keys.self)
            kind = try keyed.decode(EvalFieldKind.self, forKey: .kind)
            text = try keyed.decode(String.self, forKey: .text)
            box = try keyed.decodeIfPresent(EvalBox.self, forKey: .box)
            rotation = try keyed.decodeIfPresent(Double.self, forKey: .rotation) ?? 0
        }

        public var orientedBox: EvalOrientedBox? {
            box.map { EvalOrientedBox(rect: $0.rect, rotation: rotation) }
        }
    }

    public struct Sensitive: Decodable, Sendable {
        public let box: EvalBox
        public let sensitiveClass: EvalSensitiveClass
        /// Clockwise rotation in degrees around the unrotated top-left corner in image pixel space. Defaults to 0.
        public let rotation: Double

        private enum Keys: String, CodingKey {
            case box
            case sensitiveClass = "class"
            case rotation
        }

        public init(from decoder: Decoder) throws {
            let single = try decoder.singleValueContainer()
            if let legacy = try? single.decode(EvalBox.self) {
                box = legacy
                sensitiveClass = .unclassified
                rotation = 0
                return
            }
            let keyed = try decoder.container(keyedBy: Keys.self)
            box = try keyed.decode(EvalBox.self, forKey: .box)
            sensitiveClass = try keyed.decode(EvalSensitiveClass.self, forKey: .sensitiveClass)
            rotation = try keyed.decodeIfPresent(Double.self, forKey: .rotation) ?? 0
        }

        public var orientedBox: EvalOrientedBox {
            EvalOrientedBox(rect: box.rect, rotation: rotation)
        }
    }

    public let file: String
    public let fields: [Field]
    public let sensitive: [Sensitive]

    /// Throws when a GT entry is unusable; a silently skipped entry would hide a leak or a loss.
    public func validate() throws {
        guard sensitive.allSatisfy({ $0.orientedBox.isValid }),
              fields.allSatisfy({ !$0.text.isEmpty && $0.rotation.isFinite && ($0.orientedBox?.isValid ?? true) }) else {
            throw CocoaError(.fileReadCorruptFile)
        }
    }
}

public enum EvalGroundTruth {
    public static func decode(_ data: Data) throws -> [EvalSample] {
        let samples = try JSONDecoder().decode([EvalSample].self, from: data)
        guard !samples.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
        try samples.forEach { try $0.validate() }
        return samples
    }
}
