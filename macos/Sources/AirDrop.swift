import AppKit
import Foundation
import UserNotifications
import YiQiCore

// 隔空传送 V1（docs/SPEC_UX.md §4，协议 docs/SPEC_PROTOCOL.md §5）——macOS 是桌面三端的基准。
// 由常驻的 YiQi 进程持有：关掉设置窗口后照常收发；收到 file-ready 或重连时自动下载、校验、解密，
// 直接保存到系统下载目录 ~/Downloads 后确认，并发系统通知（可「在访达中显示」）。

// 所有状态只在主线程改动；后台任务只在完成或进度回调时切回主线程（同 ClipboardSync 的做法）。
final class AirDrop: ObservableObject, @unchecked Sendable {
    enum Phase: Equatable { case unpaired, checking, ok, upgrade, auth, network(String) }

    enum OutState { case sending, waiting, received, cancelled, rejected, expired, failed }
    enum InState { case ready, receiving, savedPending, saved, cancelled, rejected, expired, failed }

    struct Device: Identifiable, Equatable {
        let id: String
        let name: String
        let formFactor: String
        let online: Bool
        let lastSeenAt: Int64
        let valid: Bool
    }

    struct Row: Identifiable {
        enum Kind { case out(OutState), inbound(InState) }
        let id: String
        let kind: Kind
        let peer: String
        let fileName: String
        let size: Int
        let time: Int64
        let expiresAt: Int64
        var bytes = 0
        var total = 0
        var error: String?
        var canCancel = false
        var canReject = false
        var canRetry = false
        var canReveal = false
    }

    /// 本机记录：发出的文件名（回执里没有）、收到的文件保存在哪。只存本机，按同步组分文件。
    struct Record: Codable {
        let id: String
        let dir: String
        let peerID: String
        let peer: String
        let name: String
        let size: Int
        let time: Int64
        var path: String?
    }

    private final class Job: @unchecked Sendable {
        let token = UUID().uuidString
        let to: String
        let url: URL
        let name: String
        let size: Int
        let started = Int64(Date().timeIntervalSince1970 * 1000)
        var id: String?
        var bytes = 0
        var total: Int
        var error: String?
        var done = false
        var task: Task<Void, Never>?
        init(to: String, url: URL, size: Int) {
            self.to = to
            self.url = url
            name = url.lastPathComponent
            self.size = size
            total = size
        }
    }

    static let maxBytes = 104_857_600
    // 新收的文件直接放进系统下载目录；历史记录里旧版存在 Downloads/YiQi 的文件仍按原路径定位，不搬迁
    static let downloadDir = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]

    @Published private(set) var phase: Phase = .unpaired
    @Published private(set) var selfName: String
    @Published private(set) var devices: [Device] = []
    @Published private(set) var inbox: [Row] = []
    @Published private(set) var records: [Row] = []
    @Published var message: String?
    @Published var renameError: String?

    private var client: QiAirDropClient?
    private var key: QiKey?
    private var peers: [QiAirDropDevice] = []
    private var inboxRows: [QiAirDropTransfer] = []
    private var sentRows: [QiAirDropTransfer] = []
    private var saved: [Record] = []
    private var jobs: [Job] = []
    private var cancelledSends: [(to: String, name: String, size: Int, started: Int64)] = []
    private var receiving: [String: (Int, Int)] = [:]
    private var receiveErrors: [String: (String, Date)] = [:]
    private var nameUpdatedAt: Int64 = 0
    private var refreshing = false
    private var refreshAgain = false
    private var generation = 0
    private var timer: Timer?

    init() {
        selfName = Host.current().localizedName.flatMap(Self.validName) ?? "我的 Mac"
        if let data = try? Data(contentsOf: Store.dir.appendingPathComponent("airdrop-name.json")),
           let v = try? JSONDecoder().decode(SavedName.self, from: data), let n = Self.validName(v.name) {
            selfName = n
            nameUpdatedAt = v.at
        }
        // 兜底对账：过期、对方在别处操作后的状态变化，以及偶尔丢失的推送
        timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            DispatchQueue.main.async { if self?.phase == .ok { self?.refresh() } }
        }
    }

    private struct SavedName: Codable { let name: String; let at: Int64 }

    var selfID: String { Store.deviceID }

    // MARK: 配对与能力探测（由 Model 转来 ClipboardSync 的回调）

    func configure(_ key: QiKey?) {
        generation += 1
        jobs.forEach { $0.task?.cancel() }
        jobs = []
        receiving = [:]
        receiveErrors = [:]
        peers = []
        inboxRows = []
        sentRows = []
        client = nil
        self.key = key
        message = nil
        phase = key == nil ? .unpaired : .checking
        saved = key.flatMap { (try? Data(contentsOf: recordsURL($0))).flatMap { try? JSONDecoder().decode([Record].self, from: $0) } } ?? []
        publish()
    }

    func connectionChanged(_ status: SyncStatus) {
        guard key != nil else { return }
        if status != .connected, phase == .ok || phase == .checking {
            phase = .network("暂时连不上服务器，稍后自动重试")
        }
    }

    func probed(_ result: Result<Bool, Error>) {
        guard let key else { return }
        switch result {
        case .success(false):
            client = nil // 中转已降级为旧版：丢掉旧客户端，之后「重新检查」重新探测并重建
            phase = .upgrade
        case .failure(let e):
            fail(e)
        case .success(true):
            if client == nil { client = try? QiAirDropClient(key: key, deviceID: selfID, stateDirectory: Store.dir) }
            guard let client else { phase = .network("本机设备标识无效"); return }
            let gen = generation, profile = self.profile
            Task {
                do {
                    try await client.registerDevice(profile: profile)
                    await MainActor.run { if gen == self.generation { self.refresh() } }
                } catch {
                    await MainActor.run { if gen == self.generation { self.fail(error) } }
                }
            }
        }
    }

    func event(_ e: QiAirDropEvent) {
        refresh()
    }

    private var profile: QiAirDropProfile {
        QiAirDropProfile(name: selfName, platform: "macos", formFactor: "desktop", updatedAt: nameUpdatedAt)
    }

    private func fail(_ e: Error) {
        switch e {
        case QiAirDropError.http(401), QiAirDropError.http(403): phase = .auth
        case QiAirDropError.insecureServer: phase = .network("服务器需要使用 HTTPS")
        default: phase = .network(Self.reason(e))
        }
    }

    /// 「重新检查 / 重试」
    func retry(_ sync: ClipboardSync) {
        guard key != nil else { return }
        if phase == .ok { refresh(); return }
        // 非可用状态一律重新探测能力（中转可能已升级或降级），不复用旧客户端
        phase = .checking
        if sync.status == .connected { sync.retryAirDropProbe() } else { sync.reconnectNow() }
    }

    // MARK: 对账与自动收件

    func refresh() {
        guard let client else { return }
        if refreshing { refreshAgain = true; return }
        refreshing = true
        let gen = generation
        Task {
            do {
                let devices = try await client.fetchDevices()
                let transfers = try await client.fetchTransfers()
                await MainActor.run {
                    guard gen == self.generation else { return }
                    self.peers = devices
                    self.inboxRows = transfers.inbox
                    self.sentRows = transfers.sent
                    let sentIDs = Set(transfers.sent.map(\.id))
                    self.jobs.removeAll { $0.done && $0.id.map(sentIDs.contains) == true }
                    self.keepMetadata(transfers)
                    self.phase = .ok
                    self.publish()
                    self.receiveReady()
                }
            } catch QiAirDropError.http(404) {
                // 对账接口 404：多半是中转热切换成了不支持隔空传送的旧版，重新探测而不是报「文件已过期」
                let supported = try? await client.probeCapabilities()
                await MainActor.run {
                    guard gen == self.generation else { return }
                    if supported == false {
                        self.client = nil
                        self.phase = .upgrade
                    } else {
                        self.phase = .network("中转服务器暂时出错，请重试")
                    }
                }
            } catch {
                await MainActor.run { if gen == self.generation { self.fail(error) } }
            }
            await MainActor.run {
                self.refreshing = false
                if self.refreshAgain { self.refreshAgain = false; self.refresh() }
            }
        }
    }

    private func receiveReady() {
        guard let client else { return }
        try? FileManager.default.createDirectory(at: Self.downloadDir, withIntermediateDirectories: true)
        for t in inboxRows where t.state == .ready && receiving[t.id] == nil {
            if let e = receiveErrors[t.id], Date().timeIntervalSince(e.1) < 300 { continue }
            if record(t.id)?.path != nil { continue } // 已保存，只差确认：fetchTransfers 会补发 ACK
            receiveErrors[t.id] = nil
            receiving[t.id] = (0, t.plaintextSize ?? 0)
            let gen = generation, id = t.id, peer = peerName(t.fromDeviceID), size = t.plaintextSize ?? 0
            Task {
                let outcome: (URL?, Error?)
                do {
                    outcome = (try await client.receiveTransfer(t, toDirectory: Self.downloadDir) { n, total in
                        DispatchQueue.main.async {
                            guard gen == self.generation, self.receiving[id] != nil else { return }
                            self.receiving[id] = (n, total)
                            self.publish()
                        }
                    }, nil)
                } catch QiAirDropError.pendingAcknowledgement(let url) {
                    outcome = (url, nil) // 已保存但确认没发出去：下次对账时补发
                } catch {
                    outcome = (nil, error)
                }
                let (path, failure) = outcome
                await MainActor.run {
                    guard gen == self.generation else { return }
                    self.receiving[id] = nil
                    if let path {
                        self.remember(Record(id: id, dir: "in", peerID: t.fromDeviceID, peer: peer, name: path.lastPathComponent,
                                             size: size, time: Self.now, path: path.path))
                        Self.notifySaved(path)
                    } else if let failure, !(failure is CancellationError) {
                        self.receiveErrors[id] = (Self.reason(failure), Date())
                    }
                    self.publish()
                    self.refresh()
                }
            }
        }
        publish()
    }

    // MARK: 发送

    /// 「传文件」：系统单文件选择器；取消不创建任务。
    func pick(_ device: Device) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.resolvesAliases = true
        panel.title = "选择要发送给「\(device.name)」的文件"
        panel.prompt = "发送"
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        send(url, to: device)
    }

    /// 拖到设备行上：核对后先确认目标设备、文件名和大小。
    func drop(_ urls: [URL], on device: Device) {
        guard urls.count == 1, let url = urls.first else { message = "一次只能发送一个文件"; return }
        guard let size = sendableSize(url) else { return }
        let a = NSAlert()
        a.messageText = "发送给 \(device.name)？"
        a.informativeText = "\(url.lastPathComponent)（\(Self.formatSize(size))）"
        a.addButton(withTitle: "发送")
        a.addButton(withTitle: "取消")
        NSApp.activate(ignoringOtherApps: true)
        guard a.runModal() == .alertFirstButtonReturn else { return }
        send(url, to: device)
    }

    private func sendableSize(_ url: URL) -> Int? {
        guard let v = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .isSymbolicLinkKey]) else {
            message = "读取文件失败"
            return nil
        }
        guard v.isRegularFile == true, v.isSymbolicLink != true else { message = "一次只能发送一个文件"; return nil }
        let size = v.fileSize ?? 0
        guard size <= Self.maxBytes else { message = "文件超过 100 MiB，无法发送"; return nil }
        return size
    }

    private func send(_ url: URL, to device: Device) {
        guard let size = sendableSize(url) else { return }
        guard let client, device.valid, device.id != selfID else { message = "这台设备暂时不能接收文件"; return }
        message = nil
        let job = Job(to: device.id, url: url, size: size)
        jobs.append(job)
        start(job, client)
        publish()
    }

    private func start(_ job: Job, _ client: QiAirDropClient) {
        let gen = generation, peer = peerName(job.to)
        job.error = nil
        job.task = Task {
            do {
                let t = try await client.sendFile(fileURL: job.url, toDeviceID: job.to) { n, total in
                    DispatchQueue.main.async {
                        job.bytes = n
                        job.total = total
                        self.publish()
                    }
                }
                await MainActor.run {
                    guard gen == self.generation else { return }
                    job.id = t.id
                    job.done = true
                    self.remember(Record(id: t.id, dir: "out", peerID: job.to, peer: peer, name: job.name, size: job.size,
                                         time: job.started, path: job.url.path))
                    self.refresh()
                }
            } catch {
                await MainActor.run {
                    guard gen == self.generation else { return }
                    if error is CancellationError || Task.isCancelled {
                        self.cancelledSends.append((job.to, job.name, job.size, job.started))
                        self.jobs.removeAll { $0 === job }
                    } else {
                        job.error = Self.reason(error)
                    }
                    self.publish()
                    self.refresh()
                }
            }
        }
    }

    // MARK: 行内操作

    func cancel(_ row: Row) {
        if let job = jobs.first(where: { "job-" + $0.token == row.id || $0.id == row.id }) {
            if job.error != nil { jobs.removeAll { $0 === job } } else { job.task?.cancel() } // 取消上传会顺带在服务端取消
            publish()
            if job.id == nil { return }
        }
        guard let client, row.id.count == 32 else { return }
        Task {
            do { try await client.cancelTransfer(id: row.id) } catch { await MainActor.run { self.message = Self.reason(error) } }
            await MainActor.run { self.refresh() }
        }
    }

    func reject(_ row: Row) {
        guard let client else { return }
        Task {
            do { try await client.cancelTransfer(id: row.id) } catch { await MainActor.run { self.message = Self.reason(error) } }
            await MainActor.run { self.refresh() }
        }
    }

    func retry(_ row: Row) {
        if let job = jobs.first(where: { ("job-" + $0.token == row.id || $0.id == row.id) && $0.error != nil }) {
            jobs.removeAll { $0 === job }
            if let d = devices.first(where: { $0.id == job.to }) { send(job.url, to: d) } else { message = "这台设备暂时不能接收文件" }
            return
        }
        receiveErrors[row.id] = nil
        refresh()
    }

    func reveal(_ row: Row) {
        guard let p = record(row.id)?.path, FileManager.default.fileExists(atPath: p) else { message = "文件已被移动或删除"; return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: p)])
    }

    func remove(_ device: Device) {
        guard let client else { return }
        Task {
            do { try await client.removeDevice(id: device.id) } catch { await MainActor.run { self.message = Self.reason(error) } }
            await MainActor.run { self.refresh() }
        }
    }

    /// 改本机名称：去首尾空白后 1–128 个 UTF-8 字节、无控制字符；失败时恢复原名并提示。
    func rename(_ input: String, done: @escaping (Bool) -> Void) {
        guard let name = Self.validName(input) else {
            renameError = "名称需为 1–128 个字节，且不能包含控制字符。"
            done(false)
            return
        }
        let old = (selfName, nameUpdatedAt)
        selfName = name
        nameUpdatedAt = Self.now
        renameError = nil
        let save = { [self] in
            if let data = try? JSONEncoder().encode(SavedName(name: selfName, at: nameUpdatedAt)) {
                try? data.write(to: Store.dir.appendingPathComponent("airdrop-name.json"), options: .atomic)
            }
        }
        guard let client else { save(); done(true); return }
        let profile = self.profile
        Task {
            do {
                try await client.registerDevice(profile: profile)
                await MainActor.run { save(); done(true); self.refresh() }
            } catch {
                await MainActor.run {
                    (self.selfName, self.nameUpdatedAt) = old
                    self.renameError = "保存失败：\(Self.reason(error))，请重试"
                    done(false)
                }
            }
        }
    }

    // MARK: 展示

    private func peerName(_ id: String) -> String {
        if let p = peers.first(where: { $0.id == id })?.profile { return p.name }
        return saved.first(where: { $0.peerID == id })?.peer ?? "未知设备"
    }

    private func record(_ id: String) -> Record? { saved.first { $0.id == id } }

    private func publish() {
        devices = peers.filter { $0.id != selfID }.map {
            Device(id: $0.id, name: $0.profile?.name ?? "未知设备", formFactor: $0.profile?.formFactor ?? "desktop",
                   online: $0.online, lastSeenAt: $0.lastSeenAt, valid: $0.profile != nil)
        }.sorted { $0.online != $1.online ? $0.online : $0.lastSeenAt > $1.lastSeenAt }

        var waiting: [Row] = [], done: [Row] = []
        for t in inboxRows {
            let r = record(t.id)
            let name = t.fileName ?? r?.name ?? "文件"
            let size = t.plaintextSize ?? r?.size ?? 0
            switch t.state {
            case .ready:
                var row: Row
                if let p = receiving[t.id] {
                    let (n, total) = p
                    row = Row(id: t.id, kind: .inbound(n > 0 && n >= total ? .savedPending : .receiving), peer: peerName(t.fromDeviceID),
                              fileName: name, size: size, time: t.createdAt, expiresAt: t.expiresAt, bytes: n, total: total)
                    row.canCancel = true
                } else if r?.path != nil {
                    row = Row(id: t.id, kind: .inbound(.savedPending), peer: peerName(t.fromDeviceID), fileName: name, size: size,
                              time: t.createdAt, expiresAt: t.expiresAt)
                } else if let e = receiveErrors[t.id]?.0 {
                    row = Row(id: t.id, kind: .inbound(.failed), peer: peerName(t.fromDeviceID), fileName: name, size: size,
                              time: t.createdAt, expiresAt: t.expiresAt, error: e)
                    row.canRetry = true
                    row.canReject = true
                } else {
                    row = Row(id: t.id, kind: .inbound(.ready), peer: peerName(t.fromDeviceID), fileName: name, size: size,
                              time: t.createdAt, expiresAt: t.expiresAt)
                    row.canReject = true
                }
                waiting.append(row)
            case .uploading:
                continue
            case .received, .cancelled, .rejected, .expired:
                let state: InState = t.state == .received ? .saved : t.state == .cancelled ? .cancelled : t.state == .rejected ? .rejected : .expired
                var row = Row(id: t.id, kind: .inbound(state), peer: peerName(t.fromDeviceID), fileName: r?.name ?? name,
                              size: r?.size ?? size, time: t.finishedAt ?? t.createdAt, expiresAt: t.expiresAt)
                row.canReveal = state == .saved && r?.path != nil
                done.append(row)
            }
        }
        var listed = Set<String>()
        for t in sentRows {
            listed.insert(t.id)
            let r = record(t.id)
            let state: OutState
            switch t.state {
            case .uploading: state = .sending
            case .ready: state = .waiting
            case .received: state = .received
            case .cancelled: state = .cancelled
            case .rejected: state = .rejected
            case .expired: state = .expired
            }
            var row = Row(id: t.id, kind: .out(state), peer: peerName(t.toDeviceID), fileName: r?.name ?? t.fileName ?? "文件",
                          size: t.plaintextSize ?? r?.size ?? 0, time: r?.time ?? t.createdAt, expiresAt: t.expiresAt)
            if state == .sending, let job = jobs.first(where: { $0.id == t.id && !$0.done }) {
                row.bytes = job.bytes
                row.total = job.total
            }
            row.canCancel = state == .sending || state == .waiting
            done.append(row)
        }
        for job in jobs where job.id.map(listed.contains) != true {
            let state: OutState = job.error != nil ? .failed : job.done ? .waiting : .sending
            var row = Row(id: job.id ?? "job-" + job.token, kind: .out(state), peer: peerName(job.to), fileName: job.name,
                          size: job.size, time: job.started, expiresAt: 0, bytes: job.bytes, total: job.total, error: job.error)
            row.canRetry = job.error != nil
            row.canCancel = job.error == nil || job.id != nil
            done.append(row)
        }
        inbox = waiting
        records = Array(done.sorted { $0.time > $1.time }.prefix(100))
    }

    private func recordsURL(_ key: QiKey) -> URL {
        let safe = String(key.verifier.map { "/\\+=".contains($0) ? "_" : $0 })
        return Store.dir.appendingPathComponent("airdrop-records-\(safe).json")
    }

    /// 拒收 / 取消 / 过期后服务端删掉信封，文件名和大小随之消失：趁还看得到时记进本机记录，之后一直用它。
    /// 上传途中取消时本机还不知道传送 ID，按「同一对方、取消前后创建」把最近取消的任务对上号。
    private func keepMetadata(_ transfers: QiAirDropTransfers) {
        var known = Set(saved.map(\.id)), added: [Record] = []
        for t in transfers.inbox where !known.contains(t.id) {
            guard let name = t.fileName else { continue }
            added.append(Record(id: t.id, dir: "in", peerID: t.fromDeviceID, peer: peerName(t.fromDeviceID), name: name,
                                size: t.plaintextSize ?? 0, time: t.createdAt))
            known.insert(t.id)
        }
        for t in transfers.sent where !known.contains(t.id) {
            if let name = t.fileName {
                added.append(Record(id: t.id, dir: "out", peerID: t.toDeviceID, peer: peerName(t.toDeviceID), name: name,
                                    size: t.plaintextSize ?? 0, time: t.createdAt))
            } else if t.state == .cancelled,
                      let i = cancelledSends.firstIndex(where: { $0.to == t.toDeviceID && t.createdAt >= $0.started - 60_000 }) {
                let c = cancelledSends.remove(at: i)
                added.append(Record(id: t.id, dir: "out", peerID: c.to, peer: peerName(c.to), name: c.name, size: c.size, time: c.started))
            }
        }
        cancelledSends.removeAll { Self.now - $0.started > 3_600_000 }
        guard !added.isEmpty else { return }
        saved = Array((added + saved).prefix(200))
        if let key, let data = try? JSONEncoder().encode(saved) {
            try? data.write(to: recordsURL(key), options: .atomic)
        }
    }

    private func remember(_ r: Record) {
        saved.removeAll { $0.id == r.id }
        saved.insert(r, at: 0)
        if saved.count > 200 { saved.removeLast(saved.count - 200) }
        if let key, let data = try? JSONEncoder().encode(saved) {
            try? data.write(to: recordsURL(key), options: .atomic)
        }
    }

    // MARK: 工具

    static var now: Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

    static func validName(_ s: String) -> String? {
        let n = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...128).contains(n.utf8.count), !n.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return nil }
        return n
    }

    static func formatSize(_ n: Int) -> String {
        if n < 1024 { return "\(n) B" }
        if n < 1024 * 1024 { return String(format: "%.1f KB", Double(n) / 1024) }
        return String(format: "%.1f MB", Double(n) / 1024 / 1024)
    }

    /// 给普通用户看的失败原因（网络、权限、空间、校验、过期）。
    static func reason(_ e: Error) -> String {
        switch e {
        case QiAirDropError.tooLarge: return "文件超过 100 MiB，无法发送"
        case QiAirDropError.invalidDevice: return "这台设备暂时不能接收文件"
        case QiAirDropError.sourceChanged: return "文件在发送过程中被修改，请重新发送"
        case QiAirDropError.invalidData: return "文件校验失败"
        case QiAirDropError.busy: return "正在处理这个文件"
        case QiAirDropError.insecureServer: return "服务器需要使用 HTTPS"
        case QiAirDropError.http(let code):
            switch code {
            case 404, 410: return "文件已过期，请对方重新发送"
            case 409: return "传送状态已变化，请刷新后重试"
            case 413, 507: return "中转服务器空间不足"
            case 429: return "请求太频繁，请稍后重试"
            default: return "中转服务器暂时出错，请重试"
            }
        case let e as CocoaError where e.code == .fileWriteOutOfSpace: return "磁盘空间不足"
        case let e as CocoaError where e.code == .fileReadNoPermission || e.code == .fileWriteNoPermission: return "没有权限读写这个文件"
        case let e as POSIXError where e.code == .ENOSPC: return "磁盘空间不足"
        case let e as POSIXError where e.code == .EACCES || e.code == .EPERM: return "没有权限读写这个文件"
        case let e as URLError where e.code == .timedOut: return "网络超时，请重试"
        default: return "网络异常，请重试"
        }
    }

    // MARK: 系统通知

    static let revealAction = "reveal"
    static let savedCategory = "airdrop-saved"

    static func setUpNotifications(delegate: UNUserNotificationCenterDelegate) {
        let center = UNUserNotificationCenter.current()
        center.delegate = delegate
        let reveal = UNNotificationAction(identifier: revealAction, title: "在访达中显示", options: [.foreground])
        center.setNotificationCategories([UNNotificationCategory(identifier: savedCategory, actions: [reveal], intentIdentifiers: [])])
    }

    static func notifySaved(_ url: URL) {
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert, .sound]) { ok, _ in
            guard ok else { return }
            let c = UNMutableNotificationContent()
            c.title = url.lastPathComponent
            c.body = "文件已保存到下载目录"
            c.categoryIdentifier = savedCategory
            c.userInfo = ["path": url.path]
            center.add(UNNotificationRequest(identifier: UUID().uuidString, content: c, trigger: nil))
        }
    }

    /// 点通知本身或「在访达中显示」：在访达中选中该文件。
    static func handle(_ response: UNNotificationResponse) {
        guard response.notification.request.content.categoryIdentifier == savedCategory,
              let path = response.notification.request.content.userInfo["path"] as? String,
              FileManager.default.fileExists(atPath: path) else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }
}
