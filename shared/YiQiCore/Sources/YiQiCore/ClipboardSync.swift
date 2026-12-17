import Foundation
import Network

// State, timers and callbacks are confined to the main queue by both adapters.
open class QiClipboardSync: NSObject, @unchecked Sendable {
    public private(set) var status: QiSyncStatus = .unpaired {
        didSet { if status != oldValue { onStatus?(status) } }
    }
    public var onStatus: ((QiSyncStatus) -> Void)?
    public var onIncomingClip: ((QiClip) -> Void)?

    public var onAirDropEvent: ((QiAirDropEvent) -> Void)?
    public var onAirDropProbe: ((Result<Bool, Error>) -> Void)?
    private let role: QiAirDropRole?
    private let capabilities: [String]
    private var helloSent = false
    private var negotiation: Task<Void, Never>?
    private var key: QiKey?
    private var session: URLSession!
    private var task: QiSocket?
    private var retry: TimeInterval = 1
    private var generation = 0
    private var connectionWanted = false
    private let deviceID: String
    private var lastText: String?
    private var lastTS: Int64 = 0
    private var lastPasteboardChangeCount: Int = -1
    private var isCheckingPasteboard = false
    private var isWritingPasteboard = false
    private var pasteboardWriteID = 0
    private var pasteboardReadEpoch = 0
    private var pending: QiClip?
    private var pingTimer: Timer?
    private var pingWatchdog: DispatchWorkItem?
    private let pathMonitor = NWPathMonitor()
    private var lastPath: String?
    // Internal transport seam lets regression tests drive stale pongs and failed sends.
    var makeSocket: ((URLRequest) -> QiSocket)?
    var probeTimeout: TimeInterval = 8
    var inviteLifetime: TimeInterval = 300
    private var invite: (code: String, expiresAt: Date)?
    private var inviteExpiry: DispatchWorkItem?
    public var inviteCode: String? {
        guard let invite, invite.expiresAt > Date() else { return nil }
        return invite.code
    }
    // C9: 用户词库同步；为空表示不同步词库
    public var dict: QiDictSync? {
        didSet {
            oldValue?.disconnected()
            dict?.configure(group: key?.verifier, deviceID: deviceID)
            if status == .connected { connectDictionary() }
        }
    }

    private let clipboard: QiClipboardAdapter
    private let storage: QiSyncStorage
    private let socketDelegate = QiSocketDelegate()

    public init(clipboard: QiClipboardAdapter, storage: QiSyncStorage,
                initialChangeCount: Int = -1, pingInterval: TimeInterval = 15,
                role: QiAirDropRole? = nil, capabilities: [String] = ["airdrop-v1"]) {
        self.role = role
        self.capabilities = capabilities
        self.clipboard = clipboard
        self.storage = storage
        deviceID = storage.deviceID
        lastPasteboardChangeCount = storage.lastChangeCount ?? initialChangeCount
        if storage.lastChangeCount == nil, lastPasteboardChangeCount >= 0 {
            storage.lastChangeCount = lastPasteboardChangeCount
        }
        if let cached = storage.latestClip {
            lastText = cached.text
            lastTS = cached.ts
        }
        super.init()
        socketDelegate.owner = self
        session = URLSession(configuration: .default, delegate: socketDelegate, delegateQueue: .main)
        pingTimer = Timer.scheduledTimer(withTimeInterval: pingInterval, repeats: true) { [weak self] _ in
            guard let self, self.status == .connected else { return }
            self.ensureConnected()
        }
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let types: [NWInterface.InterfaceType] = [.wifi, .cellular, .wiredEthernet, .loopback, .other]
            let signature = "\(path.status):\(types.filter { path.usesInterfaceType($0) })"
            let available = path.status == .satisfied
            DispatchQueue.main.async {
                self?.networkPathChanged(signature, available: available)
            }
        }
        pathMonitor.start(queue: DispatchQueue(label: "im.yiqi.sync.network"))
        if lastPasteboardChangeCount < 0 {
            isCheckingPasteboard = true
            clipboard.readStateAsync { [weak self] state in
                Self.onMain { [weak self] in
                    guard let self else { return }
                    if !self.isWritingPasteboard, self.lastPasteboardChangeCount < 0 {
                        self.consumePasteboardCount(self.storage.lastChangeCount ?? state.changeCount)
                    }
                    self.isCheckingPasteboard = false
                }
            }
        }
    }

    func networkPathChanged(_ signature: String, available: Bool) {
        let previous = lastPath
        lastPath = signature
        guard previous != nil, previous != signature, available, key != nil, connectionWanted else { return }
        ensureConnected()
    }

    deinit {
        negotiation?.cancel()
        inviteExpiry?.cancel()
        pathMonitor.cancel()
        pingWatchdog?.cancel()
        pingTimer?.invalidate()
        task?.cancel(with: .goingAway, reason: nil)
        session?.invalidateAndCancel()
        dict?.disconnected()
    }

    public func configure(_ key: QiKey?) {
        if self.key?.raw == key?.raw, self.key?.server == key?.server, status == .connected {
            ensureConnected()
            return
        }
        if self.key?.raw != key?.raw || self.key?.server != key?.server {
            pasteboardReadEpoch += 1
            pending = nil
            stopInvite()
        }
        dict?.configure(group: key?.verifier, deviceID: deviceID)
        self.key = key
        reconnectNow()
    }

    public func reloadCachedState() {
        guard let cached = storage.latestClip, cached.ts > lastTS else { return }
        lastText = cached.text
        lastTS = cached.ts
    }

    public func ensureConnected() {
        guard key != nil else { return }
        connectionWanted = true
        guard status == .connected, let t = task else { reconnectNow(); return }
        // Repeated keyboard-show calls share one deadline rather than postponing it.
        guard pingWatchdog == nil else { return }
        let gen = generation
        let watchdog = DispatchWorkItem { [weak self, weak t] in
            guard let self, let t, gen == self.generation, self.task === t else { return }
            self.drop(immediateRetry: true)
        }
        pingWatchdog = watchdog
        DispatchQueue.main.asyncAfter(deadline: .now() + probeTimeout, execute: watchdog)
        t.sendPing { [weak self, weak t] error in
            DispatchQueue.main.async {
                guard let self, let t, gen == self.generation, self.task === t else { return }
                self.pingWatchdog?.cancel()
                self.pingWatchdog = nil
                if error != nil { self.drop(immediateRetry: true) }
            }
        }
    }

    public func reconnectNow() {
        connectionWanted = key != nil
        retry = 1
        connect()
    }

    public func disconnect() {
        pasteboardReadEpoch += 1
        connectionWanted = false
        status = key == nil ? .unpaired : .offline
        dict?.disconnected()
        negotiation?.cancel()
        helloSent = false
        generation += 1
        pingWatchdog?.cancel()
        pingWatchdog = nil
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
    }

    private func connect() {
        dict?.disconnected()
        negotiation?.cancel()
        helloSent = false
        generation += 1
        pingWatchdog?.cancel()
        pingWatchdog = nil
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        guard let key else { status = .unpaired; return }
        status = .connecting
        var req = URLRequest(url: key.server)
        req.setValue("Bearer \(key.authToken)", forHTTPHeaderField: "Authorization")
        let t = makeSocket?(req) ?? session.webSocketTask(with: req)
        t.maximumMessageSize = QiProtocolLimits.maxFrame
        task = t
        t.resume()
        receive(t, generation)
    }

    private func drop(immediateRetry: Bool = false) {
        pingWatchdog?.cancel()
        pingWatchdog = nil
        generation += 1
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
        if immediateRetry { retry = 1; connect(); return }
        let gen = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + retry) { [weak self] in
            guard let self, self.generation == gen else { return }
            self.connect()
        }
        retry = min(retry * 2, 30)
    }

    func didOpen(_ webSocketTask: QiSocket) {
        guard webSocketTask === task else { return }
        let restoreInvite = inviteCode != nil
        status = .connected
        retry = 1
        if restoreInvite, inviteCode != nil { sendFrame(QiFrame(t: "invite")) }
        if let p = pending { pending = nil; send(p) }
        connectDictionary()
        retryAirDropProbe()
    }

    public func retryAirDropProbe() {
        guard let role, let key, capabilities.contains("airdrop-v1"), status == .connected else { return }
        negotiation?.cancel()
        let gen = generation, id = deviceID
        negotiation = Task { @MainActor [weak self] in
            let result: Result<Bool, Error>
            do { result = .success(try await DropHTTP(key: key, deviceID: id).probe()) }
            catch { result = .failure(error) }
            guard !Task.isCancelled, let self, self.generation == gen else { return }
            if case .success(true) = result, !self.helloSent {
                self.helloSent = true
                self.sendFrame(DropHello(deviceId: id, role: role, capabilities: self.capabilities))
            }
            self.onAirDropProbe?(result)
        }
    }

    private func connectDictionary() {
        dict?.connectedWithResult { [weak self] text, completion in
            guard let self, let key = self.key, let d = try? key.sealDict(text) else { completion(false); return }
            self.sendFrame(QiFrame(t: "dict", d: d, f: self.deviceID), completion: completion)
        }
    }

    fileprivate func didComplete(_ t: URLSessionTask) {
        if t === task { drop() }
    }

    private func receive(_ t: QiSocket, _ gen: Int) {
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
                        } else if self.helloSent, let event = QiAirDropEvent.parse(data) {
                            self.onAirDropEvent?(event)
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
        if let pending, pending.ts <= clip.ts { self.pending = nil }
        storage.latestClip = QiCachedText(text: clip.text, ts: clip.ts, fromRemote: true)
        pasteboardReadEpoch += 1
        pasteboardWriteID += 1
        let writeID = pasteboardWriteID
        isWritingPasteboard = true
        clipboard.writeTextAsync(clip.text) { [weak self] count in
            Self.onMain { [weak self] in
                guard let self, self.pasteboardWriteID == writeID else { return }
                self.consumePasteboardCount(count)
                self.isWritingPasteboard = false
            }
        }
        onIncomingClip?(clip)
    }

    private static func onMain(_ body: @escaping @Sendable () -> Void) {
        if Thread.isMainThread { body() }
        else { DispatchQueue.main.async(execute: body) }
    }

    private func consumePasteboardCount(_ count: Int) {
        lastPasteboardChangeCount = count
        storage.lastChangeCount = count
    }

    // No synchronous platform clipboard APIs are used by the state machine.
    public func syncLocalPasteboardIfNeeded() {
        guard key != nil, !isCheckingPasteboard, !isWritingPasteboard else { return }
        isCheckingPasteboard = true
        let epoch = pasteboardReadEpoch
        clipboard.readStateAsync { [weak self] state in
            Self.onMain { [weak self] in self?.beginPasteboardRead(state, epoch: epoch) }
        }
    }

    private func beginPasteboardRead(_ state: QiClipboardState, epoch: Int) {
        guard epoch == pasteboardReadEpoch, !isWritingPasteboard, let key else {
            isCheckingPasteboard = false; return
        }
        reloadCachedState()
        let count = state.changeCount
        guard count != lastPasteboardChangeCount else { isCheckingPasteboard = false; return }
        if storage.lastChangeCount == count {
            lastPasteboardChangeCount = count
            isCheckingPasteboard = false
            return
        }
        // Commit before entering any potentially blocking body read. A killed process
        // must never retry the same poisoned count after the extension restarts.
        consumePasteboardCount(count)
        guard !state.isRemoteHandoff else { isCheckingPasteboard = false; return }
        let timestamp = lastTS, rawKey = key.raw, server = key.server
        clipboard.readTextAsync { [weak self] text in
            Self.onMain { [weak self] in
                guard let self else { return }
                guard self.pasteboardReadEpoch == epoch,
                      self.key?.raw == rawKey, self.key?.server == server else {
                    self.isCheckingPasteboard = false; return
                }
                self.clipboard.readStateAsync { [weak self] current in
                    Self.onMain { [weak self] in
                        guard let self else { return }
                        self.isCheckingPasteboard = false
                        guard self.pasteboardReadEpoch == epoch, !self.isWritingPasteboard,
                              self.key?.raw == rawKey, self.key?.server == server else { return }
                        self.reloadCachedState()
                        guard self.lastTS == timestamp, current.changeCount == count,
                              self.storage.lastChangeCount == count || self.storage.lastChangeCount == nil,
                              !current.isRemoteHandoff else { return }
                        if let text { self.publishLocalCopy(text, allowRepeat: true) }
                    }
                }
            }
        }
    }

    public func onLocalCopy(_ text: String) {
        reloadCachedState()
        publishLocalCopy(text, allowRepeat: false)
    }

    private func publishLocalCopy(_ text: String, allowRepeat: Bool) {
        guard key != nil, !text.isEmpty, text.utf8.count <= QiProtocolLimits.maxText,
              allowRepeat || text != lastText else { return }
        lastText = text
        lastTS = max(Int64(Date().timeIntervalSince1970 * 1000), lastTS + 1)
        storage.latestClip = QiCachedText(text: text, ts: lastTS, fromRemote: false)
        send(QiClip(id: UUID().uuidString, from: deviceID, ts: lastTS, text: text))
    }

    public func startInvite() -> String? {
        guard task != nil, status == .connected else { return nil }
        let code = String(format: "%06d", Int.random(in: 0..<1_000_000))
        inviteExpiry?.cancel()
        invite = (code, Date().addingTimeInterval(inviteLifetime))
        let expiry = DispatchWorkItem { [weak self] in self?.stopInvite() }
        inviteExpiry = expiry
        DispatchQueue.main.asyncAfter(deadline: .now() + inviteLifetime, execute: expiry)
        sendFrame(QiFrame(t: "invite"))
        return code
    }

    public func stopInvite() {
        guard invite != nil else { return }
        inviteExpiry?.cancel()
        inviteExpiry = nil
        invite = nil
        sendFrame(QiFrame(t: "invite-end"))
    }

    private func answerJoin(_ peer: String, _ id: String) {
        guard let key, let code = inviteCode,
              let reply = try? QiPairing.sealGroupKey(peer: peer, code: code, key: key) else { return }
        sendFrame(QiFrame(t: "join-ok", d: reply, j: id))
    }

    private func sendFrame(_ f: some Encodable, clipID: String? = nil, completion: ((Bool) -> Void)? = nil) {
        guard status == .connected, let t = task, let body = try? JSONEncoder().encode(f),
              body.count <= QiProtocolLimits.maxFrame, let s = String(data: body, encoding: .utf8)
        else { completion?(false); return }
        let gen = generation
        t.send(.string(s)) { [weak self, weak t] err in
            DispatchQueue.main.async {
                guard let self, let t, gen == self.generation, self.task === t else { return }
                completion?(err == nil)
                if err != nil { self.drop(immediateRetry: true) }
                else if let clipID, self.pending?.id == clipID { self.pending = nil }
            }
        }
    }

    private func send(_ clip: QiClip) {
        pending = clip
        guard let key, status == .connected, let d = try? key.seal(clip) else {
            if key != nil, status == .offline { ensureConnected() }
            return
        }
        sendFrame(QiFrame(t: "clip", d: d), clipID: clip.id)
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
