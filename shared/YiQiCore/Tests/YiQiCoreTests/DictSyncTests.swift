import XCTest
@testable import YiQiCore

extension XCTestCase {
    func drain(_ sync: QiDictSync) throws {
        let done = XCTestExpectation(description: "dictionary worker, main delivery and checkpoint")
        sync.worker.async {
            DispatchQueue.main.async { sync.worker.async { done.fulfill() } }
        }
        guard XCTWaiter.wait(for: [done], timeout: 15) == .completed else {
            sync.disconnected()
            XCTFail("Dictionary worker did not drain")
            throw URLError(.timedOut)
        }
    }
}

final class DictSyncTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let payload = Data("ni hao\t你好\tc=1\n".utf8)
    private var own: URL { root.appendingPathComponent("sync/local/\(QiDictSync.file)") }
    private var db: URL { root.appendingPathComponent("rime_frost.userdb/000001.log") }
    private var calls = 0
    private var success = true

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: own.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: db.deletingLastPathComponent(), withIntermediateDirectories: true)
        try payload.write(to: db)
        try Data("installation_id: local\n".utf8).write(to: root.appendingPathComponent("installation.yaml"))
    }

    override func tearDownWithError() throws {
        // Keep failed fixtures for diagnosis. A timed-out worker may still be writing.
        if testRun?.failureCount == 0 { try FileManager.default.removeItem(at: root) }
    }

    private func state() throws -> DictCheckpoint {
        try JSONDecoder().decode(DictCheckpoint.self, from: Data(contentsOf: root.appendingPathComponent(".yiqi-dict.json")))
    }

    private func client(_ group: String = "A", transferOnly: Bool = false) throws -> QiDictSync {
        let sync = QiDictSync(userDir: root, trigger: transferOnly ? nil : QiRimeSyncClosure {
            XCTAssertFalse(Thread.isMainThread)
            self.calls += 1
            try! self.payload.write(to: self.own, options: .atomic)
            return self.success
        })
        sync.first = 3600
        sync.configure(group: group, deviceID: "self")
        sync.connected { _ in }
        try drain(sync)
        return sync
    }

    func testTwentyReconnectsAndLocalThrottle() throws {
        let sync = try client()
        sync.syncNow()
        try drain(sync)
        XCTAssertTrue(try state().bootstrapCompleted)
        calls = 0
        for _ in 0..<20 {
            sync.disconnected()
            sync.connected { _ in }
            sync.syncNow()
            try drain(sync)
        }
        XCTAssertEqual(calls, 0)
        try Data("learned".utf8).write(to: db)
        sync.syncNow()
        try drain(sync)
        XCTAssertEqual(calls, 0)
        var checkpoint = try state()
        XCTAssertGreaterThan(checkpoint.localChangeGeneration, checkpoint.exportedGeneration)
        checkpoint.lastSuccessfulMaintenanceAt = Date(timeIntervalSinceNow: -1801)
        try DictStore(root: root, scope: checkpoint.scope).save(checkpoint)
        sync.syncNow()
        try drain(sync)
        XCTAssertEqual(calls, 1)
    }

    func testDuplicateAfterDisconnectAndDiskRecovery() throws {
        var sync = try client()
        sync.syncNow()
        sync.receive(from: "peer", text: payload)
        sync.disconnected()
        try drain(sync)
        let pending = try XCTUnwrap(state().remotePending["peer"])
        sync = try client()
        sync.receive(from: "peer", text: payload)
        try drain(sync)
        XCTAssertEqual(try state().remotePending["peer"], pending)
        sync.syncNow()
        try drain(sync)
        XCTAssertEqual(try state().remoteApplied["peer"], pending)
        XCTAssertTrue(try state().remotePending.isEmpty)
        sync.receive(from: "peer", text: payload)
        sync.syncNow()
        try drain(sync)
        XCTAssertEqual(calls, 2)
        try Data("# changed\n".utf8).write(to: root.appendingPathComponent("sync/peer/\(QiDictSync.file)"))
        sync = try client()
        XCTAssertNotNil(try state().remotePending["peer"])
    }

    func testMissingDatabaseFailureAndTimeoutNeverCommit() throws {
        try FileManager.default.removeItem(at: db.deletingLastPathComponent())
        let sync = try client()
        sync.receive(from: "peer", text: payload)
        sync.syncNow()
        try drain(sync)
        XCTAssertFalse(try state().bootstrapCompleted)
        try payload.write(to: db.deletingLastPathComponent())
        success = false
        sync.syncNow()
        try drain(sync)
        XCTAssertNil(try state().lastSuccessfulMaintenanceAt)
        success = true
        sync.wait = 0
        sync.syncNow()
        try drain(sync)
        XCTAssertFalse(try state().bootstrapCompleted)
        XCTAssertNotNil(try state().remotePending["peer"])
    }

    func testSwitchGroupArchivesRemoteAndRejectsStaleWriter() throws {
        let a = try client()
        a.receive(from: "peer", text: payload)
        a.syncNow()
        try drain(a)
        let b = try client("B")
        a.receive(from: "late", text: payload)
        try drain(a)
        XCTAssertEqual(try state().scope.group, "B")
        XCTAssertFalse(try state().bootstrapCompleted)
        XCTAssertTrue(try state().remoteApplied.isEmpty)
        XCTAssertNil(try state().lastUploadedFingerprint)
        for id in ["peer", "late", "local"] {
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("sync/\(id)/\(QiDictSync.file)").path))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent(".yiqi-archive").path))
        b.disconnected()
    }

    func testRetryUploadWithoutMaintenance() throws {
        let sync = try client()
        var sends = 0
        sync.connectedWithResult { data, complete in
            sends += 1
            XCTAssertEqual(data, self.payload)
            complete(sends > 1)
        }
        sync.syncNow()
        try drain(sync)
        XCTAssertNil(try state().lastUploadedFingerprint)
        sync.syncNow()
        try drain(sync)
        XCTAssertEqual(try state().lastUploadedFingerprint, QiDictSync.fingerprint(payload))
        XCTAssertEqual(sends, 2)
        XCTAssertEqual(calls, 1)
    }

    func testReappearingBeforeQueuedCheckCancelsMaintenance() throws {
        let keyboard = try client()
        keyboard.worker.suspend()
        keyboard.setKeyboardVisible(false)
        keyboard.setKeyboardVisible(true)
        keyboard.worker.resume()
        try drain(keyboard)
        XCTAssertEqual(calls, 0)
        keyboard.setKeyboardVisible(false)
        try drain(keyboard)
        XCTAssertEqual(calls, 1)
    }

    func testUnconfirmedExportCannotLeakThroughTransferOnly() throws {
        let keyboard = try client()
        success = false
        keyboard.syncNow()
        try drain(keyboard)
        let app = try client(transferOnly: true)
        app.connected { _ in XCTFail("failed maintenance produced unconfirmed output") }
        app.syncNow()
        try drain(app)
        XCTAssertNil(try state().lastUploadedFingerprint)
    }

    func testTransferOnlyAndVisibilityAcrossProcesses() throws {
        let app = try client(transferOnly: true)
        try payload.write(to: own)
        var uploaded: Data?
        app.connected { uploaded = $0 }
        app.receive(from: "peer", text: payload)
        app.syncNow()
        try drain(app)
        XCTAssertEqual(uploaded, payload)
        XCTAssertFalse(try state().bootstrapCompleted)
        let keyboard = try client()
        keyboard.setKeyboardVisible(true)
        keyboard.syncNow()
        try drain(keyboard)
        XCTAssertEqual(calls, 0)
        XCTAssertNotNil(try state().remotePending["peer"])
        keyboard.disconnected()
        keyboard.setKeyboardVisible(false)
        try drain(keyboard)
        XCTAssertEqual(calls, 1)
        XCTAssertTrue(try state().remotePending.isEmpty)
        XCTAssertEqual(try state().lastUploadedFingerprint, QiDictSync.fingerprint(payload))
    }
}
