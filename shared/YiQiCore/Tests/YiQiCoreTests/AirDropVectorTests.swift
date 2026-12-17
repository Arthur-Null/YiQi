import Foundation
import XCTest
import CryptoKit
@testable import YiQiCore

final class AirDropVectorTests: XCTestCase {
    struct Block: Decodable {
        let index, plainLen, finalFlag: Int
        let nonce, aad, tag: Data
        let blockSHA256: String
        let cipher: Data?
    }
    struct Vector: Decodable {
        let transferId, fromDeviceId, toDeviceId: String
        let K, profileKey, envelopeKey, profileJSON, profileNonce, profileAAD, profileCipher: Data
        let envelopeJSON, envelopeNonce, envelopeAAD, envelopeCipher, fileKey, noncePrefix: Data
        let plaintextSize, chunkCount, ciphertextSize: Int
        let sha256, plaintextRule: String
        let blocks: [Block]
        let batchLengths: [Int]

        var route: Data { get throws { try DropWire.route(transferId, fromDeviceId, toDeviceId) } }
        var crypto: DropBlocks { get throws { try DropBlocks(size: plaintextSize, route: route, key: fileKey, prefix: noncePrefix) } }
    }
    struct Fixtures: Decodable {
        let cases: [Vector]
        let negativeMutations: [String]
    }
    func fixtures() throws -> Fixtures {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { root.deleteLastPathComponent() }
        return try JSONDecoder().decode(Fixtures.self, from: Data(contentsOf: root.appendingPathComponent("tests/vectors/airdrop.json")))
    }

    func testGoVectors() throws {
        let cases = try fixtures().cases
        XCTAssertEqual(cases.map(\.plaintextSize), [0, 1, 524287, 524288, 524289, 1048576, 4194176, 104857600])
        let pattern = Data((0..<(DropWire.chunk + 251)).map { UInt8($0 % 251) })
        for v in cases {
            let key = QiKey(server: URL(string: "wss://example.org")!, raw: v.K)
            XCTAssertEqual(key.derive(DropWire.profile), v.profileKey)
            XCTAssertEqual(key.derive(DropWire.envelope), v.envelopeKey)
            XCTAssertEqual(try DropWire.profileAAD(v.fromDeviceId), v.profileAAD)
            XCTAssertEqual(try DropWire.lengthPrefixed(DropWire.envelope) + v.route, v.envelopeAAD)
            for (plain, secret, nonce, aad, cipher) in [
                (v.profileJSON, v.profileKey, v.profileNonce, v.profileAAD, v.profileCipher),
                (v.envelopeJSON, v.envelopeKey, v.envelopeNonce, v.envelopeAAD, v.envelopeCipher)
            ] {
                XCTAssertEqual(try DropWire.seal(plain, key: secret, aad: aad, nonce: AES.GCM.Nonce(data: nonce)),
                               cipher.base64EncodedString())
                XCTAssertEqual(try DropWire.open(cipher.base64EncodedString(), key: secret, aad: aad), plain)
            }
            try DropJSON.decode(QiAirDropProfile.self, v.profileJSON).validate()
            let env = try DropJSON.decode(DropEnvelope.self, v.envelopeJSON)
            try env.validate()
            XCTAssertEqual(env.fileKey, v.fileKey.base64EncodedString())
            XCTAssertEqual(env.noncePrefix, v.noncePrefix.base64EncodedString())
            XCTAssertEqual(env.sha256, v.sha256)
            XCTAssertEqual(env.plaintextSize, v.plaintextSize)
            let blocks = try v.crypto
            let layout = blocks.layout
            XCTAssertEqual(layout.count, v.chunkCount)
            XCTAssertEqual(layout.encryptedSize, v.ciphertextSize)
            XCTAssertEqual(v.blocks.count, layout.count)
            XCTAssertEqual(v.plaintextRule, "byte[i] = i % 251 (zero-based)")
            var digest = SHA256(), bytes = 0
            for (i, b) in v.blocks.enumerated() {
                try autoreleasepool {
                    XCTAssertEqual(i, b.index)
                    XCTAssertEqual(layout.length(i), b.plainLen)
                    XCTAssertEqual(i == layout.count - 1 ? 1 : 0, b.finalFlag)
                    XCTAssertEqual(blocks.nonce(i), b.nonce)
                    XCTAssertEqual(blocks.aad(i), b.aad)
                    let start = (i * DropWire.chunk) % 251
                    let plain = pattern.subdata(in: start..<(start + b.plainLen))
                    let cipher = try blocks.seal(plain, at: i)
                    bytes += cipher.count
                    if let expected = b.cipher { XCTAssertEqual(cipher, expected) }
                    XCTAssertEqual(cipher.suffix(16), b.tag)
                    XCTAssertEqual(SHA256.hash(data: cipher).dropHex, b.blockSHA256)
                    let opened = try blocks.open(cipher, at: i)
                    XCTAssertEqual(opened, plain)
                    digest.update(data: opened)
                }
            }
            XCTAssertEqual(bytes, v.ciphertextSize)
            XCTAssertEqual(digest.finalize().dropHex, v.sha256)
            var cursor = 0
            for expected in v.batchLengths {
                let batch = layout.batch(at: cursor)
                XCTAssertEqual(batch.bytes, expected)
                cursor = batch.end
            }
            XCTAssertEqual(cursor, layout.count)
        }
    }

    func testNegativeMutations() throws {
        let all = try fixtures()
        let v = try XCTUnwrap(all.cases.first { $0.plaintextSize == 1048576 })
        let crypto = try v.crypto
        let blocks = try v.blocks.map { b in
            try crypto.seal(Data((0..<b.plainLen).map { UInt8(($0 + b.index * DropWire.chunk) % 251) }), at: b.index)
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        func flip(_ bytes: Data, _ i: Int) -> Data {
            var data = bytes
            data[data.startIndex + i] ^= 1
            return data
        }
        func stream(_ bytes: [Data], envelope: Data? = nil) throws {
            let file = dir.appendingPathComponent("stream")
            try Data().write(to: file)
            let input = try FileHandle(forUpdating: file)
            defer { try? input.close() }
            for block in bytes { try input.write(contentsOf: block) }
            try input.seek(toOffset: 0)
            let output = dir.appendingPathComponent("output")
            try Data().write(to: output)
            let sink = try FileHandle(forWritingTo: output)
            defer { try? sink.close() }
            let env = try DropJSON.decode(DropEnvelope.self, envelope ?? v.envelopeJSON)
            try QiAirDropClient.decrypt(input, to: sink, envelope: env, route: v.route)
        }
        try stream(blocks)
        XCTAssertEqual(Set(all.negativeMutations).count, 16)
        for mutation in all.negativeMutations {
            func mutated() throws {
                var aad = v.envelopeAAD, secret = v.envelopeKey, cipher = v.envelopeCipher
                switch mutation {
                case "K[0] ^= 1":
                    let key = QiKey(server: URL(string: "wss://example.org")!, raw: flip(v.K, 0))
                    secret = key.derive(DropWire.envelope)
                case "fromDeviceId = A2":
                    aad = try DropWire.profileAAD("A2")
                    cipher = v.profileCipher
                    secret = v.profileKey
                case "swap fromDeviceId and toDeviceId":
                    aad = try DropWire.lengthPrefixed(DropWire.envelope) + DropWire.route(v.transferId, v.toDeviceId, v.fromDeviceId)
                case "transferId[0] ^= 1 (raw bytes)":
                    aad = try DropWire.lengthPrefixed(DropWire.envelope) + flip(v.route, 0)
                case "index ^= 1": _ = try crypto.open(blocks[0], at: 1); return
                case "finalFlag ^= 1":
                    let bytes = blocks[0]
                    let box = try AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: crypto.nonce(0)),
                                                    ciphertext: bytes.dropLast(16), tag: bytes.suffix(16))
                    let header = crypto.aad(0)
                    _ = try AES.GCM.open(box, using: SymmetricKey(data: v.fileKey), authenticating: flip(header, header.count - 1))
                    return
                case "profileCipher[12] ^= 1":
                    cipher = flip(v.profileCipher, 12); secret = v.profileKey; aad = v.profileAAD
                case "envelopeCipher[12] ^= 1": cipher = flip(cipher, 12)
                case "block[0][0] ^= 1": return try stream([flip(blocks[0], 0), blocks[1]])
                case "lastTag[15] ^= 1": return try stream([blocks[0], flip(blocks[1], blocks[1].count - 1)])
                case "swap blocks 0 and 1": return try stream(blocks.reversed())
                case "repeat block 0": return try stream([blocks[0], blocks[0]])
                case "remove final byte": return try stream([blocks[0], blocks[1].dropLast()])
                case "append 0x00": return try stream(blocks + [Data([0])])
                case "sha256[0] ^= 1 (raw bytes, reseal envelope)":
                    var digest = SHA256()
                    for (i, block) in blocks.enumerated() { digest.update(data: try crypto.open(block, at: i)) }
                    let wrong = flip(Data(digest.finalize()), 0).dropHex
                    let json = String(decoding: v.envelopeJSON, as: UTF8.self).replacingOccurrences(of: v.sha256, with: wrong)
                    let sealed = try DropWire.seal(Data(json.utf8), key: secret, aad: aad)
                    return try stream(blocks, envelope: DropWire.open(sealed, key: secret, aad: aad))
                case "plaintextSize = 104857601": _ = try DropLayout(104857601); return
                default: XCTFail(mutation); return
                }
                _ = try DropWire.open(cipher.base64EncodedString(), key: secret, aad: aad)
            }
            XCTAssertThrowsError(try mutated(), mutation)
        }
    }

    func testValidation() throws {
        for json in [#"{"a":1,"\u0061":1}"#, #"{"a":-0}"#, #"{"a":1.0}"#, #"{"a":1e0}"#,
                     #"{"a":9007199254740992}"#, #"{"a":1,}"#, "\u{feff}{\"a\":1}"] {
            XCTAssertThrowsError(try DropJSON.decode([String:Int].self, Data(json.utf8)))
        }
        for address in ["ws://example.org", "wss://user@example.org", "ws://127.0.0.1.example.org"] {
            XCTAssertThrowsError(try QiAirDropClient(key: QiKey(server: URL(string: address)!), deviceID: "a"))
        }
        XCTAssertEqual(QiAirDropClient.sanitizeFileName("../abc\\报告\u{202e}:?.pdf. "), "报告___.pdf")
        XCTAssertEqual(QiAirDropClient.sanitizeFileName("CON.txt"), "YiQi")
        XCTAssertLessThanOrEqual(QiAirDropClient.sanitizeFileName(String(repeating: "🌱", count: 256)).utf8.count, 230)
    }
}
