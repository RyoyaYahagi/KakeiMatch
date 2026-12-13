import CryptoKit
import Foundation

/// リレー暗号・署名エラー
enum KMRelayCryptoError: Error, Equatable, LocalizedError, Sendable {
    case invalidKey
    case invalidEnvelope
    case invalidTimestamp
    case timestampOutOfWindow
    case invalidSignature
    case decryptionFailed
    case e2eeKeyRequired

    var errorDescription: String? {
        switch self {
        case .invalidKey: return "暗号鍵または署名鍵の形式が不正です。"
        case .invalidEnvelope: return "暗号化封筒の形式が不正です。"
        case .invalidTimestamp: return "署名タイムスタンプの形式が不正です。"
        case .timestampOutOfWindow: return "署名タイムスタンプが許容時間窓を超過しています。"
        case .invalidSignature: return "HMAC 署名の検証に失敗しました。"
        case .decryptionFailed: return "E2EE データの復号に失敗しました。"
        case .e2eeKeyRequired: return "Cloudflare Workers + D1 配置では E2EE 鍵が必須です。"
        }
    }
}

/// Workers + D1 配置向け AES-256-GCM E2EE 暗号化封筒
struct KMRelayEncryptedEnvelope: Codable, Equatable, Sendable {
    let version: Int
    let algorithm: String
    let nonce: String
    let ciphertext: String
    let tag: String
    let aad: String?

    init(
        version: Int = 1,
        algorithm: String = "AES-256-GCM",
        nonce: String,
        ciphertext: String,
        tag: String,
        aad: String? = nil
    ) {
        self.version = version
        self.algorithm = algorithm
        self.nonce = nonce
        self.ciphertext = ciphertext
        self.tag = tag
        self.aad = aad
    }
}

/// CryptoKit による HMAC-SHA256 署名検証（タイムスタンプ窓 300 秒）および AES-GCM E2EE 封筒処理
enum KMRelayCrypto {
    /// 契約 §2.5 署名タイムスタンプ許容窓（5 分 = 300 秒）
    static let defaultTimestampWindowSeconds: TimeInterval = 300
    static let e2eeKeyByteCount = 32

    // MARK: - HMAC-SHA256

    /// 署名対象の正規化文字列を構築する: `<METHOD>\n<PATH>\n<TIMESTAMP>\n<SHA256(BODY)>`
    static func canonicalSigningString(
        method: String,
        path: String,
        timestamp: String,
        body: Data
    ) -> String {
        let bodyDigest = SHA256.hash(data: body)
        let bodyHashHex = bodyDigest.map { String(format: "%02x", $0) }.joined()
        return "\(method.uppercased())\n\(path)\n\(timestamp)\n\(bodyHashHex)"
    }

    /// HMAC-SHA256 署名（小文字 hex）を生成する
    static func signHMAC(
        method: String,
        path: String,
        timestamp: String,
        body: Data,
        secret: String
    ) throws -> String {
        guard !secret.isEmpty else { throw KMRelayCryptoError.invalidKey }
        let key = SymmetricKey(data: Data(secret.utf8))
        let message = canonicalSigningString(method: method, path: path, timestamp: timestamp, body: body)
        let mac = HMAC<SHA256>.authenticationCode(for: Data(message.utf8), using: key)
        return mac.map { String(format: "%02x", $0) }.joined()
    }

    /// HMAC-SHA256 署名とタイムスタンプ窓（既定 300 秒）を検証する
    static func verifyHMAC(
        method: String,
        path: String,
        timestamp: String,
        body: Data,
        signature: String,
        secret: String,
        now: Date = Date(),
        maxSkewSeconds: TimeInterval = defaultTimestampWindowSeconds
    ) throws {
        guard !secret.isEmpty else { throw KMRelayCryptoError.invalidKey }
        guard let signedDate = parseTimestamp(timestamp) else {
            throw KMRelayCryptoError.invalidTimestamp
        }
        let skew = abs(now.timeIntervalSince(signedDate))
        guard skew <= maxSkewSeconds else {
            throw KMRelayCryptoError.timestampOutOfWindow
        }
        guard let signatureData = hexToData(signature) else {
            throw KMRelayCryptoError.invalidSignature
        }
        let key = SymmetricKey(data: Data(secret.utf8))
        let message = canonicalSigningString(method: method, path: path, timestamp: timestamp, body: body)
        guard HMAC<SHA256>.isValidAuthenticationCode(signatureData, authenticating: Data(message.utf8), using: key) else {
            throw KMRelayCryptoError.invalidSignature
        }
    }

    /// タイムスタンプ＋正規化ボディに対する HMAC-SHA256 署名（小文字 hex）を生成する
    static func hmacSHA256Hex(
        timestamp: String,
        body: Data,
        secret: String
    ) -> String {
        guard !secret.isEmpty else { return "" }
        let key = SymmetricKey(data: Data(secret.utf8))
        let message = canonicalSigningString(method: "", path: "", timestamp: timestamp, body: body)
        let mac = HMAC<SHA256>.authenticationCode(for: Data(message.utf8), using: key)
        return mac.map { String(format: "%02x", $0) }.joined()
    }

    /// タイムスタンプ窓（既定 300 秒）と HMAC-SHA256 署名を定数時間比較で検証する
    static func verifyHMACSHA256(
        timestamp: String,
        body: Data,
        signatureHex: String,
        secret: String,
        now: Date = Date(),
        maxSkewSeconds: TimeInterval = defaultTimestampWindowSeconds
    ) -> Bool {
        do {
            try verifyHMAC(
                method: "",
                path: "",
                timestamp: timestamp,
                body: body,
                signature: signatureHex,
                secret: secret,
                now: now,
                maxSkewSeconds: maxSkewSeconds
            )
            return true
        } catch {
            return false
        }
    }

    // MARK: - AES-256-GCM E2EE

    /// 256-bit (32 バイト) のランダム E2EE 鍵を Base64 で生成する
    static func generateE2EEKeyBase64() -> String {
        let key = SymmetricKey(size: .bits256)
        return key.withUnsafeBytes { Data($0).base64EncodedString() }
    }

    /// Base64 エンコードされた 32 バイト鍵を検証して SymmetricKey へ変換する
    static func parseKey(base64: String) throws -> SymmetricKey {
        let trimmed = base64.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let raw = Data(base64Encoded: trimmed), raw.count == e2eeKeyByteCount else {
            throw KMRelayCryptoError.invalidKey
        }
        return SymmetricKey(data: raw)
    }

    /// AES-256-GCM で平文を暗号化し E2EE 封筒を返す
    static func encrypt(
        plaintext: Data,
        keyBase64: String,
        aad: String? = nil
    ) throws -> KMRelayEncryptedEnvelope {
        let key = try parseKey(base64: keyBase64)
        let sealedBox: AES.GCM.SealedBox
        if let aad {
            sealedBox = try AES.GCM.seal(plaintext, using: key, authenticating: Data(aad.utf8))
        } else {
            sealedBox = try AES.GCM.seal(plaintext, using: key)
        }
        return KMRelayEncryptedEnvelope(
            version: 1,
            algorithm: "AES-256-GCM",
            nonce: Data(sealedBox.nonce).base64EncodedString(),
            ciphertext: sealedBox.ciphertext.base64EncodedString(),
            tag: sealedBox.tag.base64EncodedString(),
            aad: aad
        )
    }

    /// AES-256-GCM E2EE 封筒を復号して平文を返す
    static func decrypt(
        envelope: KMRelayEncryptedEnvelope,
        keyBase64: String,
        expectedAAD: String? = nil
    ) throws -> Data {
        guard envelope.version == 1, envelope.algorithm == "AES-256-GCM" else {
            throw KMRelayCryptoError.invalidEnvelope
        }
        if let expectedAAD, envelope.aad != expectedAAD {
            throw KMRelayCryptoError.decryptionFailed
        }
        let key = try parseKey(base64: keyBase64)
        guard let nonceData = Data(base64Encoded: envelope.nonce),
              let nonce = try? AES.GCM.Nonce(data: nonceData),
              let ciphertext = Data(base64Encoded: envelope.ciphertext),
              let tag = Data(base64Encoded: envelope.tag),
              let sealedBox = try? AES.GCM.SealedBox(nonce: nonce, ciphertext: ciphertext, tag: tag)
        else {
            throw KMRelayCryptoError.invalidEnvelope
        }
        do {
            if let aad = expectedAAD ?? envelope.aad {
                return try AES.GCM.open(sealedBox, using: key, authenticating: Data(aad.utf8))
            }
            return try AES.GCM.open(sealedBox, using: key)
        } catch {
            throw KMRelayCryptoError.decryptionFailed
        }
    }

    // MARK: - Private Helpers

    /// Unix 秒文字列または ISO-8601 文字列を Date へ変換する
    private static func parseTimestamp(_ raw: String) -> Date? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let epoch = Double(trimmed), epoch.isFinite {
            return Date(timeIntervalSince1970: epoch)
        }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: trimmed) {
            return date
        }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: trimmed)
    }

    private static func hexToData(_ hex: String) -> Data? {
        let cleaned = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        guard cleaned.count.isMultiple(of: 2), !cleaned.isEmpty else { return nil }
        var bytes = Data(capacity: cleaned.count / 2)
        var index = cleaned.startIndex
        while index < cleaned.endIndex {
            let next = cleaned.index(index, offsetBy: 2)
            guard let byte = UInt8(cleaned[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        return bytes
    }
}
