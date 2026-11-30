import Foundation

/// Minimal ZIP (PKWARE APPNOTE) container behind `.kmib` v2.
///
/// The writer emits stored (uncompressed) entries only, so any unzip tool can extract the backup
/// without this app. The reader accepts only what the writer produces: stored entries, one disk,
/// no ZIP64, no encryption, no archive comment, and a central directory that ends right at the
/// end-of-central-directory record. Every entry is verified against its CRC-32.
enum KMZipArchive {
    /// Structure or limit violation. The caller maps it to the user-facing backup error.
    struct Failure: Error {}

    private static let localSignature: UInt32 = 0x0403_4B50
    private static let centralSignature: UInt32 = 0x0201_4B50
    private static let endSignature: UInt32 = 0x0605_4B50
    private static let localHeaderSize = 30
    private static let centralHeaderSize = 46
    private static let endRecordSize = 22
    /// Bit 11: file names are UTF-8.
    private static let flagUTF8: UInt16 = 0x0800
    /// Bit 0 (encrypted), bit 6 (strong encryption), bit 13 (masked local headers).
    private static let unsupportedFlags: UInt16 = 0x2041
    /// 1980-01-01 00:00:00. A fixed stamp keeps the bytes deterministic; the real time is in manifest.json.
    private static let dosDate: UInt16 = 0x0021
    private static let dosTime: UInt16 = 0
    /// Made by: Unix (3), spec version 2.0 (20).
    private static let versionMadeBy: UInt16 = 0x0314
    private static let versionNeeded: UInt16 = 20
    /// Regular file, mode 0644, in the high 16 bits of the external attributes.
    private static let externalAttributes: UInt32 = 0o100_644 << 16

    private static let crcTable: [UInt32] = {
        var table = [UInt32](repeating: 0, count: 256)
        for index in 0..<256 {
            var value = UInt32(index)
            for _ in 0..<8 { value = (value & 1) == 1 ? 0xEDB8_8320 ^ (value >> 1) : value >> 1 }
            table[index] = value
        }
        return table
    }()

    static func crc32(_ data: Data) -> UInt32 {
        var value: UInt32 = 0xFFFF_FFFF
        data.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) in
            for byte in buffer { value = crcTable[Int((value ^ UInt32(byte)) & 0xFF)] ^ (value >> 8) }
        }
        return ~value
    }

    static func write(_ entries: [(String, Data)]) throws -> Data {
        guard entries.count <= Int(UInt16.max) else { throw Failure() }
        var output = Data(), central = Data()
        for (path, bytes) in entries {
            let name = Data(path.utf8)
            guard name.count <= Int(UInt16.max), bytes.count < Int(UInt32.max), output.count < Int(UInt32.max) else { throw Failure() }
            let offset = UInt32(output.count), size = UInt32(bytes.count), crc = crc32(bytes)

            output.appendLE32(localSignature)
            output.appendLE16(versionNeeded); output.appendLE16(flagUTF8); output.appendLE16(0)
            output.appendLE16(dosTime); output.appendLE16(dosDate)
            output.appendLE32(crc); output.appendLE32(size); output.appendLE32(size)
            output.appendLE16(UInt16(name.count)); output.appendLE16(0)
            output.append(name); output.append(bytes)

            central.appendLE32(centralSignature)
            central.appendLE16(versionMadeBy); central.appendLE16(versionNeeded)
            central.appendLE16(flagUTF8); central.appendLE16(0)
            central.appendLE16(dosTime); central.appendLE16(dosDate)
            central.appendLE32(crc); central.appendLE32(size); central.appendLE32(size)
            central.appendLE16(UInt16(name.count)); central.appendLE16(0); central.appendLE16(0)
            central.appendLE16(0); central.appendLE16(0); central.appendLE32(externalAttributes)
            central.appendLE32(offset)
            central.append(name)
        }
        guard output.count + central.count + endRecordSize < Int(UInt32.max) else { throw Failure() }
        let centralOffset = UInt32(output.count)
        output.append(central)
        output.appendLE32(endSignature)
        output.appendLE16(0); output.appendLE16(0)
        output.appendLE16(UInt16(entries.count)); output.appendLE16(UInt16(entries.count))
        output.appendLE32(UInt32(central.count)); output.appendLE32(centralOffset)
        output.appendLE16(0)
        return output
    }

    /// Entries in central-directory order. `maxEntry` bounds one entry; `maxTotal` bounds their sum.
    static func read(_ data: Data, maxEntries: Int, maxEntry: Int, maxTotal: Int) throws -> [(String, Data)] {
        let end = data.count - endRecordSize
        guard end >= 0, data.le32(at: end) == endSignature else { throw Failure() }
        let entryCount = Int(data.le16(at: end + 8)), centralSize = Int(data.le32(at: end + 12)), centralOffset = Int(data.le32(at: end + 16))
        guard data.le16(at: end + 4) == 0, data.le16(at: end + 6) == 0,
              Int(data.le16(at: end + 10)) == entryCount, entryCount <= maxEntries, data.le16(at: end + 20) == 0,
              centralOffset + centralSize == end else { throw Failure() }

        var cursor = centralOffset, total = 0
        var names = Set<String>(), result: [(String, Data)] = []
        for _ in 0..<entryCount {
            guard cursor + centralHeaderSize <= end, data.le32(at: cursor) == centralSignature else { throw Failure() }
            let flags = data.le16(at: cursor + 8), method = data.le16(at: cursor + 10), crc = data.le32(at: cursor + 16)
            let compressed = Int(data.le32(at: cursor + 20)), size = Int(data.le32(at: cursor + 24))
            let nameLength = Int(data.le16(at: cursor + 28)), extraLength = Int(data.le16(at: cursor + 30)), commentLength = Int(data.le16(at: cursor + 32))
            let disk = data.le16(at: cursor + 34), localOffset = Int(data.le32(at: cursor + 42))
            guard flags & unsupportedFlags == 0, method == 0, compressed == size, size <= maxEntry, disk == 0 else { throw Failure() }
            let nameStart = cursor + centralHeaderSize
            cursor = nameStart + nameLength + extraLength + commentLength
            guard cursor <= end, let name = String(data: data.piece(nameStart, nameLength), encoding: .utf8), names.insert(name).inserted else { throw Failure() }

            guard localOffset + localHeaderSize <= centralOffset, data.le32(at: localOffset) == localSignature,
                  Int(data.le16(at: localOffset + 26)) == nameLength,
                  localOffset + localHeaderSize + nameLength <= centralOffset,
                  data.piece(localOffset + localHeaderSize, nameLength) == data.piece(nameStart, nameLength) else { throw Failure() }
            let dataStart = localOffset + localHeaderSize + nameLength + Int(data.le16(at: localOffset + 28))
            total += size
            guard total <= maxTotal, dataStart + size <= centralOffset else { throw Failure() }
            let payload = data.piece(dataStart, size)
            guard crc32(payload) == crc else { throw KMDataError.invalidData("バックアップのチェックサムが一致しません。") }
            result.append((name, payload))
        }
        guard cursor == end else { throw Failure() }
        return result
    }
}

private extension Data {
    mutating func appendLE16(_ value: UInt16) {
        append(UInt8(value & 0xFF)); append(UInt8(value >> 8))
    }
    mutating func appendLE32(_ value: UInt32) {
        appendLE16(UInt16(value & 0xFFFF)); appendLE16(UInt16(value >> 16))
    }
    /// Offsets are relative to the first byte, whatever `startIndex` is. Callers bound-check first.
    func le16(at offset: Int) -> UInt16 {
        let base = startIndex + offset
        return UInt16(self[base]) | UInt16(self[base + 1]) << 8
    }
    func le32(at offset: Int) -> UInt32 {
        UInt32(le16(at: offset)) | UInt32(le16(at: offset + 2)) << 16
    }
    func piece(_ offset: Int, _ length: Int) -> Data {
        subdata(in: startIndex + offset..<startIndex + offset + length)
    }
}
