import Foundation
import XCTest
@testable import YiQiCore

private final class TestClipboard: QiClipboardAdapter {
    var changeCount = 0
    var isRemoteHandoff = false
    var text: String?
    var reads = 0
    func readText() -> String? { reads += 1; return text }
    func writeText(_ text: String) { self.text = text; changeCount += 1 }
}
private final class TestStorage: QiSyncStorage {
    let directory = FileManager.default.temporaryDirectory
    let deviceID = "test-device"
    var latestClip: QiCachedText?
    var lastChangeCount: Int?
}
private final class DeferredClipboard: QiClipboardAdapter {
    var changeCount = 0
    var text: String?
    var syncReads = 0
    var reads: [@Sendable (String?) -> Void] = []
    var beforeRead: (() -> Void)?
    func readText() -> String? { syncReads += 1; return "stale Handoff text" }
    func readTextAsync(_ completion: @escaping @Sendable (String?) -> Void) { beforeRead?(); reads.append(completion) }
    func writeText(_ text: String) { self.text = text; changeCount += 1 }
}
private final class AsyncOnlyClipboard: QiClipboardAdapter {
    var state = QiClipboardState(changeCount: 0)
    var synchronousTouches = 0
    var bodyReads = 0
    var writes: [(String, @Sendable (Int) -> Void)] = []
    var changeCount: Int { synchronousTouches += 1; return state.changeCount }
    func readText() -> String? { synchronousTouches += 1; return "unexpected" }
    func writeText(_ text: String) { synchronousTouches += 1 }
    func readStateAsync(_ completion: @escaping @Sendable (QiClipboardState) -> Void) { completion(state) }
    func readTextAsync(_ completion: @escaping @Sendable (String?) -> Void) { bodyReads += 1; completion("local") }
    func writeTextAsync(_ text: String, _ completion: @escaping @Sendable (Int) -> Void) { writes.append((text, completion)) }
}
private final class Socket: QiSocket, @unchecked Sendable {
    var maximumMessageSize = 0
    var response: URLResponse?
    var cancelled = false
    var pings: [@Sendable (Error?) -> Void] = []
    var sent: [URLSessionWebSocketTask.Message] = []
    var sendError: Error?
    var onSend: (() -> Void)?
    func resume() { }
    func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) { cancelled = true }
    func sendPing(pongReceiveHandler: @escaping @Sendable (Error?) -> Void) { pings.append(pongReceiveHandler) }
    func send(_ message: URLSessionWebSocketTask.Message, completionHandler: @escaping @Sendable (Error?) -> Void) {
        sent.append(message); onSend?(); completionHandler(sendError)
    }
    func receive(completionHandler: @escaping @Sendable (Result<URLSessionWebSocketTask.Message, Error>) -> Void) { }
}
private final class Sockets {
    var all: [Socket] = []
    private var onCreate: (() -> Void)?
    func make(_ request: URLRequest) -> QiSocket {
        let socket = Socket()
        all.append(socket)
        onCreate?()
        return socket
    }

    func socket(_ index: Int) throws -> Socket {
        if !all.indices.contains(index) {
            let created = XCTestExpectation(description: "socket #\(index)")
            onCreate = { [weak self] in
                if self?.all.count == index + 1 { created.fulfill() }
            }
            defer { onCreate = nil }
            _ = XCTWaiter.wait(for: [created], timeout: 10)
        }
        return try XCTUnwrap(all.dropFirst(index).first, "missing socket #\(index)")
    }
}

final class ConnectionTests: XCTestCase {
    private let key = QiKey(server: URL(string: "ws://127.0.0.1:1/v1/ws")!)
    private func drainMain() {
        let processed = expectation(description: "main queue processed pending callbacks")
        DispatchQueue.main.async { processed.fulfill() }
        wait(for: [processed], timeout: 10)
    }

    func testInviteSendFailureRestoresOriginalInviteUntilStoppedOrExpired() throws {
        let sockets = Sockets()
        let client = QiClipboardSync(clipboard: TestClipboard(), storage: TestStorage())
        client.makeSocket = sockets.make
        client.configure(key)
        defer { client.disconnect() }
        let first = try sockets.socket(0)
        client.didOpen(first)
        first.sendError = URLError(.networkConnectionLost)
        let code = try XCTUnwrap(client.startInvite())
        let second = try sockets.socket(1)
        XCTAssertTrue(first.cancelled)
        client.didOpen(second)
        XCTAssertEqual(client.inviteCode, code)
        XCTAssertEqual(second.sent.count, 1)
        client.stopInvite()
        client.reconnectNow()
        let third = try sockets.socket(2)
        client.didOpen(third)
        XCTAssertTrue(third.sent.isEmpty)
        let expired = expectation(description: "invite-end sent")
        third.onSend = { [weak third] in
            if third?.sent.count == 2 { expired.fulfill() }
        }
        client.inviteLifetime = 0
        XCTAssertNotNil(client.startInvite())
        wait(for: [expired], timeout: 10)
        XCTAssertNil(client.inviteCode)
        XCTAssertEqual(third.sent.count, 2)
        client.reconnectNow()
        let fourth = try sockets.socket(3)
        client.didOpen(fourth)
        XCTAssertTrue(fourth.sent.isEmpty)
    }

    func testRemoteHandoffIsConsumedWithoutReadingBody() {
        let clipboard = TestClipboard(), storage = TestStorage(), sockets = Sockets()
        let client = QiClipboardSync(clipboard: clipboard, storage: storage)
        client.makeSocket = sockets.make; client.configure(key)
        defer { client.disconnect() }
        clipboard.changeCount = 1; clipboard.isRemoteHandoff = true
        client.syncLocalPasteboardIfNeeded(); client.syncLocalPasteboardIfNeeded()
        XCTAssertEqual(clipboard.reads, 0)
        XCTAssertEqual(storage.lastChangeCount, 1)
        XCTAssertNil(storage.latestClip)
    }

    func testPoisonedCountIsPersistedBeforeReadAndNotRetriedAfterRestart() {
        let clipboard = DeferredClipboard(), storage = TestStorage(), sockets = Sockets()
        var client: QiClipboardSync? = QiClipboardSync(clipboard: clipboard, storage: storage)
        client!.makeSocket = sockets.make; client!.configure(key)
        clipboard.changeCount = 7
        clipboard.beforeRead = { XCTAssertEqual(storage.lastChangeCount, 7, "must commit before entering blocked read") }
        client!.syncLocalPasteboardIfNeeded()
        XCTAssertEqual(clipboard.reads.count, 1)
        XCTAssertEqual(storage.lastChangeCount, 7)
        client!.disconnect(); client = nil // The body read never returned, as with a killed extension.
        let restartedBoard = DeferredClipboard(); restartedBoard.changeCount = 7
        let restarted = QiClipboardSync(clipboard: restartedBoard, storage: storage)
        restarted.makeSocket = sockets.make; restarted.configure(key)
        defer { restarted.disconnect() }
        restarted.syncLocalPasteboardIfNeeded()
        XCTAssertTrue(restartedBoard.reads.isEmpty)
        XCTAssertEqual(restartedBoard.syncReads, 0)
    }

    func testAsyncWriteUpdatesCounterAfterCompletionWithoutSyncAPIsOrEcho() throws {
        let clipboard = AsyncOnlyClipboard(), storage = TestStorage(), sockets = Sockets()
        let client = QiClipboardSync(clipboard: clipboard, storage: storage)
        client.makeSocket = sockets.make; client.configure(key)
        defer { client.disconnect() }
        client.apply(QiClip(id: "remote", from: "other", ts: 100, text: "received"))
        XCTAssertEqual(clipboard.writes.count, 1)
        XCTAssertEqual(storage.lastChangeCount, 0)
        client.syncLocalPasteboardIfNeeded()
        XCTAssertEqual(clipboard.bodyReads, 0)
        clipboard.state.changeCount = 1; try XCTUnwrap(clipboard.writes.first).1(1)
        XCTAssertEqual(storage.lastChangeCount, 1)
        client.syncLocalPasteboardIfNeeded()
        XCTAssertEqual(clipboard.bodyReads, 0)
        XCTAssertEqual(clipboard.synchronousTouches, 0)
        XCTAssertEqual(storage.latestClip?.fromRemote, true)
    }

    func testAsyncPasteboardReadCoalescesAndCannotOverwriteRemoteArrival() throws {
        let clipboard = DeferredClipboard(), storage = TestStorage(), sockets = Sockets()
        let client = QiClipboardSync(clipboard: clipboard, storage: storage)
        client.makeSocket = sockets.make; client.configure(key)
        defer { client.disconnect() }
        clipboard.changeCount = 1
        client.syncLocalPasteboardIfNeeded()
        for _ in 0..<5 { client.syncLocalPasteboardIfNeeded() }
        XCTAssertEqual(clipboard.syncReads, 0)
        XCTAssertEqual(clipboard.reads.count, 1)
        guard clipboard.reads.count == 1 else { return }
        let remote = QiClip(id: "newer", from: "remote", ts: 100, text: "new remote content")
        client.apply(remote)
        try XCTUnwrap(clipboard.reads.first)("stale Handoff text"); drainMain()
        XCTAssertEqual(clipboard.text, remote.text)
        XCTAssertEqual(storage.latestClip, QiCachedText(text: remote.text, ts: remote.ts, fromRemote: true))
        XCTAssertEqual(storage.lastChangeCount, clipboard.changeCount)
        client.syncLocalPasteboardIfNeeded()
        XCTAssertEqual(clipboard.reads.count, 1)
    }

    func testBackgroundPasteboardReadReturnsToMainAndConsumesNilResult() throws {
        let clipboard = DeferredClipboard(), storage = TestStorage(), sockets = Sockets()
        let client = QiClipboardSync(clipboard: clipboard, storage: storage)
        client.makeSocket = sockets.make; client.configure(key)
        defer { client.disconnect() }
        clipboard.changeCount = 1
        client.syncLocalPasteboardIfNeeded()
        guard let completion = clipboard.reads.first else { return XCTFail("missing async read") }
        let processed = expectation(description: "main queue remains responsive and processes background result")
        DispatchQueue.global().async {
            completion("background clipboard")
            DispatchQueue.main.async { processed.fulfill() }
        }
        wait(for: [processed], timeout: 10)
        XCTAssertEqual(storage.latestClip?.text, "background clipboard")
        XCTAssertEqual(storage.lastChangeCount, 1)
        XCTAssertEqual(clipboard.syncReads, 0)
        clipboard.changeCount = 2
        client.syncLocalPasteboardIfNeeded()
        try XCTUnwrap(clipboard.reads.dropFirst(1).first)(nil)
        client.syncLocalPasteboardIfNeeded()
        XCTAssertEqual(clipboard.reads.count, 2, "nil/denied results must not repeatedly request a paste")
        XCTAssertEqual(storage.lastChangeCount, 2)
    }

    func testPasteboardChangeAndDisconnectExpirePendingRead() throws {
        let clipboard = DeferredClipboard(), storage = TestStorage(), sockets = Sockets()
        let client = QiClipboardSync(clipboard: clipboard, storage: storage)
        client.makeSocket = sockets.make; client.configure(key)
        defer { client.disconnect() }
        clipboard.changeCount = 1; client.syncLocalPasteboardIfNeeded()
        clipboard.changeCount = 2; client.syncLocalPasteboardIfNeeded()
        XCTAssertEqual(clipboard.reads.count, 1)
        try XCTUnwrap(clipboard.reads.first)("old copy")
        XCTAssertNil(storage.latestClip)
        client.syncLocalPasteboardIfNeeded()
        XCTAssertEqual(clipboard.reads.count, 2)
        client.disconnect(); try XCTUnwrap(clipboard.reads.dropFirst(1).first)("completed after keyboard hid")
        XCTAssertNil(storage.latestClip)
        client.configure(key); client.syncLocalPasteboardIfNeeded()
        XCTAssertEqual(clipboard.reads.count, 2, "consumed count is not retried after reconnect")
        clipboard.changeCount = 3; client.syncLocalPasteboardIfNeeded()
        XCTAssertEqual(clipboard.reads.count, 3)
        try XCTUnwrap(clipboard.reads.dropFirst(2).first)("latest copy")
        XCTAssertEqual(storage.latestClip?.text, "latest copy")
        XCTAssertEqual(storage.lastChangeCount, 3)
    }

    func testAsyncReadAlreadyAccountedByOtherProcessIsNotRepublished() throws {
        let clipboard = DeferredClipboard(), storage = TestStorage(), sockets = Sockets()
        let client = QiClipboardSync(clipboard: clipboard, storage: storage)
        client.makeSocket = sockets.make; client.configure(key)
        defer { client.disconnect() }
        clipboard.changeCount = 1; client.syncLocalPasteboardIfNeeded()
        storage.lastChangeCount = 1
        let handled = QiCachedText(text: "main app copy", ts: 100, fromRemote: false)
        storage.latestClip = handled
        try XCTUnwrap(clipboard.reads.first)("already handled by main app")
        XCTAssertEqual(storage.latestClip, handled)
        client.syncLocalPasteboardIfNeeded()
        XCTAssertEqual(clipboard.reads.count, 1)
    }

    func testEnsureAndIdenticalConfigureKeepHealthyConnection() throws {
        let sockets = Sockets(), client = QiClipboardSync(clipboard: TestClipboard(), storage: TestStorage())
        client.makeSocket = sockets.make
        client.configure(key)
        let first = try sockets.socket(0)
        client.didOpen(first)
        defer { client.disconnect() }
        for _ in 0..<3 {
            client.configure(key); client.ensureConnected()
            XCTAssertEqual(sockets.all.count, 1)
            XCTAssertFalse(first.cancelled)
            try XCTUnwrap(first.pings.last)(nil); drainMain()
        }
        XCTAssertEqual(client.status, .connected)
        XCTAssertEqual(first.pings.count, 3)
    }

    func testSilentProbeExpiresAndStalePongCannotDropReplacement() throws {
        let sockets = Sockets(), client = QiClipboardSync(clipboard: TestClipboard(), storage: TestStorage())
        client.makeSocket = sockets.make; client.probeTimeout = 0
        client.configure(key)
        let first = try sockets.socket(0)
        client.didOpen(first); client.ensureConnected()
        defer { client.disconnect() }
        let second = try sockets.socket(1)
        XCTAssertEqual(sockets.all.count, 2)
        XCTAssertTrue(first.cancelled)
        client.didOpen(second)
        try XCTUnwrap(first.pings.first)(URLError(.networkConnectionLost)); drainMain()
        XCTAssertEqual(sockets.all.count, 2)
        XCTAssertFalse(second.cancelled)
        XCTAssertEqual(client.status, .connected)
    }

    func testPingAndSendErrorsReconnectAndRetainPendingClip() throws {
        let sockets = Sockets(), client = QiClipboardSync(clipboard: TestClipboard(), storage: TestStorage())
        client.makeSocket = sockets.make
        client.configure(key)
        let first = try sockets.socket(0)
        client.didOpen(first); client.ensureConnected()
        defer { client.disconnect() }
        try XCTUnwrap(first.pings.first)(URLError(.networkConnectionLost))
        let second = try sockets.socket(1)
        XCTAssertEqual(sockets.all.count, 2)
        client.didOpen(second); second.sendError = URLError(.networkConnectionLost)
        client.onLocalCopy("retry after failed send")
        let third = try sockets.socket(2)
        XCTAssertEqual(sockets.all.count, 3)
        client.didOpen(third)
        guard case .string(let body) = third.sent.first else { return XCTFail("missing retry") }
        let frame = try JSONDecoder().decode(QiFrame.self, from: Data(body.utf8))
        XCTAssertEqual(try key.open(XCTUnwrap(frame.d)).text, "retry after failed send")
    }

    func testPathChangesSkipInitialDuplicateAndOfflineEvents() throws {
        let sockets = Sockets(), client = QiClipboardSync(clipboard: TestClipboard(), storage: TestStorage())
        client.makeSocket = sockets.make
        client.configure(key)
        let first = try sockets.socket(0)
        client.didOpen(first)
        defer { client.disconnect() }
        client.networkPathChanged("wifi", available: true)
        client.networkPathChanged("wifi", available: true)
        client.networkPathChanged("offline", available: false)
        XCTAssertTrue(first.pings.isEmpty)
        client.networkPathChanged("cellular", available: true)
        XCTAssertEqual(first.pings.count, 1)
        XCTAssertEqual(sockets.all.count, 1)
        client.disconnect()
        client.networkPathChanged("wifi", available: true)
        XCTAssertEqual(sockets.all.count, 1, "hidden keyboard must remain explicitly disconnected")
        client.ensureConnected()
        XCTAssertEqual(sockets.all.count, 2)
    }

    func testFailedOlderSendDoesNotReplaceNewerPendingCopy() throws {
        let sockets = Sockets(), client = QiClipboardSync(clipboard: TestClipboard(), storage: TestStorage())
        client.makeSocket = sockets.make
        client.configure(key)
        let first = try sockets.socket(0)
        client.didOpen(first)
        defer { client.disconnect() }
        first.sendError = URLError(.networkConnectionLost)
        client.onLocalCopy("first"); client.onLocalCopy("latest")
        let second = try sockets.socket(1)
        drainMain()
        XCTAssertEqual(sockets.all.count, 2)
        client.didOpen(second)
        guard case .string(let body) = second.sent.first else { return XCTFail("missing retry") }
        let frame = try JSONDecoder().decode(QiFrame.self, from: Data(body.utf8))
        XCTAssertEqual(try key.open(XCTUnwrap(frame.d)).text, "latest")
    }

    func testCacheReloadAndOtherProcessWriteDoNotEchoOrPrompt() {
        let clipboard = TestClipboard(), storage = TestStorage(), sockets = Sockets()
        let client = QiClipboardSync(clipboard: clipboard, storage: storage)
        client.makeSocket = sockets.make; client.configure(key)
        defer { client.disconnect() }
        let future = Int64(Date().timeIntervalSince1970 * 1000) + 60_000
        storage.latestClip = QiCachedText(text: "from main app", ts: future, fromRemote: true)
        clipboard.changeCount = 10; storage.lastChangeCount = 10
        client.reloadCachedState(); client.syncLocalPasteboardIfNeeded()
        XCTAssertEqual(clipboard.reads, 0)
        client.apply(QiClip(id: "stale", from: "remote", ts: future - 1, text: "stale"))
        XCTAssertNil(clipboard.text)
        client.onLocalCopy("new reply")
        XCTAssertEqual(storage.latestClip?.ts, future + 1)
        client.apply(QiClip(id: "new", from: "remote", ts: future + 2, text: "fresh"))
        XCTAssertEqual(storage.lastChangeCount, clipboard.changeCount)
    }
}
