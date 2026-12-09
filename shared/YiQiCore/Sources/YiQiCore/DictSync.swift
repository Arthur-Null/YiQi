import CryptoKit
import Foundation

open class QiDictSync {
    public static let file = "rime_frost.userdb.txt"

    public let userDir: URL
    // 请 Rime 执行一次同步（导出本机快照并合并其他设备的快照）；键盘正在输入时返回 false，稍后再试
    public let trigger: QiRimeSyncTrigger
    public var first: TimeInterval = 5
    public var debounce: TimeInterval = 20
    public var period: TimeInterval = 1800
    public var wait: TimeInterval = 40

    private var timer: Timer?
    private var kick: Timer?
    private var sent: Data?
    private var generation = 0
    private var send: ((Data) -> Void)?

    deinit { timer?.invalidate(); kick?.invalidate() }

    public init(userDir: URL, trigger: QiRimeSyncTrigger) {
        self.userDir = userDir
        self.trigger = trigger
    }

    private var ownSnapshot: URL? {
        guard let s = try? String(contentsOf: userDir.appendingPathComponent("installation.yaml"), encoding: .utf8),
              let line = s.split(separator: "\n").first(where: { $0.hasPrefix("installation_id:") })
        else { return nil }
        let id = line.dropFirst("installation_id:".count).trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
        return id.isEmpty ? nil : userDir.appendingPathComponent("sync/\(id)/\(QiDictSync.file)")
    }

    private func modTime(_ u: URL?) -> Date? {
        guard let u else { return nil }
        return (try? FileManager.default.attributesOfItem(atPath: u.path)[.modificationDate]) as? Date
    }

    // 只看词条，不看文件头（版本、tick 等），避免只因合并导致头部变化而反复上传
    public static func fingerprint(_ data: Data) -> Data {
        var body = Data()
        for line in data.split(separator: 10, omittingEmptySubsequences: false) where line.first != 35 {
            body.append(contentsOf: line)
            body.append(10)
        }
        return Data(SHA256.hash(data: body))
    }

    public func connected(send: @escaping (Data) -> Void) {
        disconnected()
        self.send = send
        sent = nil
        timer = Timer.scheduledTimer(withTimeInterval: period, repeats: true) { [weak self] _ in self?.syncNow() }
        schedule(first)
    }

    public func disconnected() {
        generation += 1
        timer?.invalidate()
        kick?.invalidate()
        send = nil
    }

    private func schedule(_ after: TimeInterval) {
        kick?.invalidate()
        kick = Timer.scheduledTimer(withTimeInterval: after, repeats: false) { [weak self] _ in self?.syncNow() }
    }

    public func receive(from: String, text: Data) {
        guard from.range(of: "^[A-Za-z0-9_-]{1,64}$", options: .regularExpression) != nil else { return }
        let f = userDir.appendingPathComponent("sync/\(from)/\(QiDictSync.file)")
        if let old = try? Data(contentsOf: f), old == text { return }
        try? FileManager.default.createDirectory(at: f.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? text.write(to: f, options: .atomic)
        schedule(debounce)
    }

    public func syncNow() {
        guard send != nil else { return }
        let epoch = generation
        let before = modTime(ownSnapshot)
        guard trigger.synchronize() else { schedule(60); return }
        let deadline = Date().addingTimeInterval(wait)
        func poll() {
            guard epoch == generation, send != nil else { return }
            let now = modTime(ownSnapshot)
            if (now != nil && now != before) || Date() > deadline {
                publish()
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { poll() }
            }
        }
        poll()
    }

    private func publish() {
        guard let f = ownSnapshot, let text = try? Data(contentsOf: f), !text.isEmpty else { return }
        let fp = Self.fingerprint(text)
        if fp != sent {
            sent = fp
            send?(text)
        }
    }
}
