import XCTest
@testable import YiQiCore

extension XCTestCase {
    func drain(_ sync: QiDictSync) {
        let done = expectation(description: "dictionary check, main delivery and checkpoint")
        sync.worker.async {
            DispatchQueue.main.async { sync.worker.async { done.fulfill() } }
        }
        wait(for: [done], timeout: 3)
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

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }

    private func state() throws -> DictCheckpoint {
        try JSONDecoder().decode(DictCheckpoint.self, from: Data(contentsOf: root.appendingPathComponent(".yiqi-dict.json")))
    }

    private func client(_ group: String = "A", transferOnly: Bool = false) -> QiDictSync {
        let sync = QiDictSync(userDir: root, trigger: transferOnly ? nil : QiRimeSyncClosure {
            XCTAssertFalse(Thread.isMainThread)
            self.calls += 1
            try! self.payload.write(to: self.own, options: .atomic)
            return self.success
        })
        sync.configure(group: group, deviceID: "self")
        sync.connected { _ in }
        drain(sync)
        return sync
    }

    func testTwentyReconnectsAndLocalThrottle() throws {
        let sync = client()
        sync.syncNow()
        drain(sync)
        XCTAssertTrue(try state().bootstrapCompleted)
        calls = 0
        for _ in 0..<20 {
            sync.disconnected()
            sync.connected { _ in }
            sync.syncNow()
            drain(sync)
        }
        XCTAssertEqual(calls, 0)
        try Data("learned".utf8).write(to: db)
        sync.syncNow()
        drain(sync)
        XCTAssertEqual(calls, 0)
        var checkpoint = try state()
        XCTAssertGreaterThan(checkpoint.localChangeGeneration, checkpoint.exportedGeneration)
        checkpoint.lastSuccessfulMaintenanceAt = Date(timeIntervalSinceNow: -1801)
        try DictStore(root: root, scope: checkpoint.scope).save(checkpoint)
        sync.syncNow()
        drain(sync)
        XCTAssertEqual(calls, 1)
    }

    func testDuplicateAfterDisconnectAndDiskRecovery() throws {
        var sync = client()
        sync.syncNow()
        sync.receive(from: "peer", text: payload)
        sync.disconnected()
        drain(sync)
        let pending = try XCTUnwrap(state().remotePending["peer"])
        sync = client()
        sync.receive(from: "peer", text: payload)
        drain(sync)
        XCTAssertEqual(try state().remotePending["peer"], pending)
        sync.syncNow()
        drain(sync)
        XCTAssertEqual(try state().remoteApplied["peer"], pending)
        XCTAssertTrue(try state().remotePending.isEmpty)
        sync.receive(from: "peer", text: payload)
        sync.syncNow()
        drain(sync)
        XCTAssertEqual(calls, 2)
        try Data("# changed\n".utf8).write(to: root.appendingPathComponent("sync/peer/\(QiDictSync.file)"))
        sync = client()
        XCTAssertNotNil(try state().remotePending["peer"])
    }

    func testMissingDatabaseFailureAndTimeoutNeverCommit() throws {
        try FileManager.default.removeItem(at: db.deletingLastPathComponent())
        let sync = client()
        sync.receive(from: "peer", text: payload)
        sync.syncNow()
        drain(sync)
        XCTAssertFalse(try state().bootstrapCompleted)
        try payload.write(to: db.deletingLastPathComponent())
        success = false
        sync.syncNow()
        drain(sync)
        XCTAssertNil(try state().lastSuccessfulMaintenanceAt)
        success = true
        sync.wait = 0
        sync.syncNow()
        drain(sync)
        XCTAssertFalse(try state().bootstrapCompleted)
        XCTAssertNotNil(try state().remotePending["peer"])
    }

    func testSwitchGroupArchivesRemoteAndRejectsStaleWriter() throws {
        let a = client()
        a.receive(from: "peer", text: payload)
        a.syncNow()
        drain(a)
        let b = client("B")
        a.receive(from: "late", text: payload)
        drain(a)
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
        let sync = client()
        var sends = 0
        sync.connectedWithResult { data, complete in
            sends += 1
            XCTAssertEqual(data, self.payload)
            complete(sends > 1)
        }
        sync.syncNow()
        drain(sync)
        XCTAssertNil(try state().lastUploadedFingerprint)
        sync.syncNow()
        drain(sync)
        XCTAssertEqual(try state().lastUploadedFingerprint, QiDictSync.fingerprint(payload))
        XCTAssertEqual(sends, 2)
        XCTAssertEqual(calls, 1)
    }

    func testReappearingBeforeQueuedCheckCancelsMaintenance() throws {
        let keyboard = client()
        keyboard.worker.suspend()
        keyboard.setKeyboardVisible(false)
        keyboard.setKeyboardVisible(true)
        keyboard.worker.resume()
        drain(keyboard)
        XCTAssertEqual(calls, 0)
        keyboard.setKeyboardVisible(false)
        drain(keyboard)
        XCTAssertEqual(calls, 1)
    }

    func testUnconfirmedExportCannotLeakThroughTransferOnly() throws {
        let keyboard = client()
        success = false
        keyboard.syncNow()
        drain(keyboard)
        let app = client(transferOnly: true)
        app.connected { _ in XCTFail("failed maintenance produced unconfirmed output") }
        app.syncNow()
        drain(app)
        XCTAssertNil(try state().lastUploadedFingerprint)
    }

    func testTransferOnlyAndVisibilityAcrossProcesses() throws {
        let app = client(transferOnly: true)
        try payload.write(to: own)
        var uploaded: Data?
        app.connected { uploaded = $0 }
        app.receive(from: "peer", text: payload)
        app.syncNow()
        drain(app)
        XCTAssertEqual(uploaded, payload)
        XCTAssertFalse(try state().bootstrapCompleted)
        let keyboard = client()
        keyboard.setKeyboardVisible(true)
        keyboard.syncNow()
        drain(keyboard)
        XCTAssertEqual(calls, 0)
        XCTAssertNotNil(try state().remotePending["peer"])
        keyboard.disconnected()
        keyboard.setKeyboardVisible(false)
        drain(keyboard)
        XCTAssertEqual(calls, 1)
        XCTAssertTrue(try state().remotePending.isEmpty)
        XCTAssertEqual(try state().lastUploadedFingerprint, QiDictSync.fingerprint(payload))
    }
}
