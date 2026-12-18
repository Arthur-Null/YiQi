import CryptoKit
import Foundation
import XCTest
@testable import YiQiCore

private final class Clipboard: QiClipboardAdapter {
    var text: String?
    var changeCount = 0
    var reads = 0
    func readText() -> String? { reads += 1; return text }
    func writeText(_ text: String) { self.text = text; changeCount += 1 }
}
private final class Storage: QiSyncStorage {
    let directory = FileManager.default.temporaryDirectory
    let deviceID = "test-device"
    var latestClip: QiCachedText?
    var lastChangeCount: Int?
}

final class CoreTests: XCTestCase {
    func testColdStartWithPersistedChangeCountNeverReadsOrUploadsOldPasteboard() {
        let clipboard = Clipboard(), storage = Storage()
        clipboard.changeCount = 7; clipboard.text = "old local clipboard"
        storage.lastChangeCount = 7
        let remote = QiCachedText(text: "new remote clipboard", ts: 100, fromRemote: true)
        storage.latestClip = remote
        let client = QiClipboardSync(clipboard: clipboard, storage: storage)
        client.configure(QiKey(server: URL(string: "ws://127.0.0.1:1/v1/ws")!))
        defer { client.disconnect() }
        client.syncLocalPasteboardIfNeeded()
        XCTAssertEqual(clipboard.reads, 0)
        XCTAssertEqual(storage.latestClip, remote)
    }

    func testExplicitRecopyOfSameTextAdvancesLogicalClockWithoutPollingEcho() {
        let clipboard = Clipboard(), storage = Storage()
        let future = Int64(Date().timeIntervalSince1970 * 1000) + 60_000
        clipboard.text = "same text"; clipboard.changeCount = 7
        storage.lastChangeCount = 7
        storage.latestClip = QiCachedText(text: "same text", ts: future, fromRemote: true)
        let client = QiClipboardSync(clipboard: clipboard, storage: storage)
        client.configure(QiKey(server: URL(string: "ws://127.0.0.1:1/v1/ws")!))
        defer { client.disconnect() }
        clipboard.changeCount = 8
        client.syncLocalPasteboardIfNeeded()
        XCTAssertEqual(storage.latestClip?.ts, future + 1)
        XCTAssertEqual(storage.latestClip?.fromRemote, false)
        XCTAssertEqual(storage.lastChangeCount, 8)
        client.syncLocalPasteboardIfNeeded()
        XCTAssertEqual(clipboard.reads, 1)
        XCTAssertEqual(storage.latestClip?.ts, future + 1)
    }

    func testLocalCopyAfterFutureRemoteTimestampStillReachesPeer() {
        let clipboard = Clipboard(), storage = Storage()
        let future = Int64(Date().timeIntervalSince1970 * 1000) + 60_000
        storage.latestClip = QiCachedText(text: "remote", ts: future, fromRemote: true)
        let client = QiClipboardSync(clipboard: clipboard, storage: storage)
        client.configure(QiKey(server: URL(string: "ws://127.0.0.1:1/v1/ws")!))
        defer { client.disconnect() }
        client.onLocalCopy("reply")
        XCTAssertEqual(storage.latestClip?.ts, future + 1)
        let otherClipboard = Clipboard(), otherStorage = Storage()
        otherStorage.latestClip = QiCachedText(text: "remote", ts: future, fromRemote: false)
        let peer = QiClipboardSync(clipboard: otherClipboard, storage: otherStorage)
        peer.apply(QiClip(id: "reply", from: "another-device", ts: storage.latestClip!.ts, text: "reply"))
        XCTAssertEqual(otherClipboard.text, "reply")
    }

    func testTextAndDictionaryWireLimits() throws {
        let key = QiKey(server: URL(string: "wss://sync.example.com/v1/ws")!)
        let atLimit = QiClip(id: "limit", from: "test", ts: 1, text: String(repeating: "a", count: QiKey.maxText))
        XCTAssertEqual(try key.open(key.seal(atLimit)), atLimit)
        var oversized = atLimit; oversized.text += "界"
        XCTAssertThrowsError(try key.seal(oversized))
        XCTAssertThrowsError(try key.openDict(Data(repeating: 0, count: QiKey.maxDict + 1).base64EncodedString()))
        let frame = QiFrame(t: "dict", d: Data(repeating: 0, count: QiKey.maxDict).base64EncodedString(), f: "test")
        XCTAssertLessThan(try JSONEncoder().encode(frame).count, QiKey.maxFrame)
    }

    func testGzipTrailerRejectsCorruption() throws {
        let text = Data("ni hao\t你好\tc=1\n".utf8)
        var zipped = try QiGzip.compress(text)
        XCTAssertEqual(try QiGzip.decompress(zipped), text)
        zipped[zipped.count - 8] ^= 1
        XCTAssertThrowsError(try QiGzip.decompress(zipped))
    }

    func testFingerprintMatchesGoLineFiltering() {
        let a = Data("# version 1\nni hao\t你好\tc=1\n".utf8)
        let b = Data("# tick 99\nni hao\t你好\tc=1\n".utf8)
        let body = Data("ni hao\t你好\tc=1\n\n".utf8)
        XCTAssertEqual(QiDictSync.fingerprint(a), Data(SHA256.hash(data: body)))
        XCTAssertEqual(QiDictSync.fingerprint(a), QiDictSync.fingerprint(b))
        XCTAssertNotEqual(QiDictSync.fingerprint(a), QiDictSync.fingerprint(Data("ni hao\t你好\tc=2\n".utf8)))
    }

    func testSemVerAndBetaPrecedence() {
        let values = ["1.0.0-alpha", "1.0.0-alpha.1", "1.0.0-alpha.beta", "1.0.0-beta", "1.0.0-beta.2", "1.0.0-beta.11", "1.0.0-rc.1", "1.0.0"]
        for (a, b) in zip(values, values.dropFirst()) {
            XCTAssertTrue(QiReleaseChecker.isNewer(b, than: a), "\(b) <= \(a)")
            XCTAssertFalse(QiReleaseChecker.isNewer(a, than: b))
        }
        XCTAssertEqual(QiVersion("v1.2.3+build.9"), QiVersion("1.2.3"))
        XCTAssertFalse(QiReleaseChecker.isNewer("invalid", than: "1.0.0"))
        XCTAssertFalse(QiReleaseChecker.isNewer("1.0.0-", than: "1.0.0"))
    }

    func testReleaseSelectionUsesPlatformAssetAndBetaPolicy() throws {
        let entries: [[String: Any]] = [
            ["tag_name": "v2.0.0-beta.10", "draft": false, "prerelease": true, "assets": [["name": "YiQi-macOS.pkg", "browser_download_url": "https://example.com/beta.pkg"]]],
            ["tag_name": "v1.4.2", "draft": false, "prerelease": false, "assets": [["name": "YiQi-macOS.pkg", "browser_download_url": "https://example.com/stable.pkg"], ["name": "YiQi-iOS.ipa", "browser_download_url": "https://example.com/stable.ipa"]]],
            ["tag_name": "v9.0.0", "draft": true, "prerelease": false, "assets": [["name": "YiQi-iOS.ipa", "browser_download_url": "https://example.com/draft.ipa"]]],
        ]
        let data = try JSONSerialization.data(withJSONObject: entries)
        XCTAssertEqual(try QiReleaseChecker.select(data: data, assetName: "YiQi-macOS.pkg", current: "1.4.1", includeBeta: false)?.version, "1.4.2")
        XCTAssertEqual(try QiReleaseChecker.select(data: data, assetName: "YiQi-macOS.pkg", current: "1.4.1", includeBeta: true)?.version, "2.0.0-beta.10")
        XCTAssertEqual(try QiReleaseChecker.select(data: data, assetName: "YiQi-iOS.ipa", current: "1.4.1", includeBeta: true)?.download.lastPathComponent, "stable.ipa")
        XCTAssertNil(try QiReleaseChecker.select(data: data, assetName: "YiQi-iOS.ipa", current: "1.4.2", includeBeta: false))
    }

    func testPairingExchangeAndServerNormalization() throws {
        XCTAssertEqual(QiPairing.serverURL("http://127.0.0.1:8080")?.absoluteString, "ws://127.0.0.1:8080/v1/ws")
        XCTAssertNil(QiPairing.serverURL(" "))
        let key = QiKey(server: URL(string: "wss://example.com/v1/ws")!)
        let peer = P256.KeyAgreement.PrivateKey()
        let reply = try QiPairing.sealGroupKey(peer: peer.publicKey.x963Representation.base64EncodedString(), code: "123456", key: key)
        XCTAssertEqual(try QiPairing.openGroupKey(priv: peer, reply: reply, code: "123456"), key.raw)
        XCTAssertThrowsError(try QiPairing.openGroupKey(priv: peer, reply: reply, code: "999999"))
    }

    func testDictionaryDefersWhileComposingAndRejectsTraversal() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        // A timed-out worker may still be writing to the failed fixture.
        defer { if testRun?.failureCount == 0 { try? FileManager.default.removeItem(at: root) } }
        try "installation_id: 'local'\n".write(to: root.appendingPathComponent("installation.yaml"), atomically: true, encoding: .utf8)
        var idle = false, triggered = 0
        let payload = Data("# data\nni hao\t你好\tc=1\n".utf8)
        let sync = QiDictSync(userDir: root, trigger: QiRimeSyncClosure {
            triggered += 1
            guard idle else { return false }
            let file = root.appendingPathComponent("sync/local/\(QiDictSync.file)")
            try! FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try! payload.write(to: file, options: .atomic)
            return true
        })
        sync.first = 3600
        var published: [Data] = []
        sync.connected { published.append($0) }
        sync.syncNow()
        try drain(sync)
        XCTAssertEqual(triggered, 1); XCTAssertTrue(published.isEmpty)
        idle = true; sync.syncNow()
        try drain(sync)
        XCTAssertEqual(published, [payload])
        sync.receive(from: "../escape", text: payload)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("escape").path))
        sync.receive(from: "other_device", text: payload)
        try drain(sync)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("sync/other_device/\(QiDictSync.file)")), payload)
        sync.disconnected()
    }

    func testIncomingClipWritesWithoutReadingProtectedPasteboard() {
        let clipboard = Clipboard(), storage = Storage()
        let client = QiClipboardSync(clipboard: clipboard, storage: storage)
        var received: [QiClip] = []
        client.onIncomingClip = { received.append($0) }
        let clip = QiClip(id: "remote", from: "other", ts: 100, text: "remote text")
        client.apply(clip)
        XCTAssertEqual(clipboard.text, clip.text)
        XCTAssertEqual(clipboard.reads, 0)
        XCTAssertEqual(storage.latestClip?.fromRemote, true)
        client.apply(QiClip(id: "self", from: storage.deviceID, ts: 200, text: "self echo"))
        client.apply(QiClip(id: "old", from: "other", ts: 90, text: "old"))
        XCTAssertEqual(received, [clip])
        XCTAssertEqual(clipboard.changeCount, 1)
    }

    func testClientUsesInjectedStorageAndDoesNotRetainItself() {
        let clipboard = Clipboard(), storage = Storage()
        weak var released: QiClipboardSync?
        do {
            let client = QiClipboardSync(clipboard: clipboard, storage: storage)
            released = client
            XCTAssertEqual(client.status, .unpaired)
            client.onLocalCopy("unpaired")
            XCTAssertNil(storage.latestClip)
            client.configure(QiKey(server: URL(string: "ws://127.0.0.1:1/v1/ws")!))
            client.onLocalCopy("local text")
            XCTAssertEqual(storage.latestClip?.text, "local text")
            XCTAssertEqual(storage.latestClip?.fromRemote, false)
            client.disconnect()
        }
        XCTAssertNil(released)
    }
}
