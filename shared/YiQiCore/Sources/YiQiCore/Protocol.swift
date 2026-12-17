import CryptoKit
import Foundation

public enum QiProtocolLimits {
    public static let maxText = 1 << 20
    public static let maxDict = 2560 << 10
    public static let maxFrame = 4 << 20
}

public struct QiKey: Sendable {
    public let server: URL
    public let raw: Data

    public init?(pairCode: String) {
        guard let c = URLComponents(string: pairCode.trimmingCharacters(in: .whitespacesAndNewlines)),
              c.scheme == "qi", c.host == "pair",
              let s = c.queryItems?.first(where: { $0.name == "s" })?.value, let url = URL(string: s),
              let k = c.queryItems?.first(where: { $0.name == "k" })?.value, let raw = Data(base64URL: k),
              raw.count == 32
        else { return nil }
        server = url
        self.raw = raw
    }

    public init(server: URL, raw: Data) {
        self.server = server
        self.raw = raw
    }

    public init(server: URL) {
        self.server = server
        raw = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
    }

    public var pairCode: String {
        // C5, C7: Canonical percent escaping matches Go net/url.QueryEscape.
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.~")
        let serverValue = server.absoluteString.addingPercentEncoding(withAllowedCharacters: allowed)!
            .replacingOccurrences(of: "%20", with: "+")
        return "qi://pair?s=\(serverValue)&k=\(raw.base64URL)"
    }

    public var verifier: String { Data(SHA256.hash(data: Data(authToken.utf8))).base64URL }

    func derive(_ label: String) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: Data(label.utf8), using: SymmetricKey(data: raw)))
    }

    public var authToken: String { derive("qi-auth-v1").base64URL }
    private var encKey: SymmetricKey { SymmetricKey(data: derive("qi-enc-v1")) }

    public func seal(_ clip: QiClip) throws -> String {
        guard clip.text.utf8.count <= Self.maxText else { throw CocoaError(.fileWriteOutOfSpace) }
        let plain = try JSONEncoder().encode(clip)
        return try AES.GCM.seal(plain, using: encKey).combined!.base64EncodedString()
    }

    // C9: Base64 前的 nonce + gzip 密文 + tag 上限，与 Go/Kotlin 一致。
    public static let maxText = QiProtocolLimits.maxText
    public static let maxDict = QiProtocolLimits.maxDict
    public static let maxFrame = QiProtocolLimits.maxFrame

    // C9: 词库快照：压缩后加密，附加认证数据 "dict" 与剪贴板内容区分
    public func sealDict(_ text: Data) throws -> String {
        let box = try AES.GCM.seal(try QiGzip.compress(text), using: encKey, authenticating: Data("dict".utf8))
        let combined = box.combined!
        guard combined.count <= Self.maxDict else { throw CocoaError(.fileWriteOutOfSpace) }
        return combined.base64EncodedString()
    }

    public func openDict(_ d: String) throws -> Data {
        guard d.utf8.count <= ((Self.maxDict + 2) / 3) * 4,
              let raw = Data(base64Encoded: d), raw.count <= Self.maxDict
        else { throw CocoaError(.coderReadCorrupt) }
        let zipped = try AES.GCM.open(AES.GCM.SealedBox(combined: raw), using: encKey, authenticating: Data("dict".utf8))
        return try QiGzip.decompress(zipped)
    }

    public func open(_ d: String) throws -> QiClip {
        guard d.utf8.count <= ((Self.maxFrame + 2) / 3) * 4,
              let raw = Data(base64Encoded: d) else { throw CocoaError(.coderReadCorrupt) }
        let plain = try AES.GCM.open(AES.GCM.SealedBox(combined: raw), using: encKey)
        let clip = try JSONDecoder().decode(QiClip.self, from: plain)
        guard clip.text.utf8.count <= Self.maxText else { throw CocoaError(.coderReadCorrupt) }
        return clip
    }
}

public struct QiClip: Codable, Equatable, Sendable {
    public var id: String
    public var from: String
    public var ts: Int64
    public var text: String
    public init(id: String, from: String, ts: Int64, text: String) {
        self.id = id; self.from = from; self.ts = ts; self.text = text
    }
}

public struct QiFrame: Codable, Equatable, Sendable {
    public var t: String
    public var d: String?
    public var j: String?
    public var f: String?
    public init(t: String, d: String? = nil, j: String? = nil, f: String? = nil) {
        self.t = t; self.d = d; self.j = j; self.f = f
    }
}

public extension Data {
    init?(base64URL s: String) {
        var b = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while b.count % 4 != 0 { b += "=" }
        self.init(base64Encoded: b)
    }

    var base64URL: String {
        base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

public enum QiSyncStatus: Equatable, Sendable {
    case unpaired, connecting, connected, offline, invalid

    public var label: String {
        switch self {
        case .unpaired: return "未配对"
        case .connecting: return "连接中…"
        case .connected: return "已连接"
        case .offline: return "暂时连不上服务器，稍后自动重试"
        case .invalid: return "这台设备已不在同步组中，请重新加入"
        }
    }
}

