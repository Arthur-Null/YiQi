import Foundation

public enum QiAirDropRole: String, Codable, Sendable { case host, keyboard }

public struct QiAirDropEvent: Decodable, Sendable, Equatable {
    public enum Kind: String, Decodable, Sendable {
        case devicesChanged = "devices-changed"
        case fileReady = "file-ready"
        case fileReceived = "file-received"
        case fileCancelled = "file-cancelled"
    }
    public let t: Kind
    public let transferId: String?

    static func parse(_ data: Data) -> Self? {
        guard let event = try? DropJSON.decode(Self.self, data),
              event.t == .devicesChanged ? event.transferId == nil : DropWire.hex(event.transferId ?? "")
        else { return nil }
        return event
    }
}

struct DropHello: Encodable {
    let t = "hello"
    let deviceId: String
    let role: QiAirDropRole
    let capabilities: [String]
}
