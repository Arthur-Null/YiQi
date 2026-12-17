import Foundation
import CryptoKit

public enum QiAirDropError: Error, Equatable {
    case insecureServer, invalidData, tooLarge, invalidDevice, sourceChanged, busy
    case http(Int)
    /// A durable local copy exists. Retry receive with the same transfer to reconcile ACK.
    case pendingAcknowledgement(URL)
}

enum DropWire {
    static let profile = "qi-device-profile-v1"
    static let envelope = "qi-file-envelope-v1"
    static let chunk = 524288
    static let maximum = 104857600

    static func device(_ id: String) -> Bool {
        (1...64).contains(id.utf8.count) && id.utf8.allSatisfy {
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95
        }
    }

    static func hex(_ value: String, length: Int = 32) -> Bool {
        value.utf8.count == length && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    static func random(_ bytes: Int) -> Data {
        SymmetricKey(size: .bits256).withUnsafeBytes { Data($0.prefix(bytes)) }
    }

    static func lengthPrefixed(_ string: String) -> Data {
        Data([UInt8(string.utf8.count)]) + Data(string.utf8)
    }

    static func profileAAD(_ id: String) throws -> Data {
        guard device(id) else { throw QiAirDropError.invalidDevice }
        return lengthPrefixed(profile) + lengthPrefixed(id)
    }

    static func route(_ id: String, _ from: String, _ to: String) throws -> Data {
        guard hex(id), device(from), device(to), from != to else { throw QiAirDropError.invalidData }
        var result = Data()
        var bytes = id.utf8.makeIterator()
        while let a = bytes.next(), let b = bytes.next() {
            func nibble(_ c: UInt8) -> UInt8 { c < 58 ? c - 48 : c - 87 }
            result.append(nibble(a) * 16 + nibble(b))
        }
        return result + lengthPrefixed(from) + lengthPrefixed(to)
    }

    static func base64(_ string: String) throws -> Data {
        guard let data = Data(base64Encoded: string), data.base64EncodedString() == string
        else { throw QiAirDropError.invalidData }
        return data
    }

    static func seal(_ data: Data, key: Data, aad: Data, nonce: AES.GCM.Nonce = .init()) throws -> String {
        let box = try AES.GCM.seal(data, using: SymmetricKey(data: key), nonce: nonce, authenticating: aad)
        guard let bytes = box.combined, bytes.count <= 6144 else { throw QiAirDropError.invalidData }
        return bytes.base64EncodedString()
    }

    static func open(_ cipher: String, key: Data, aad: Data) throws -> Data {
        guard cipher.utf8.count <= 8192 else { throw QiAirDropError.invalidData }
        return try AES.GCM.open(AES.GCM.SealedBox(combined: base64(cipher)),
                                using: SymmetricKey(data: key), authenticating: aad)
    }

    static func be<T: FixedWidthInteger>(_ value: T) -> Data {
        withUnsafeBytes(of: value.bigEndian) { Data($0) }
    }
}

extension Sequence where Element == UInt8 {
    var dropHex: String { map { String(format: "%02x", $0) }.joined() }
}

struct DropEnvelope: Codable, Sendable {
    let fileName, mimeType: String
    let plaintextSize: Int
    let sha256: String
    let chunkSize, chunkCount: Int
    let noncePrefix, fileKey: String

    func validate() throws {
        let layout = try DropLayout(plaintextSize)
        guard chunkSize == DropWire.chunk, chunkCount == layout.count,
              DropWire.hex(sha256, length: 64), (1...1024).contains(fileName.utf8.count),
              !fileName.contains("/"), !fileName.contains("\\"),
              mimeType.utf8.count <= 255,
              mimeType.range(of: #"\A[A-Za-z0-9!#$%&'*+.^_`|~-]+/[A-Za-z0-9!#$%&'*+.^_`|~-]+\z"#,
                             options: .regularExpression) != nil,
              try DropWire.base64(noncePrefix).count == 8, try DropWire.base64(fileKey).count == 32
        else { throw QiAirDropError.invalidData }
    }
}

struct DropLayout {
    let size, count: Int
    var encryptedSize: Int { size + count * 16 }

    init(_ size: Int) throws {
        guard size >= 0 else { throw QiAirDropError.invalidData }
        guard size <= DropWire.maximum else { throw QiAirDropError.tooLarge }
        self.size = size
        count = max(1, (size + DropWire.chunk - 1) / DropWire.chunk)
    }

    func length(_ index: Int) -> Int { min(DropWire.chunk, size - index * DropWire.chunk) }

    func batch(at start: Int) -> (end: Int, bytes: Int) {
        var end = start, bytes = 0
        while end < count, end - start < 8, bytes + length(end) + 16 <= 4194304 {
            bytes += length(end) + 16
            end += 1
        }
        return (end, bytes)
    }
}

struct DropBlocks {
    let layout: DropLayout
    private let key: SymmetricKey
    private let prefix, header: Data

    init(size: Int, route: Data, key: Data, prefix: Data) throws {
        layout = try DropLayout(size)
        guard key.count == 32, prefix.count == 8 else { throw QiAirDropError.invalidData }
        self.key = SymmetricKey(data: key)
        self.prefix = prefix
        header = DropWire.lengthPrefixed("qi-file-chunk-v1") + route + DropWire.be(UInt64(size))
            + DropWire.be(UInt32(DropWire.chunk)) + DropWire.be(UInt32(layout.count))
    }

    func nonce(_ index: Int) -> Data { prefix + DropWire.be(UInt32(index)) }

    func aad(_ index: Int) -> Data {
        header + DropWire.be(UInt32(index)) + DropWire.be(UInt32(layout.length(index)))
            + Data([index == layout.count - 1 ? 1 : 0])
    }

    func seal(_ plain: Data, at index: Int) throws -> Data {
        guard (0..<layout.count).contains(index), plain.count == layout.length(index)
        else { throw QiAirDropError.sourceChanged }
        let box = try AES.GCM.seal(plain, using: key, nonce: AES.GCM.Nonce(data: nonce(index)), authenticating: aad(index))
        return box.ciphertext + box.tag
    }

    func open(_ block: Data, at index: Int) throws -> Data {
        guard (0..<layout.count).contains(index), block.count == layout.length(index) + 16
        else { throw QiAirDropError.invalidData }
        let box = try AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: nonce(index)),
                                        ciphertext: block.dropLast(16), tag: block.suffix(16))
        return try AES.GCM.open(box, using: key, authenticating: aad(index))
    }
}
