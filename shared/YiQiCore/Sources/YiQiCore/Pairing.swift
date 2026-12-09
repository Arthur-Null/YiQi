import CryptoKit
import Foundation

public enum QiPairing {
    public enum Failure: Error, Equatable {
        case wrongCode, alreadyRegistered, noInvite, tooManyAttempts, badServer, network(String)

        public var message: String {
            switch self {
            case .wrongCode: return "临时密码不对或已过期，请核对后重试。"
            case .alreadyRegistered: return "这台服务器已经注册过同步组。请在已同步的设备上点「添加设备」，用它给出的 6 位临时密码加入。"
            case .noInvite: return "没有找到等待加入的邀请。请先在已同步的设备上点「添加设备」，并保持那个窗口打开。"
            case .tooManyAttempts: return "尝试次数过多，请在已同步的设备上重新点「添加设备」获取新的临时密码。"
            case .badServer: return "服务器地址不对，请填写例如 yiqi.example.com。"
            case .network(let s): return "连不上服务器（\(s)），请检查地址和网络。"
            }
        }
    }

    // C7: 服务器地址由用户自行配置。
    public static func serverURL(_ s: String) -> URL? {
        var t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return nil }
        if t.hasPrefix("https://") { t = "wss://" + t.dropFirst(8) }
        if t.hasPrefix("http://") { t = "ws://" + t.dropFirst(7) }
        if !t.hasPrefix("wss://") && !t.hasPrefix("ws://") { t = "wss://" + t }
        guard var c = URLComponents(string: t), c.host?.isEmpty == false else { return nil }
        if c.path.isEmpty || c.path == "/" { c.path = "/v1/ws" }
        return c.url
    }

    private static func endpoint(_ server: URL, _ path: String) -> URL {
        var c = URLComponents(url: server, resolvingAgainstBaseURL: false)!
        c.scheme = c.scheme == "ws" ? "http" : "https"
        c.path = path
        return c.url!
    }

    private static func post(_ url: URL, _ body: [String: String], _ done: @escaping (Int?, Data?, String?) -> Void) {
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 40
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        URLSession.shared.dataTask(with: req) { data, resp, err in
            DispatchQueue.main.async { done((resp as? HTTPURLResponse)?.statusCode, data, err?.localizedDescription) }
        }.resume()
    }

    public static func register(server: String, code: String, done: @escaping (Result<QiKey, Failure>) -> Void) {
        guard let url = serverURL(server) else { done(.failure(.badServer)); return }
        let k = QiKey(server: url)
        post(endpoint(url, "/v1/claim"), ["code": code.filter(\.isNumber), "v": k.verifier]) { status, _, err in
            switch status {
            case 200: done(.success(k))
            case 403: done(.failure(.wrongCode))
            case 409: done(.failure(.alreadyRegistered))
            default: done(.failure(.network(err ?? "HTTP \(status ?? 0)")))
            }
        }
    }

    public static func join(server: String, code: String, done: @escaping (Result<QiKey, Failure>) -> Void) {
        guard let url = serverURL(server) else { done(.failure(.badServer)); return }
        let priv = P256.KeyAgreement.PrivateKey()
        let digits = code.filter(\.isNumber)
        post(endpoint(url, "/v1/join"), ["t": "join", "d": priv.publicKey.x963Representation.base64EncodedString()]) { status, data, err in
            switch status {
            case 200:
                guard let data, let f = try? JSONDecoder().decode(QiFrame.self, from: data), let reply = f.d,
                      let raw = try? openGroupKey(priv: priv, reply: reply, code: digits)
                else { done(.failure(.wrongCode)); return }
                done(.success(QiKey(server: url, raw: raw)))
            case 404: done(.failure(.noInvite))
            case 429: done(.failure(.tooManyAttempts))
            default: done(.failure(.network(err ?? "HTTP \(status ?? 0)")))
            }
        }
    }

    private static func joinKey(_ shared: SharedSecret, _ code: String) -> SymmetricKey {
        let raw = shared.withUnsafeBytes { Data($0) }
        return SymmetricKey(data: Data(HMAC<SHA256>.authenticationCode(for: Data("yiqi-join-v1|\(code)".utf8),
                                                                       using: SymmetricKey(data: raw))))
    }

    public static func sealGroupKey(peer: String, code: String, key: QiKey) throws -> String {
        guard let pd = Data(base64Encoded: peer) else { throw CocoaError(.coderReadCorrupt) }
        let peerKey = try P256.KeyAgreement.PublicKey(x963Representation: pd)
        let priv = P256.KeyAgreement.PrivateKey()
        let k = joinKey(try priv.sharedSecretFromKeyAgreement(with: peerKey), code)
        let sealed = try AES.GCM.seal(key.raw, using: k).combined!
        return priv.publicKey.x963Representation.base64EncodedString() + "." + sealed.base64EncodedString()
    }

    public static func openGroupKey(priv: P256.KeyAgreement.PrivateKey, reply: String, code: String) throws -> Data {
        let parts = reply.split(separator: ".", maxSplits: 1).map(String.init)
        guard parts.count == 2, let pa = Data(base64Encoded: parts[0]), let e = Data(base64Encoded: parts[1])
        else { throw CocoaError(.coderReadCorrupt) }
        let k = joinKey(try priv.sharedSecretFromKeyAgreement(with: P256.KeyAgreement.PublicKey(x963Representation: pa)), code)
        let raw = try AES.GCM.open(AES.GCM.SealedBox(combined: e), using: k)
        guard raw.count == 32 else { throw CocoaError(.coderReadCorrupt) }
        return raw
    }
}
