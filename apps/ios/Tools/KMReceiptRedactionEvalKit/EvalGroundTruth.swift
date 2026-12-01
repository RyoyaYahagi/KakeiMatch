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
    }

    public struct Sensitive: Decodable, Sendable {
        public let box: EvalBox
        public let sensitiveClass: EvalSensitiveClass

        private enum Keys: String, CodingKey {
            case box
            case sensitiveClass = "class"
        }

        public init(from decoder: Decoder) throws {
            let single = try decoder.singleValueContainer()
            if let legacy = try? single.decode(EvalBox.self) {
                box = legacy
                sensitiveClass = .unclassified
                return
            }
            let keyed = try decoder.container(keyedBy: Keys.self)
            box = try keyed.decode(EvalBox.self, forKey: .box)
            sensitiveClass = try keyed.decode(EvalSensitiveClass.self, forKey: .sensitiveClass)
        }
    }

    public let file: String
    public let fields: [Field]
    public let sensitive: [Sensitive]

    /// Throws when a GT entry is unusable; a silently skipped entry would hide a leak or a loss.
    public func validate() throws {
        guard sensitive.allSatisfy({ $0.box.isValid }),
              fields.allSatisfy({ !$0.text.isEmpty && ($0.box?.isValid ?? true) }) else {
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
