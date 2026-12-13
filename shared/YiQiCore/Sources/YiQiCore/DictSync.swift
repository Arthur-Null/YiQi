import CryptoKit
import Foundation

open class QiDictSync {
    public static let file = "rime_frost.userdb.txt"

    public let userDir: URL
    // 请 Rime 执行一次同步（导出本机快照并合并其他设备的快照）；键盘正在输入时返回 false，稍后再试
    public let trigger: QiRimeSyncTrigger?
    public var first: TimeInterval = 5
    public var debounce: TimeInterval = 20
    public var period: TimeInterval = 1800
    public var wait: TimeInterval = 40

    private var timer: Timer?
    private var initial: Timer?
    private var kick: Timer?
    let worker = DispatchQueue(label: "im.yiqi.dict.maintenance", qos: .utility)
    private let visibility = NSLock()
    private var keyboardVisible = false
    private var scope: DictScope? = DictScope(group: "", deviceID: "")
    private var generation = 0
    private var uploading = false
    typealias Sender = (Data, @escaping (Bool) -> Void) -> Void
    private var send: Sender?

    deinit { timer?.invalidate(); initial?.invalidate(); kick?.invalidate() }

    public init(userDir: URL, trigger: QiRimeSyncTrigger?) {
        self.userDir = userDir
        self.trigger = trigger
    }

    // 共享容器的另一进程可能已换组，旧进程不可重新激活过期配对。
    open func isCurrentGroup(_ verifier: String) -> Bool { true }

    // 只看词条，不看文件头（版本、tick 等），避免只因合并导致头部变化而反复上传
    public static func fingerprint(_ data: Data) -> Data {
        var body = Data()
        for line in data.split(separator: 10, omittingEmptySubsequences: false) where line.first != 35 {
            body.append(contentsOf: line)
            body.append(10)
        }
        return Data(SHA256.hash(data: body))
    }

    // 连接和计时器由主队列管理；磁盘、哈希与同步触发器只在 worker 上执行。
    func configure(group: String?, deviceID: String) {
        disconnected()
        scope = group.map { DictScope(group: $0, deviceID: deviceID) }
        guard let scope else { return }
        let store = DictStore(root: userDir, scope: scope)
        worker.async {
            guard self.isCurrentGroup(scope.group) else { return }
            try? store.transaction(activate: true, current: { self.isCurrentGroup(scope.group) }) { state in try store.reconcile(&state) }
        }
    }

    public func connected(send: @escaping (Data) -> Void) {
        connectedWithResult { data, completion in send(data); completion(true) }
    }

    func connectedWithResult(_ sender: @escaping Sender) {
        disconnected()
        send = sender
        timer = Timer.scheduledTimer(withTimeInterval: period, repeats: true) { [weak self] _ in self?.syncNow() }
        initial = Timer.scheduledTimer(withTimeInterval: first, repeats: false) { [weak self] _ in self?.syncNow() }
    }

    public func disconnected() {
        generation += 1
        timer?.invalidate()
        initial?.invalidate()
        kick?.invalidate()
        uploading = false
        send = nil
    }

    private func schedule(_ after: TimeInterval) {
        kick?.invalidate()
        kick = Timer.scheduledTimer(withTimeInterval: after, repeats: false) { [weak self] _ in self?.syncNow() }
    }

    open func setKeyboardVisible(_ visible: Bool) {
        visibility.withLock { keyboardVisible = visible }
        if !visible { syncNow() }
    }

    public func receive(from: String, text: Data) {
        guard let scope, DictStore.valid(from), !text.isEmpty else { return }
        let store = DictStore(root: userDir, scope: scope)
        worker.async {
            guard self.isCurrentGroup(scope.group) else { return }
            try? store.transaction { state in
                try store.receive(text, from: from, state: &state)
            }
        }
        schedule(debounce)
    }

    public func syncNow() {
        guard let scope else { return }
        let epoch = generation
        let store = DictStore(root: userDir, scope: scope)
        let timeout = wait
        worker.async {
            guard self.isCurrentGroup(scope.group) else { return }
            do {
                try store.transaction { state in
                    try store.reconcile(&state)
                    if let trigger = self.trigger {
                        try self.maintainIfNeeded(store, state: &state, trigger: trigger, epoch: epoch, timeout: timeout)
                    }
                    guard !state.installationID.isEmpty,
                          let data = try? Data(contentsOf: store.snapshot(state.installationID)), !data.isEmpty else { return }
                    let fingerprint = Self.fingerprint(data)
                    guard fingerprint != state.lastUploadedFingerprint,
                          !state.exportUnconfirmed || state.lastExportedFingerprint == fingerprint else { return }
                    let id = state.installationID
                    DispatchQueue.main.async {
                        self.publish(data, fingerprint: fingerprint, installation: id, store: store, epoch: epoch)
                    }
                }
            } catch { self.retry(epoch) }
        }
    }

    private func maintainIfNeeded(_ store: DictStore, state: inout DictCheckpoint,
                                  trigger: QiRimeSyncTrigger, epoch: Int, timeout: TimeInterval) throws {
        let signature = store.localSignature()
        if signature != state.localSignature {
            state.localSignature = signature
            state.localChangeGeneration += 1
            if signature == nil { state.bootstrapCompleted = false }
        }
        guard state.needsMaintenance(at: Date()), !visibility.withLock({ keyboardVisible }) else { return }
        // 若扩展在 Rime 写文件时被冻结或终止，App 只能上传上次确认过的完整内容。
        state.exportUnconfirmed = true
        try store.save(state)
        let before = store.stamp(store.snapshot(state.installationID))
        let started = ProcessInfo.processInfo.systemUptime
        guard !visibility.withLock({ keyboardVisible }), isCurrentGroup(store.scope.group),
              trigger.synchronize(), ProcessInfo.processInfo.systemUptime - started <= timeout else {
            retry(epoch)
            return
        }
        let id = store.installation
        let file = store.snapshot(id)
        guard !id.isEmpty, let after = store.stamp(file), before != after,
              let exported = try? Data(contentsOf: file), !exported.isEmpty else {
            retry(epoch)
            return
        }
        state.installationID = id
        state.lastExportedFingerprint = Self.fingerprint(exported)
        state.exportUnconfirmed = false
        guard let baseline = store.localSignature() else { return }
        state.localSignature = baseline
        state.bootstrapCompleted = true
        state.lastSuccessfulMaintenanceAt = Date()
        state.exportedGeneration = state.localChangeGeneration
        state.remoteApplied.merge(state.remotePending) { _, new in new }
        state.remotePending.removeAll()
        try store.save(state)
    }

    private func retry(_ epoch: Int) {
        DispatchQueue.main.async {
            if self.generation == epoch, self.send != nil { self.schedule(60) }
        }
    }

    private func publish(_ data: Data, fingerprint: Data, installation: String, store: DictStore, epoch: Int) {
        guard epoch == generation, let send, !uploading, isCurrentGroup(store.scope.group) else { return }
        uploading = true
        send(data) { [weak self] success in
            guard let self, epoch == self.generation else { return }
            self.uploading = false
            guard success else { self.retry(epoch); return }
            self.worker.async {
                try? store.transaction { state in
                    if state.installationID == installation { state.lastUploadedFingerprint = fingerprint }
                }
            }
        }
    }
}
