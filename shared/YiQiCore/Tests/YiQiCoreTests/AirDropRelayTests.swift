#if os(macOS)
import Foundation
import XCTest
import CryptoKit
@testable import YiQiCore

private final class DropHost: QiClipboardAdapter, QiSyncStorage {
    let deviceID: String
    let directory: URL
    init(_ id: String, _ root: URL) { deviceID = id; directory = root }
    var latestClip: QiCachedText?
    var changeCount = 0
    func readText() -> String? { nil }
    func writeText(_ text: String) {}
}

final class AirDropRelayTests: XCTestCase {
    @MainActor
    func testLiveRelay() async throws {
        let fm = FileManager.default
        var repo = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { repo.deleteLastPathComponent() }
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let generated = try QiAirDropClient.persistentDeviceID(in: root)
        XCTAssertTrue(DropWire.hex(generated))
        XCTAssertEqual(generated, try QiAirDropClient.persistentDeviceID(in: root))
        let binary = root.appendingPathComponent("relay")
        let build = Process()
        build.currentDirectoryURL = repo.appendingPathComponent("sync")
        build.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        build.arguments = ["go", "build", "-mod=readonly", "-o", binary.path, "./cmd/yiqi-relay"]
        try build.run()
        build.waitUntilExit()
        guard build.terminationStatus == 0 else { return XCTFail("Go relay build failed") }

        func start(_ enabled: Bool) async throws -> (Process, QiKey) {
            let deadline = ProcessInfo.processInfo.systemUptime + 15
            while ProcessInfo.processInfo.systemUptime < deadline {
                let address = "127.0.0.1:\(Int.random(in: 20000...59000))"
                let key = QiKey(server: URL(string: "ws://" + address + "/v1/ws")!)
                let dir = root.appendingPathComponent(address)
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
                try Data(key.verifier.utf8).write(to: dir.appendingPathComponent("verifier"))
                let relay = Process()
                relay.executableURL = binary
                relay.arguments = ["serve", "-listen", address, "-data", dir.path, "-airdrop=\(enabled)", "-reserve-bytes=0"]
                try relay.run()
                var ready = false
                defer {
                    if !ready {
                        if relay.isRunning { relay.terminate() }
                        relay.waitUntilExit()
                    }
                }
                var request = URLRequest(url: URL(string: "http://" + address + "/v1/capabilities")!,
                                         cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 1)
                request.setValue("Bearer " + key.authToken, forHTTPHeaderField: "Authorization")
                request.setValue("probe", forHTTPHeaderField: "X-YiQi-Device-ID")
                while relay.isRunning && ProcessInfo.processInfo.systemUptime < deadline {
                    if let (_, response) = try? await URLSession.shared.data(for: request) {
                        guard let http = response as? HTTPURLResponse,
                              http.statusCode == (enabled ? 200 : 404),
                              http.value(forHTTPHeaderField: "Cache-Control") == "no-store",
                              relay.isRunning else { break }
                        ready = true
                        return (relay, key)
                    }
                    try await Task.sleep(nanoseconds: 25_000_000)
                }
            }
            throw URLError(.timedOut)
        }
        let (legacy, oldKey) = try await start(false)
        defer { legacy.terminate(); legacy.waitUntilExit() }
        let supported = try await QiAirDropClient(key: oldKey, deviceID: "old").probeCapabilities()
        XCTAssertFalse(supported)

        let (relay, key) = try await start(true)
        defer { relay.terminate(); relay.waitUntilExit() }
        let a = try QiAirDropClient(key: key, deviceID: "A1", stateDirectory: root)
        let b = try QiAirDropClient(key: key, deviceID: "B2", stateDirectory: root)
        let enabled = try await a.probeCapabilities()
        XCTAssertTrue(enabled)
        let profile = QiAirDropProfile(name: "电脑🌱", platform: "macos", formFactor: "desktop")
        try await a.registerDevice(profile: profile)
        try await b.registerDevice(profile: .init(name: "手机", platform: "ios", formFactor: "mobile"))
        let keyboard = DropHost("B2", root), host = DropHost("A1", root)
        let kb = QiClipboardSync(clipboard: keyboard, storage: keyboard, role: .keyboard)
        let app = QiClipboardSync(clipboard: host, storage: host, role: .host)
        defer { kb.disconnect(); app.disconnect() }
        let probed = expectation(description: "keyboard capability probe")
        let online = expectation(description: "host devices-changed")
        let received = expectation(description: "file-received")
        let readyEvent = expectation(description: "file-ready")
        let cancelledEvent = expectation(description: "file-cancelled")
        var pending: [QiAirDropEvent.Kind: XCTestExpectation] = [
            .devicesChanged: online, .fileReceived: received, .fileReady: readyEvent, .fileCancelled: cancelledEvent
        ]
        var probes = 0
        kb.onAirDropProbe = {
            if (try? $0.get()) == true { probes += 1; probed.fulfill() }
        }
        app.onAirDropEvent = { pending.removeValue(forKey: $0.t)?.fulfill() }
        kb.configure(key)
        app.configure(key)
        await fulfillment(of: [probed, online], timeout: 15)
        XCTAssertEqual(probes, 1)
        let devices = try await a.fetchDevices()
        XCTAssertEqual(devices.first { $0.id == "A1" }?.profile, profile)
        XCTAssertEqual(devices.first { $0.id == "A1" }?.online, true)
        XCTAssertEqual(devices.first { $0.id == "B2" }?.online, false)
        kb.disconnect()

        let file = root.appendingPathComponent("报告🌱.bin")
        let block = Data(repeating: 37, count: DropWire.chunk)
        try block.write(to: file)
        let output = try FileHandle(forWritingTo: file)
        for _ in 0..<200 { try output.write(contentsOf: block) }
        try output.close()
        let ready = try await a.sendFile(fileURL: file, toDeviceID: "B2")
        XCTAssertEqual(ready.state, .ready)
        let payload = root.appendingPathComponent("127.0.0.1:\(key.server.port!)/groups/\(key.verifier)/airdrop/transfers/\(ready.id)/payload.bin")
        XCTAssertTrue(fm.fileExists(atPath: payload.path))
        let inbox = try await b.fetchTransfers().inbox
        XCTAssertEqual(inbox.first?.fileName, file.lastPathComponent)
        let incoming = try XCTUnwrap(inbox.first)
        // Corrupt the final tag after commit, leaving the relay's metadata untouched.
        let corrupt = try FileHandle(forUpdating: payload)
        let last = try corrupt.seekToEnd() - 1
        try corrupt.seek(toOffset: last)
        let byte = try corrupt.exact(1)[0]
        try corrupt.seek(toOffset: last)
        try corrupt.write(contentsOf: Data([byte ^ 1]))
        let bad = root.appendingPathComponent("bad")
        do {
            _ = try await b.receiveTransfer(incoming, toDirectory: bad)
            XCTFail("corrupt payload published")
        } catch CryptoKitError.authenticationFailure {}
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: bad.path), [])
        let stillReady = try await a.fetchTransfers().sent.first?.state
        XCTAssertEqual(stillReady, .ready)
        XCTAssertTrue(fm.fileExists(atPath: payload.path))
        try corrupt.seek(toOffset: last)
        try corrupt.write(contentsOf: Data([byte]))
        try corrupt.close()
        let saved = try await b.receiveTransfer(incoming, toDirectory: root)
        XCTAssertEqual(saved.lastPathComponent, "报告🌱 (1).bin")
        XCTAssertFalse(fm.fileExists(atPath: payload.path))
        let input = try FileHandle(forReadingFrom: saved)
        for _ in 0..<200 { try autoreleasepool { let bytes = try input.exact(block.count); XCTAssertEqual(bytes, block) } }
        try input.requireEOF()
        try input.close()
        let sent = try await a.fetchTransfers().sent
        XCTAssertEqual(sent.first?.state, .received)
        let restarted = try QiAirDropClient(key: key, deviceID: "B2", stateDirectory: root)
        let same = try await restarted.receiveTransfer(incoming, toDirectory: root)
        XCTAssertEqual(saved, same)

        // Simulate a lost PUT response. Re-enter with the unchanged creation and ciphertext.
        let source = root.appendingPathComponent("resume.bin")
        try block.write(to: source)
        let writer = try FileHandle(forWritingTo: source)
        for _ in 0..<8 { try writer.write(contentsOf: block) }
        try writer.close()
        let stage = root.appendingPathComponent("stage")
        try Data().write(to: stage)
        let snapshot = try FileHandle(forUpdating: stage)
        let creation = try await a.prepare(source, to: "B2", output: snapshot)
        let transport = try DropHTTP(key: key, deviceID: "A1")
        _ = try await transport.call("POST", "transfers", body: JSONEncoder().encode(creation), status: [201])
        try snapshot.seek(toOffset: 0)
        let first = try snapshot.exact(DropWire.chunk + 16)
        _ = try await transport.call("PUT", "transfers/\(creation.transferId)/chunks?startChunk=0",
                                     body: first, binary: true)
        let partial = try await a.fetchTransfers().sent.first { $0.id == creation.transferId }
        XCTAssertEqual(partial?.nextChunk, 1)
        let resumed = try await a.upload(creation, snapshot: snapshot, progress: nil)
        try snapshot.close()
        XCTAssertEqual(resumed.state, .ready)

        // Simulate process death after durable publication but before ACK.
        let reader = try DropHTTP(key: key, deviceID: "B2")
        let download = try await reader.download(creation, progress: nil)
        defer { try? fm.removeItem(at: download) }
        let record = await b.stateDirectory.appendingPathComponent(resumed.id + ".json")
        let destination = root.appendingPathComponent("recovered")
        let savedFile = try await b.publish(download, directory: destination, creation: creation,
                                            envelope: creation.envelope(key: key), record: record)
        let beforeRestart = try await a.fetchTransfers().sent.first { $0.id == resumed.id }
        XCTAssertEqual(beforeRestart?.state, .ready)
        let recovered = try await restarted.fetchTransfers().inbox.first { $0.id == resumed.id }
        XCTAssertEqual(recovered?.state, .received)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: destination.path), [savedFile.lastPathComponent])

        let empty = root.appendingPathComponent("empty")
        try Data().write(to: empty)
        try await b.sendFile(fileURL: empty, toDeviceID: "A1")
        let reverse = try await a.fetchTransfers().inbox
        let result = try await a.receiveTransfer(XCTUnwrap(reverse.first), toDirectory: root)
        XCTAssertEqual(try result.resourceValues(forKeys: [.fileSizeKey]).fileSize, 0)
        let rejected = try await a.sendFile(fileURL: empty, toDeviceID: "B2")
        try await b.cancelTransfer(id: rejected.id)
        let cancelled = try await a.sendFile(fileURL: empty, toDeviceID: "B2")
        try await a.cancelTransfer(id: cancelled.id)
        let states = try await a.fetchTransfers().sent
        XCTAssertEqual(states.first { $0.id == rejected.id }?.state, .rejected)
        XCTAssertEqual(states.first { $0.id == cancelled.id }?.state, .cancelled)
        try await a.removeDevice(id: "B2")
        let remaining = try await a.fetchDevices()
        XCTAssertEqual(remaining.map(\.id), ["A1"])
        await fulfillment(of: [received, readyEvent, cancelledEvent], timeout: 15)
    }
}
#endif
