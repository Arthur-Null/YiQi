import CryptoKit
import Foundation
import XCTest
import YiQiCore

// C3, C5, C7, C9: Go and Swift consume the same committed wire fixtures.
final class GoldenVectorsTests: XCTestCase {
    private struct Frame: Codable { let t: String; let d: String; var f: String? }
    private struct Pair: Decodable { let key, server, pairCode, authToken, verifier: String }
    private struct ClipVector: Decodable { let key: String; let clip: QiClip; let frame: Frame }
    private struct DictVector: Decodable {
        let key, text: String
        let frame: Frame
        let boundary: Boundary
        struct Boundary: Decodable { let maxDict, maxFrame, plaintextBytes: Int }
    }
    private struct Wrong: Decodable { let key: String; let clipFrame, dictFrame: Frame }

    private func load<T: Decodable>(_ name: String, as: T.Type) throws -> T {
        let bundled = Bundle(for: Self.self).url(forResource: name, withExtension: "json")
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("tests/vectors/\(name).json")
        return try JSONDecoder().decode(T.self, from: Data(contentsOf: bundled ?? source))
    }

    func testGoWireFixturesAndExportSwiftFrames() throws {
        let p = try load("pair_and_derive", as: Pair.self)
        let key = QiKey(server: try XCTUnwrap(URL(string: p.server)), raw: try XCTUnwrap(Data(base64URL: p.key)))
        XCTAssertEqual(key.authToken, p.authToken)
        XCTAssertEqual(key.verifier, p.verifier)
        let parsed = try XCTUnwrap(QiKey(pairCode: p.pairCode))
        XCTAssertEqual(parsed.raw, key.raw)
        XCTAssertEqual(parsed.server, key.server)
        XCTAssertEqual(key.pairCode, p.pairCode)
        // C7: The canonical emitted pairing code also parses back without loss.
        let ownPair = try XCTUnwrap(QiKey(pairCode: key.pairCode))
        XCTAssertEqual(ownPair.raw, key.raw)
        XCTAssertEqual(ownPair.server, key.server)

        let c = try load("clip_long_cn", as: ClipVector.self)
        XCTAssertEqual(try key.open(c.frame.d), c.clip)
        XCTAssertGreaterThan(c.clip.text.count, 4000)
        let d = try load("dict_snapshot", as: DictVector.self)
        XCTAssertEqual(try key.openDict(d.frame.d), Data(d.text.utf8))
        XCTAssertEqual(QiKey.maxDict, d.boundary.maxDict)
        XCTAssertLessThan(((QiKey.maxDict + 2) / 3) * 4 + 1024, d.boundary.maxFrame)
        XCTAssertThrowsError(try key.open(d.frame.d))
        XCTAssertThrowsError(try key.openDict(c.frame.d))
        let w = try load("wrong_group_key", as: Wrong.self)
        let wrong = QiKey(server: key.server, raw: try XCTUnwrap(Data(base64URL: w.key)))
        XCTAssertThrowsError(try wrong.open(w.clipFrame.d))
        XCTAssertThrowsError(try wrong.openDict(w.dictFrame.d))

        // C5, C9: CI feeds real Swift AES-GCM/gzip output back through Go Open/OpenDict.
        let output: [String: Any] = [
            "key": p.key,
            "clipFrame": ["t": "clip", "d": try key.seal(c.clip)],
            "dictFrame": ["t": "dict", "f": "swift", "d": try key.sealDict(Data(d.text.utf8))],
        ]
        let path = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("yiqi-swift-frames.json")
        let data = try JSONSerialization.data(withJSONObject: output, options: [.sortedKeys])
        try data.write(to: path)
        let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.json")
        attachment.name = "yiqi-swift-frames.json"
        attachment.lifetime = .keepAlways
        add(attachment)
        print("YIQI_SWIFT_FRAMES=\(path.path)")
    }

    func testDictSenderRejectsOversize() throws {
        let key = QiKey(server: try XCTUnwrap(URL(string: "wss://sync.example.com/v1/ws")))
        var bytes = [UInt8](repeating: 0, count: QiKey.maxDict + 65536)
        XCTAssertEqual(SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes), errSecSuccess)
        XCTAssertThrowsError(try key.sealDict(Data(bytes)))
    }
}
