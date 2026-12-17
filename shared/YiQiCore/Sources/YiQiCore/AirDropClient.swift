import Foundation
import CryptoKit

/// One client per paired host. Probe before registration, refresh both lists on reconnect and foreground.
public actor QiAirDropClient {
    /// Plaintext bytes transferred and total bytes. Callbacks run outside the main actor.
    public typealias Progress = @Sendable (Int, Int) -> Void
    public nonisolated let deviceID: String
    let key: QiKey
    let http: DropHTTP
    let stateDirectory: URL
    var receiving = Set<String>()

    public init(key: QiKey, deviceID: String, stateDirectory: URL? = nil) throws {
        self.key = key
        self.deviceID = deviceID
        http = try DropHTTP(key: key, deviceID: deviceID)
        let root = try stateDirectory ?? FileManager.default.url(for: .applicationSupportDirectory,
            in: .userDomainMask, appropriateFor: nil, create: true)
        self.stateDirectory = root.appendingPathComponent("YiQiAirDrop/\(key.verifier)/\(deviceID.utf8.dropHex)")
    }

    /// For a host with no existing QiSyncStorage ID. Share the result with the WS adapter.
    public static func persistentDeviceID(in directory: URL) throws -> String {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let file = directory.appendingPathComponent("device-id")
        let generated = DropWire.random(16).dropHex
        do {
            try Data(generated.utf8).write(to: file, options: .withoutOverwriting)
            return generated
        } catch CocoaError.fileWriteFileExists {
            let input = try FileHandle.dropInput(file)
            defer { try? input.close() }
            guard let data = try input.read(upToCount: 65), let id = String(data: data, encoding: .utf8),
                  DropWire.device(id) else { throw QiAirDropError.invalidDevice }
            return id
        }
    }

    public func probeCapabilities() async throws -> Bool { try await http.probe() }

    @discardableResult
    public func registerDevice(profile: QiAirDropProfile) async throws -> QiAirDropDevice {
        try profile.validate()
        let cipher = try DropWire.seal(JSONEncoder().encode(profile), key: key.derive(DropWire.profile),
                                       aad: DropWire.profileAAD(deviceID))
        let body = try JSONEncoder().encode(["profileCipher": cipher])
        let data = try await http.call("PUT", "devices/me", body: body)
        let row = try DropJSON.decode(DropDeviceRow.self, data)
        guard row.deviceId == deviceID, row.profileCipher == cipher else { throw QiAirDropError.invalidData }
        return try row.device(key: key)
    }

    public func fetchDevices() async throws -> [QiAirDropDevice] {
        struct List: Decodable { let devices: [DropDeviceRow] }
        let data = try await http.call("GET", "devices")
        return try DropJSON.decode(List.self, data).devices.map { try $0.device(key: key) }
    }

    public func removeDevice(id: String) async throws {
        guard DropWire.device(id), id != deviceID else { throw QiAirDropError.invalidDevice }
        _ = try await http.call("DELETE", "devices/" + id, status: [204])
    }

    public func fetchTransfers() async throws -> QiAirDropTransfers {
        let list = try await transferList()
        // Only retry ACK for an authenticated ready entry with a previously journaled local copy.
        var changed = false
        for entry in list.inbox where entry.state == .ready && !receiving.contains(entry.id) {
            try Task.checkCancellation()
            if try await acknowledgeSaved(entry) { changed = true }
        }
        return changed ? try await transferList() : list
    }

    func transferList() async throws -> QiAirDropTransfers {
        struct List: Decodable { let inbox, sent: [DropRow] }
        let data = try await http.call("GET", "transfers")
        let list = try DropJSON.decode(List.self, data)
        return try QiAirDropTransfers(
            inbox: list.inbox.map { try $0.transfer(key: key, deviceID: deviceID, inbox: true) },
            sent: list.sent.map { try $0.transfer(key: key, deviceID: deviceID, inbox: false) })
    }

    public func cancelTransfer(id: String) async throws {
        guard DropWire.hex(id) else { throw QiAirDropError.invalidData }
        _ = try await http.call("DELETE", "transfers/" + id, status: [204])
    }
}
