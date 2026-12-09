import Foundation

// State, timers and callbacks are confined to the main queue by both adapters.
open class QiClipboardSync: NSObject, @unchecked Sendable {
    public private(set) var status: QiSyncStatus = .unpaired {
        didSet { if status != oldValue { onStatus?(status) } }
    }
    public var onStatus: ((QiSyncStatus) -> Void)?
    public var onIncomingClip: ((QiClip) -> Void)?

    private var key: QiKey?
    private var session: URLSession!
    private var task: URLSessionWebSocketTask?
    private var retry: TimeInterval = 1
    private var generation = 0
    private let deviceID: String
    private var lastText: String?
    private var lastTS: Int64 = 0
    private var lastPasteboardChangeCount: Int = -1
    private var pending: QiClip?
    private var pingTimer: Timer?
    public private(set) var inviteCode: String?
    // C9: 用户词库同步；为空表示不同步词库
    public var dict: QiDictSync?

    private let clipboard: QiClipboardAdapter
    private let storage: QiSyncStorage
    private let socketDelegate = QiSocketDelegate()

    public init(clipboard: QiClipboardAdapter, storage: QiSyncStorage,
                initialChangeCount: Int = -1, pingInterval: TimeInterval = 25) {
        self.clipboard = clipboard
        self.storage = storage
        deviceID = storage.deviceID
        lastPasteboardChangeCount = initialChangeCount
        if let cached = storage.latestClip {
            lastText = cached.text
            lastTS = cached.ts
        }
        super.init()
        socketDelegate.owner = self
        session = URLSession(configuration: .default, delegate: socketDelegate, delegateQueue: .main)
        pingTimer = Timer.scheduledTimer(withTimeInterval: pingInterval, repeats: true) { [weak self] _ in
            self?.task?.sendPing { err in
                if err != nil { DispatchQueue.main.async { self?.drop() } }
            }
        }
    }

    deinit {
        pingTimer?.invalidate()
        task?.cancel(with: .goingAway, reason: nil)
        session?.invalidateAndCancel()
        dict?.disconnected()
    }

    public func configure(_ key: QiKey?) {
        if self.key?.raw != key?.raw || self.key?.server != key?.server {
            pending = nil
            inviteCode = nil
        }
        self.key = key
        reconnectNow()
    }

    public func reconnectNow() {
        retry = 1
        connect()
    }

    public func disconnect() {
        status = key == nil ? .unpaired : .offline
        dict?.disconnected()
        generation += 1
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
    }

    private func connect() {
        dict?.disconnected()
        generation += 1
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        guard let key else { status = .unpaired; return }
        status = .connecting
        var req = URLRequest(url: key.server)
        req.setValue("Bearer \(key.authToken)", forHTTPHeaderField: "Authorization")
        let t = session.webSocketTask(with: req)
        t.maximumMessageSize = QiProtocolLimits.maxFrame
        task = t
        t.resume()
        receive(t, generation)
    }

    private func drop() {
        dict?.disconnected()
        guard key != nil else { return }
        if (task?.response as? HTTPURLResponse)?.statusCode == 401 {
            status = .invalid
            task?.cancel(with: .goingAway, reason: nil)
            task = nil
            generation += 1
            return
        }
        status = .offline
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        let gen = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + retry) { [weak self] in
            guard let self, self.generation == gen else { return }
            self.connect()
        }
        retry = min(retry * 2, 30)
    }

    fileprivate func didOpen(_ webSocketTask: URLSessionWebSocketTask) {
        guard webSocketTask === task else { return }
        status = .connected
        retry = 1
        if let p = pending { pending = nil; send(p) }
        dict?.connected { [weak self] text in self?.sendDict(text) }
    }

    fileprivate func didComplete(_ t: URLSessionTask) {
        if t === task { drop() }
    }

    private func receive(_ t: URLSessionWebSocketTask, _ gen: Int) {
        t.receive { [weak self] result in
            DispatchQueue.main.async {
                guard let self, gen == self.generation else { return }
                switch result {
                case .failure:
                    self.drop()
                case .success(let msg):
                    var data: Data?
                    switch msg {
                    case .string(let s): data = Data(s.utf8)
                    case .data(let d): data = d
                    @unknown default: break
                    }
                    if let data, data.count <= QiProtocolLimits.maxFrame, let f = try? JSONDecoder().decode(QiFrame.self, from: data) {
                        if f.t == "clip", let d = f.d, let clip = try? self.key?.open(d) {
                            self.apply(clip)
                        } else if f.t == "dict", let d = f.d, let from = f.f, from != self.deviceID,
                                  let text = try? self.key?.openDict(d) {
                            self.dict?.receive(from: from, text: text)
                        } else if f.t == "join", let d = f.d, let j = f.j {
                            self.answerJoin(d, j)
                        }
                    }
                    self.receive(t, gen)
                }
            }
        }
    }

    func apply(_ clip: QiClip) {
        guard clip.from != deviceID, clip.ts > lastTS else { return }
        lastTS = clip.ts
        lastText = clip.text
        storage.latestClip = QiCachedText(text: clip.text, ts: clip.ts, fromRemote: true)
        clipboard.writeText(clip.text)
        lastPasteboardChangeCount = clipboard.changeCount
        onIncomingClip?(clip)
    }

    // C3: 键盘或主程序打开时检查 iOS 剪贴板是否有新复制的文本并推送到同组其他设备。
    public func syncLocalPasteboardIfNeeded() {
        guard key != nil, clipboard.changeCount != lastPasteboardChangeCount else { return }
        lastPasteboardChangeCount = clipboard.changeCount
        guard let text = clipboard.readText(), !text.isEmpty else { return }
        onLocalCopy(text)
    }

    public func onLocalCopy(_ text: String) {
        guard key != nil, !text.isEmpty, text.utf8.count <= QiProtocolLimits.maxText, text != lastText else { return }
        lastText = text
        lastTS = Int64(Date().timeIntervalSince1970 * 1000)
        storage.latestClip = QiCachedText(text: text, ts: lastTS, fromRemote: false)
        send(QiClip(id: UUID().uuidString, from: deviceID, ts: lastTS, text: text))
    }

    public func startInvite() -> String? {
        guard task != nil, status == .connected else { return nil }
        let code = String(format: "%06d", Int.random(in: 0..<1_000_000))
        inviteCode = code
        sendFrame(QiFrame(t: "invite"))
        return code
    }

    public func stopInvite() {
        guard inviteCode != nil else { return }
        inviteCode = nil
        sendFrame(QiFrame(t: "invite-end"))
    }

    private func answerJoin(_ peer: String, _ id: String) {
        guard let key, let code = inviteCode,
              let reply = try? QiPairing.sealGroupKey(peer: peer, code: code, key: key) else { return }
        sendFrame(QiFrame(t: "join-ok", d: reply, j: id))
    }

    private func sendDict(_ text: Data) {
        guard let key, let t = task, status == .connected, let d = try? key.sealDict(text),
              let body = try? JSONEncoder().encode(QiFrame(t: "dict", d: d, f: deviceID)), body.count <= QiProtocolLimits.maxFrame,
              let s = String(data: body, encoding: .utf8)
        else { return }
        t.send(.string(s)) { _ in }
    }

    private func sendFrame(_ f: QiFrame) {
        guard let t = task, let body = try? JSONEncoder().encode(f), body.count <= QiProtocolLimits.maxFrame,
              let s = String(data: body, encoding: .utf8) else { return }
        t.send(.string(s)) { _ in }
    }

    private func send(_ clip: QiClip) {
        guard let key, let t = task, status == .connected,
              let d = try? key.seal(clip),
              let body = try? JSONEncoder().encode(QiFrame(t: "clip", d: d)), body.count <= QiProtocolLimits.maxFrame,
              let s = String(data: body, encoding: .utf8)
        else { pending = clip; return }
        t.send(.string(s)) { [weak self] err in
            if err != nil { DispatchQueue.main.async { self?.pending = clip; self?.drop() } }
        }
    }
}


// URLSession retains its delegate, so keep that delegate's client reference weak.
private final class QiSocketDelegate: NSObject, URLSessionWebSocketDelegate, @unchecked Sendable {
    weak var owner: QiClipboardSync?
    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
        owner?.didOpen(webSocketTask)
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        owner?.didComplete(task)
    }
}
