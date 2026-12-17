import Foundation
import UIKit
import UniformTypeIdentifiers
import YiQiCore

// 隔空传送 V1 移动端宿主（docs/SPEC_UX.md §4，对齐 Android 基准）。
// 主 App 打开、回前台、重连或收到推送时自动对账；用户点「接收」才下载：流式解密到 App 私有目录，校验落盘后即 ACK，
// 再提供「存储到文件」「分享」和适用媒体的「保存到照片」。导出取消或失败都保留私有副本。
// 所有状态只在主线程改动；后台任务只在完成或进度回调时切回主线程。
final class AirDropModel: ObservableObject, @unchecked Sendable {
    enum Phase: Equatable { case unpaired, checking, ok, upgrade, auth, network(String) }

    enum Kind {
        case sending, waiting, delivered, sendCancelled, sendRejected, sendExpired, sendFailed
        case ready, receiving, savedPending, saved, cancelled, rejected, expired, receiveFailed
    }

    struct Device: Identifiable, Equatable {
        let id: String
        let name: String
        let formFactor: String
        let online: Bool
        let lastSeenAt: Int64
        let valid: Bool
    }

    struct Row: Identifiable {
        let id: String
        let out: Bool
        let kind: Kind
        let peer: String
        let fileName: String
        let size: Int
        let time: Int64
        let expiresAt: Int64
        var bytes = 0
        var total = 0
        var error: String?
        var file: URL?
        var canCancel: Bool { kind == .sending || kind == .waiting || kind == .receiving }
        var canReject: Bool { kind == .ready || kind == .receiveFailed }
        var canReceive: Bool { kind == .ready }
        var canRetry: Bool { kind == .sendFailed || kind == .receiveFailed }
        var isMedia: Bool {
            guard let file, let type = UTType(filenameExtension: file.pathExtension) else { return false }
            return type.conforms(to: .image) || type.conforms(to: .movie)
        }
    }

    /// 本机记录：发出的文件名（回执里没有）、收到文件的私有副本路径。按同步组分文件保存，只在本机。
    struct Record: Codable {
        let id: String
        let out: Bool
        let peerID: String
        let peer: String
        let name: String
        let size: Int
        let time: Int64
        var path: String?
        var pendingAck = false
    }

    private final class Job: @unchecked Sendable {
        let key: String
        let out: Bool
        let peerID: String
        let name: String
        let size: Int
        let started = AirDropModel.now
        var url: URL?
        var transferID: String?
        var bytes = 0
        var total: Int
        var error: String?
        var done = false
        var task: Task<Void, Never>?
        init(key: String, out: Bool, peerID: String, name: String, size: Int, url: URL? = nil) {
            self.key = key
            self.out = out
            self.peerID = peerID
            self.name = name
            self.size = size
            self.url = url
            total = size
        }
    }

    static let maxBytes = 104_857_600
    /// App 私有目录：不出现在「文件」App，导出靠「存储到文件」「分享」。
    static let inboxDir: URL = {
        let d = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AirDrop", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()

    @Published private(set) var phase: Phase = .unpaired
    @Published private(set) var selfName: String
    @Published private(set) var devices: [Device] = []
    @Published private(set) var inbox: [Row] = []
    @Published private(set) var records: [Row] = []
    @Published var message: String?

    let selfID = QiStore.deviceID
    let formFactor = UIDevice.current.userInterfaceIdiom == .pad ? "tablet" : "mobile"
    private var client: QiAirDropClient?
    private var key: QiKey?
    private var peers: [QiAirDropDevice] = []
    private var inboxRows: [QiAirDropTransfer] = []
    private var sentRows: [QiAirDropTransfer] = []
    private var saved: [Record] = []
    private var jobs: [Job] = []
    private var cancelledSends: [(peerID: String, name: String, size: Int, started: Int64)] = []
    private var nameUpdatedAt: Int64 = 0
    private var refreshing = false
    private var refreshAgain = false
    private var generation = 0

    private static let defaults = UserDefaults.standard

    init() {
        // 默认名：iPhone / iPad + 设备标识后 4 位，不读取需要特殊授权的用户设备名
        let model = UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone"
        let suffix = String(QiStore.deviceID.filter { $0.isLetter || $0.isNumber }.suffix(4)).uppercased()
        selfName = Self.defaults.string(forKey: "airdrop.name").flatMap(Self.validName) ?? "\(model) (\(suffix))"
        nameUpdatedAt = Int64(Self.defaults.double(forKey: "airdrop.nameAt"))
    }

    // MARK: 配对与能力探测（由 AppModel 转来 QiClipboardSync 的回调）

    func configure(_ key: QiKey?) {
        generation += 1
        jobs.forEach { $0.task?.cancel() }
        jobs = []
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

    func connectionChanged(_ status: QiSyncStatus) {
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
            if client == nil { client = try? QiAirDropClient(key: key, deviceID: selfID) }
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

    func event(_ e: QiAirDropEvent) { refresh() }

    private var profile: QiAirDropProfile {
        QiAirDropProfile(name: selfName, platform: "ios", formFactor: formFactor, updatedAt: nameUpdatedAt)
    }

    private func fail(_ e: Error) {
        switch e {
        case QiAirDropError.http(401), QiAirDropError.http(403): phase = .auth
        case QiAirDropError.insecureServer: phase = .network("服务器需要使用 HTTPS")
        default: phase = .network(Self.reason(e))
        }
    }

    /// 「重新检查 / 重试」
    func retry(_ sync: QiClipboardSync) {
        guard key != nil else { return }
        if phase == .ok { refresh(); return }
        // 非可用状态一律重新探测能力（中转可能已升级或降级），不复用旧客户端
        phase = .checking
        if sync.status == .connected { sync.retryAirDropProbe() } else { sync.reconnectNow() }
    }

    // MARK: 对账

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
                    self.jobs.removeAll { $0.out && $0.done && $0.transferID.map(sentIDs.contains) == true }
                    self.keepMetadata(transfers)
                    let received = Set(transfers.inbox.filter { $0.state == .received }.map(\.id))
                    if self.saved.contains(where: { $0.pendingAck && received.contains($0.id) }) {
                        self.saved = self.saved.map { var r = $0; if received.contains(r.id) { r.pendingAck = false }; return r }
                        self.store()
                    }
                    self.phase = .ok
                    self.publish()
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

    // MARK: 接收（用户点「接收」才下载）

    func receive(_ row: Row) {
        guard let client, let t = inboxRows.first(where: { $0.id == row.id }), t.state == .ready else { return }
        guard !jobs.contains(where: { !$0.out && $0.key == t.id && $0.error == nil && !$0.done }) else { return }
        jobs.removeAll { !$0.out && $0.key == t.id }
        let job = Job(key: t.id, out: false, peerID: t.fromDeviceID, name: t.fileName ?? "文件", size: t.plaintextSize ?? 0)
        jobs.append(job)
        message = nil
        publish()
        let gen = generation, peer = peerName(t.fromDeviceID)
        job.task = Task {
            let background = await Self.beginBackground()
            let outcome: (URL?, Bool, Error?)
            do {
                let url = try await client.receiveTransfer(t, toDirectory: Self.inboxDir) { n, total in
                    DispatchQueue.main.async {
                        job.bytes = n
                        job.total = total
                        self.publish()
                    }
                }
                outcome = (url, true, nil)
            } catch QiAirDropError.pendingAcknowledgement(let url) {
                outcome = (url, false, nil) // 已保存但确认没发出去：下次对账时补发
            } catch {
                outcome = (nil, false, error)
            }
            await Self.endBackground(background)
            await MainActor.run {
                guard gen == self.generation else { return }
                let (url, acked, failure) = outcome
                if let url {
                    self.remember(Record(id: t.id, out: false, peerID: t.fromDeviceID, peer: peer, name: url.lastPathComponent,
                                         size: t.plaintextSize ?? 0, time: Self.now, path: url.path, pendingAck: !acked))
                    self.jobs.removeAll { $0 === job }
                } else if let failure, !(failure is CancellationError), !Task.isCancelled {
                    job.error = Self.reason(failure)
                } else {
                    self.jobs.removeAll { $0 === job } // 取消下载只停本地，仍可重新接收
                }
                self.publish()
                self.refresh()
            }
        }
    }

    // MARK: 发送

    /// `.fileImporter` 选中的单个文件；读取期间配对 start/stopAccessingSecurityScopedResource。
    func send(_ url: URL, to device: Device) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let v = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]) else { message = "读取文件失败"; return }
        guard v.isRegularFile == true else { message = "一次只能发送一个文件"; return }
        let size = v.fileSize ?? 0
        guard size <= Self.maxBytes else { message = "文件超过 100 MiB，无法发送"; return }
        guard client != nil, device.valid, device.id != selfID else { message = "这台设备暂时不能接收文件"; return }
        message = nil
        let job = Job(key: UUID().uuidString, out: true, peerID: device.id, name: url.lastPathComponent, size: size, url: url)
        jobs.append(job)
        start(job)
        publish()
    }

    private func start(_ job: Job) {
        guard let client, let url = job.url else { return }
        let gen = generation, peer = peerName(job.peerID)
        job.error = nil
        job.task = Task {
            let background = await Self.beginBackground()
            let scoped = url.startAccessingSecurityScopedResource()
            let result: Result<QiAirDropTransfer, Error>
            do {
                result = .success(try await client.sendFile(fileURL: url, toDeviceID: job.peerID) { n, total in
                    DispatchQueue.main.async {
                        job.bytes = n
                        job.total = total
                        self.publish()
                    }
                })
            } catch {
                result = .failure(error)
            }
            if scoped { url.stopAccessingSecurityScopedResource() }
            await Self.endBackground(background)
            await MainActor.run {
                guard gen == self.generation else { return }
                switch result {
                case .success(let t):
                    job.transferID = t.id
                    job.done = true
                    self.remember(Record(id: t.id, out: true, peerID: job.peerID, peer: peer, name: job.name, size: job.size,
                                         time: job.started))
                case .failure(let error):
                    if error is CancellationError || Task.isCancelled {
                        self.cancelledSends.append((job.peerID, job.name, job.size, job.started))
                        self.jobs.removeAll { $0 === job } // 取消上传会顺带在服务端取消
                    } else {
                        job.error = Self.reason(error)
                    }
                }
                self.publish()
                self.refresh()
            }
        }
    }

    // MARK: 行内操作

    func cancel(_ row: Row) {
        if let job = jobs.first(where: { ($0.key == row.id || $0.transferID == row.id) && !$0.done && $0.error == nil }) {
            job.task?.cancel()
            return
        }
        guard row.out, let client, row.id.count == 32 else { return }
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
        if row.out, let job = jobs.first(where: { ($0.key == row.id || $0.transferID == row.id) && $0.error != nil }) {
            start(job)
            publish()
        } else if !row.out {
            receive(Row(id: row.id, out: false, kind: .ready, peer: row.peer, fileName: row.fileName, size: row.size,
                        time: row.time, expiresAt: row.expiresAt))
        }
    }

    func remove(_ device: Device) {
        guard let client else { return }
        Task {
            do { try await client.removeDevice(id: device.id) } catch { await MainActor.run { self.message = Self.reason(error) } }
            await MainActor.run { self.refresh() }
        }
    }

    /// 改本机名称：去首尾空白后 1–128 个 UTF-8 字节、无控制字符；失败时恢复原名并返回原因，页面保留输入供重试。
    func rename(_ input: String, done: @escaping (String?) -> Void) {
        guard let name = Self.validName(input) else { done("名称需为 1–128 个字节，且不能包含控制字符。"); return }
        let old = (selfName, nameUpdatedAt)
        selfName = name
        nameUpdatedAt = Self.now
        let persist = { [self] in
            Self.defaults.set(selfName, forKey: "airdrop.name")
            Self.defaults.set(Double(nameUpdatedAt), forKey: "airdrop.nameAt")
        }
        guard let client else { persist(); done(nil); return }
        let profile = self.profile
        Task {
            do {
                try await client.registerDevice(profile: profile)
                await MainActor.run { persist(); done(nil); self.refresh() }
            } catch {
                await MainActor.run {
                    (self.selfName, self.nameUpdatedAt) = old
                    done("保存失败：\(Self.reason(error))，请重试")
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

    private func savedFile(_ r: Record?) -> URL? {
        guard let p = r?.path, FileManager.default.fileExists(atPath: p) else { return nil }
        return URL(fileURLWithPath: p)
    }

    private func publish() {
        devices = peers.filter { $0.id != selfID }.map {
            Device(id: $0.id, name: $0.profile?.name ?? "未知设备", formFactor: $0.profile?.formFactor ?? "mobile",
                   online: $0.online, lastSeenAt: $0.lastSeenAt, valid: $0.profile != nil)
        }.sorted { $0.online != $1.online ? $0.online : $0.lastSeenAt > $1.lastSeenAt }

        var waiting: [Row] = [], done: [Row] = []
        for t in inboxRows {
            let r = record(t.id)
            let name = t.fileName ?? r?.name ?? "文件"
            let size = t.plaintextSize ?? r?.size ?? 0
            let peer = peerName(t.fromDeviceID)
            let job = jobs.first { !$0.out && $0.key == t.id }
            switch t.state {
            case .ready:
                if let job, job.error == nil, !job.done {
                    waiting.append(Row(id: t.id, out: false, kind: .receiving, peer: peer, fileName: name, size: size,
                                       time: t.createdAt, expiresAt: t.expiresAt, bytes: job.bytes, total: job.total))
                } else if let file = savedFile(r) {
                    waiting.append(Row(id: t.id, out: false, kind: .savedPending, peer: peer, fileName: name, size: size,
                                       time: t.createdAt, expiresAt: t.expiresAt, file: file))
                } else if let job, let e = job.error {
                    waiting.append(Row(id: t.id, out: false, kind: .receiveFailed, peer: peer, fileName: name, size: size,
                                       time: t.createdAt, expiresAt: t.expiresAt, error: e))
                } else {
                    waiting.append(Row(id: t.id, out: false, kind: .ready, peer: peer, fileName: name, size: size,
                                       time: t.createdAt, expiresAt: t.expiresAt))
                }
            case .uploading:
                continue
            case .received, .cancelled, .rejected, .expired:
                let kind: Kind = t.state == .received ? .saved : t.state == .cancelled ? .cancelled : t.state == .rejected ? .rejected : .expired
                done.append(Row(id: t.id, out: false, kind: kind, peer: peer, fileName: r?.name ?? name, size: r?.size ?? size,
                                time: t.finishedAt ?? t.createdAt, expiresAt: t.expiresAt, file: kind == .saved ? savedFile(r) : nil))
            }
        }
        var listed = Set<String>()
        for t in sentRows {
            listed.insert(t.id)
            let r = record(t.id)
            let kind: Kind
            switch t.state {
            case .uploading: kind = .sending
            case .ready: kind = .waiting
            case .received: kind = .delivered
            case .cancelled: kind = .sendCancelled
            case .rejected: kind = .sendRejected
            case .expired: kind = .sendExpired
            }
            var row = Row(id: t.id, out: true, kind: kind, peer: peerName(t.toDeviceID), fileName: r?.name ?? t.fileName ?? "文件",
                          size: t.plaintextSize ?? r?.size ?? 0, time: r?.time ?? t.createdAt, expiresAt: t.expiresAt)
            if kind == .sending, let job = jobs.first(where: { $0.out && $0.transferID == t.id && !$0.done }) {
                row.bytes = job.bytes
                row.total = job.total
            }
            done.append(row)
        }
        for job in jobs where job.out && job.transferID.map(listed.contains) != true {
            let kind: Kind = job.error != nil ? .sendFailed : job.done ? .waiting : .sending
            done.append(Row(id: job.transferID ?? job.key, out: true, kind: kind, peer: peerName(job.peerID), fileName: job.name,
                            size: job.size, time: job.started, expiresAt: 0, bytes: job.bytes, total: job.total, error: job.error))
        }
        inbox = waiting
        records = Array(done.sorted { $0.time > $1.time }.prefix(100))
    }

    /// 拒收 / 取消 / 过期后服务端删掉信封，文件名和大小随之消失：趁还看得到时记进本机记录，之后一直用它。
    /// 上传途中取消时本机还不知道传送 ID，按「同一对方、取消前后创建」把最近取消的任务对上号。
    private func keepMetadata(_ transfers: QiAirDropTransfers) {
        var known = Set(saved.map(\.id)), added: [Record] = []
        for t in transfers.inbox where !known.contains(t.id) {
            guard let name = t.fileName else { continue }
            added.append(Record(id: t.id, out: false, peerID: t.fromDeviceID, peer: peerName(t.fromDeviceID), name: name,
                                size: t.plaintextSize ?? 0, time: t.createdAt))
            known.insert(t.id)
        }
        for t in transfers.sent where !known.contains(t.id) {
            if let name = t.fileName {
                added.append(Record(id: t.id, out: true, peerID: t.toDeviceID, peer: peerName(t.toDeviceID), name: name,
                                    size: t.plaintextSize ?? 0, time: t.createdAt))
            } else if t.state == .cancelled,
                      let i = cancelledSends.firstIndex(where: { $0.peerID == t.toDeviceID && t.createdAt >= $0.started - 60_000 }) {
                let c = cancelledSends.remove(at: i)
                added.append(Record(id: t.id, out: true, peerID: c.peerID, peer: peerName(c.peerID), name: c.name, size: c.size,
                                    time: c.started))
            }
        }
        cancelledSends.removeAll { Self.now - $0.started > 3_600_000 }
        guard !added.isEmpty else { return }
        saved = Array((added + saved).prefix(200))
        store()
    }

    private func recordsURL(_ key: QiKey) -> URL {
        let safe = String(key.verifier.map { "/\\+=".contains($0) ? "_" : $0 })
        return Self.inboxDir.deletingLastPathComponent().appendingPathComponent("airdrop-records-\(safe).json")
    }

    private func remember(_ r: Record) {
        saved.removeAll { $0.id == r.id }
        saved.insert(r, at: 0)
        if saved.count > 200 { saved.removeLast(saved.count - 200) }
        store()
    }

    private func store() {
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
        case let e as CocoaError where e.code == .fileWriteOutOfSpace: return "存储空间不足"
        case let e as CocoaError where e.code == .fileReadNoPermission || e.code == .fileWriteNoPermission: return "没有权限读写这个文件"
        case let e as POSIXError where e.code == .ENOSPC: return "存储空间不足"
        case let e as POSIXError where e.code == .EACCES || e.code == .EPERM: return "没有权限读写这个文件"
        case let e as URLError where e.code == .timedOut: return "网络超时，请重试"
        default: return "网络异常，请重试"
        }
    }

    /// 切到后台时多争取一点时间把当前传输做完（系统给多少算多少，超时即结束任务）。
    private final class TaskBox: @unchecked Sendable { var id = UIBackgroundTaskIdentifier.invalid }

    @MainActor private static func beginBackground() -> UIBackgroundTaskIdentifier {
        let box = TaskBox()
        box.id = UIApplication.shared.beginBackgroundTask(withName: "YiQi AirDrop") {
            UIApplication.shared.endBackgroundTask(box.id)
            box.id = .invalid
        }
        return box.id
    }

    @MainActor private static func endBackground(_ id: UIBackgroundTaskIdentifier) {
        if id != .invalid { UIApplication.shared.endBackgroundTask(id) }
    }
}
