import Foundation

// JSONDecoder accepts duplicate keys, a BOM and integer-valued floats.
// Check wire tokens first, leaving structural and field validation to Codable.
enum DropJSON {
    static func decode<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T {
        guard String(data: data, encoding: .utf8) != nil, !data.contains(0),
              !data.starts(with: [0xef, 0xbb, 0xbf]) else { throw QiAirDropError.invalidData }
        let decoder = JSONDecoder()
        var objects = [Set<Data>]()
        var i = data.startIndex
        while i < data.endIndex {
            let start = i
            let byte = data[i]
            i += 1
            switch byte {
            case 123:
                guard objects.count < 32 else { throw QiAirDropError.invalidData }
                objects.append([])
            case 125:
                guard objects.popLast() != nil else { throw QiAirDropError.invalidData }
            case 34:
                var escaped = false
                while i < data.endIndex && data[i] != 34 {
                    if data[i] == 92 { escaped = true; i += 1 }
                    i += 1
                }
                guard i < data.endIndex else { throw QiAirDropError.invalidData }
                let raw = data[(start + 1)..<i]
                i += 1
                let decoded = escaped ? try decoder.decode(String.self, from: data[start..<i]) : nil
                while i < data.endIndex, [9, 10, 13, 32].contains(data[i]) { i += 1 }
                if i < data.endIndex, data[i] == 58 {
                    let key = decoded.map { Data($0.utf8) } ?? Data(raw)
                    guard !objects.isEmpty, objects[objects.count - 1].insert(key).inserted
                    else { throw QiAirDropError.invalidData }
                }
            case 48...57:
                var number = Int(byte - 48)
                while i < data.endIndex, (48...57).contains(data[i]) {
                    number = number * 10 + Int(data[i] - 48)
                    guard byte != 48, number < 1 << 53 else { throw QiAirDropError.invalidData }
                    i += 1
                }
            case 45, 46, 43, 69, 47: throw QiAirDropError.invalidData
            case 101 where start > data.startIndex && (48...57).contains(data[start - 1]):
                throw QiAirDropError.invalidData
            case 44:
                var next = i
                while next < data.endIndex, [9, 10, 13, 32].contains(data[next]) { next += 1 }
                guard next < data.endIndex, ![93, 125].contains(data[next]) else { throw QiAirDropError.invalidData }
            default: break
            }
        }
        return try decoder.decode(type, from: data)
    }
}

public struct QiAirDropProfile: Codable, Sendable, Equatable {
    public let name, platform, formFactor: String
    public let updatedAt: Int64

    public init(name: String, platform: String, formFactor: String,
                updatedAt: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) {
        self.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        self.platform = platform
        self.formFactor = formFactor
        self.updatedAt = updatedAt
    }

    func validate() throws {
        guard (1...128).contains(name.utf8.count), name == name.trimmingCharacters(in: .whitespacesAndNewlines),
              !name.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }),
              ["macos", "ios", "android", "windows", "linux"].contains(platform),
              ["desktop", "mobile", "tablet"].contains(formFactor), (0..<(1 << 53)).contains(updatedAt)
        else { throw QiAirDropError.invalidData }
    }
}

public struct QiAirDropDevice: Identifiable, Sendable {
    public let id: String
    /// nil means authentication or profile validation failed. Disable sending to this row.
    public let profile: QiAirDropProfile?
    public let online: Bool
    public let lastSeenAt: Int64
}

struct DropDeviceRow: Decodable {
    let deviceId, profileCipher: String
    let online: Bool
    let lastSeenAt: Int64

    func device(key: QiKey) throws -> QiAirDropDevice {
        let aad = try DropWire.profileAAD(deviceId)
        func profile() throws -> QiAirDropProfile {
            let bytes = try DropWire.open(profileCipher, key: key.derive(DropWire.profile), aad: aad)
            let profile = try DropJSON.decode(QiAirDropProfile.self, bytes)
            try profile.validate()
            return profile
        }
        return QiAirDropDevice(id: deviceId, profile: try? profile(), online: online, lastSeenAt: lastSeenAt)
    }
}

struct DropCreation: Codable, Equatable, Sendable {
    let transferId, fromDeviceId, toDeviceId: String
    let plaintextSize, chunkCount, ciphertextSize: Int
    let envelopeCipher: String

    func envelope(key: QiKey) throws -> DropEnvelope {
        let layout = try DropLayout(plaintextSize)
        guard layout.count == chunkCount, layout.encryptedSize == ciphertextSize else { throw QiAirDropError.invalidData }
        let route = try DropWire.route(transferId, fromDeviceId, toDeviceId)
        let bytes = try DropWire.open(envelopeCipher, key: key.derive(DropWire.envelope),
                                      aad: DropWire.lengthPrefixed(DropWire.envelope) + route)
        let envelope = try DropJSON.decode(DropEnvelope.self, bytes)
        try envelope.validate()
        guard envelope.plaintextSize == plaintextSize else { throw QiAirDropError.invalidData }
        return envelope
    }
}

public struct QiAirDropTransfer: Identifiable, Sendable {
    public enum State: String, Decodable, Sendable {
        case uploading, ready, received, cancelled, rejected, expired
    }

    public let id, fromDeviceID, toDeviceID: String
    public let state: State
    public let createdAt, expiresAt: Int64
    public let committedAt, finishedAt: Int64?
    public let nextChunk: Int?
    public let fileName, mimeType: String?
    public var plaintextSize: Int? { creation?.plaintextSize }
    let creation: DropCreation?
}

public struct QiAirDropTransfers: Sendable {
    public let inbox, sent: [QiAirDropTransfer]
}

struct DropRow: Decodable {
    let transferId, fromDeviceId, toDeviceId: String
    let state: QiAirDropTransfer.State
    let createdAt, expiresAt: Int64
    let committedAt, finishedAt: Int64?
    let nextChunk: Int?
    let creation: DropCreation?

    enum CodingKeys: CodingKey {
        case transferId, fromDeviceId, toDeviceId, state, createdAt, expiresAt, committedAt, finishedAt, nextChunk
        case plaintextSize, ciphertextSize, chunkCount, envelopeCipher
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        transferId = try c.decode(String.self, forKey: .transferId)
        fromDeviceId = try c.decode(String.self, forKey: .fromDeviceId)
        toDeviceId = try c.decode(String.self, forKey: .toDeviceId)
        _ = try DropWire.route(transferId, fromDeviceId, toDeviceId)
        state = try c.decode(QiAirDropTransfer.State.self, forKey: .state)
        createdAt = try c.decode(Int64.self, forKey: .createdAt)
        expiresAt = try c.decode(Int64.self, forKey: .expiresAt)
        committedAt = try c.decode(Int64?.self, forKey: .committedAt)
        finishedAt = try c.decode(Int64?.self, forKey: .finishedAt)
        if state == .ready || state == .uploading {
            let payload = try DropCreation(from: decoder)
            let cursor = try c.decode(Int.self, forKey: .nextChunk)
            let layout = try DropLayout(payload.plaintextSize)
            guard layout.count == payload.chunkCount, layout.encryptedSize == payload.ciphertextSize,
                  (0...layout.count).contains(cursor), finishedAt == nil,
                  state == .ready ? (committedAt != nil && cursor == layout.count) : committedAt == nil
            else { throw QiAirDropError.invalidData }
            creation = payload
            nextChunk = cursor
        } else {
            guard finishedAt != nil, !c.contains(.nextChunk), !c.contains(.plaintextSize),
                  !c.contains(.ciphertextSize), !c.contains(.chunkCount), !c.contains(.envelopeCipher),
                  (state != .received && state != .rejected) || committedAt != nil
            else { throw QiAirDropError.invalidData }
            creation = nil
            nextChunk = nil
        }
    }

    func transfer(key: QiKey, deviceID: String, inbox: Bool) throws -> QiAirDropTransfer {
        guard inbox ? (toDeviceId == deviceID && committedAt != nil) : fromDeviceId == deviceID
        else { throw QiAirDropError.invalidDevice }
        // Keep corrupt entries individually rejectable without hiding other transfers.
        let envelope = try? creation?.envelope(key: key)
        let name = envelope.map { QiAirDropClient.sanitizeFileName($0.fileName, transferID: transferId) }
        return QiAirDropTransfer(id: transferId, fromDeviceID: fromDeviceId, toDeviceID: toDeviceId,
                                 state: state, createdAt: createdAt, expiresAt: expiresAt,
                                 committedAt: committedAt, finishedAt: finishedAt, nextChunk: nextChunk,
                                 fileName: name, mimeType: envelope?.mimeType, creation: creation)
    }
}
