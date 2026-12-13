import CryptoKit
import Darwin
import Foundation

struct DictScope: Codable, Equatable {
    let group: String
    let deviceID: String
}

struct DictCheckpoint: Codable, Equatable {
    let scope: DictScope
    let userDir: String
    var installationID: String
    var lastSuccessfulMaintenanceAt: Date?
    var localSignature: String?
    var localChangeGeneration = 0
    var exportedGeneration = 0
    var remotePending: [String: String] = [:]
    var remoteApplied: [String: String] = [:]
    var lastUploadedFingerprint: Data?
    var lastExportedFingerprint: Data?
    var exportUnconfirmed = false
    var bootstrapCompleted = false

    func needsMaintenance(at now: Date) -> Bool {
        !bootstrapCompleted || !remotePending.isEmpty ||
            (localChangeGeneration != exportedGeneration &&
                now.timeIntervalSince(lastSuccessfulMaintenanceAt ?? .distantPast) >= 1800)
    }
}

// App Group 内 App 和扩展各有自己的串行队列。文件锁覆盖读取、修改和原子替换，
// 同步期间也防止另一进程读取 Rime 正在原地写入的半份导出文件。
struct DictStore {
    let root: URL
    let scope: DictScope
    private let fm = FileManager.default
    private var checkpoint: URL { root.appendingPathComponent(".yiqi-dict.json") }
    private var sync: URL { root.appendingPathComponent("sync") }
    private var db: URL { root.appendingPathComponent("rime_frost.userdb") }

    static func valid(_ id: String) -> Bool {
        id.range(of: #"\A[A-Za-z0-9_-]{1,64}\z"#, options: .regularExpression) != nil
    }

    var installation: String {
        guard let s = try? String(contentsOf: root.appendingPathComponent("installation.yaml"), encoding: .utf8),
              let line = s.split(separator: "\n").first(where: { $0.hasPrefix("installation_id:") })
        else { return "" }
        let id = line.dropFirst("installation_id:".count).trimmingCharacters(in: CharacterSet(charactersIn: " \"'\r"))
        return Self.valid(id) ? id : ""
    }

    func snapshot(_ id: String) -> URL {
        sync.appendingPathComponent(id).appendingPathComponent(QiDictSync.file)
    }

    func save(_ state: DictCheckpoint) throws {
        try JSONEncoder().encode(state).write(to: checkpoint, options: .atomic)
    }

    func transaction(activate: Bool = false, current: () -> Bool = { true },
                     _ body: (inout DictCheckpoint) throws -> Void) throws {
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let fd = open(root.appendingPathComponent(".yiqi-dict.lock").path, O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { close(fd) }
        guard flock(fd, LOCK_EX) == 0 else { throw CocoaError(.fileWriteUnknown) }
        guard current() else { return }
        let old = try? JSONDecoder().decode(DictCheckpoint.self, from: Data(contentsOf: checkpoint))
        let id = installation
        var state = DictCheckpoint(scope: scope, userDir: root.path, installationID: id)
        if let old, old.scope == scope, old.userDir == root.path {
            if id.isEmpty || old.installationID == id {
                state = old
            } else if !old.installationID.isEmpty {
                try archiveSnapshots(preserve: id, only: old.installationID)
            }
        } else {
            // 旧连接的迟到回调没有切换分组的权限。首次升级若无法确定归属，隔离旧快照。
            guard activate || old == nil && scope.group.isEmpty else { return }
            if old != nil || !scope.group.isEmpty {
                try archiveSnapshots(preserve: old == nil && !fm.fileExists(atPath: checkpoint.path) ? id : "")
            }
        }
        try body(&state)
        if state != old { try save(state) }
    }

    private func archiveSnapshots(preserve: String, only: String? = nil) throws {
        guard fm.fileExists(atPath: sync.path) else { return }
        let archive = root.appendingPathComponent(".yiqi-archive/\(UUID().uuidString)")
        for dir in try fm.contentsOfDirectory(at: sync, includingPropertiesForKeys: nil)
            where dir.lastPathComponent != preserve && (only == nil || dir.lastPathComponent == only) {
            let file = dir.appendingPathComponent(QiDictSync.file)
            guard fm.fileExists(atPath: file.path) else { continue }
            let dest = archive.appendingPathComponent(dir.lastPathComponent)
            try fm.createDirectory(at: dest, withIntermediateDirectories: true)
            try fm.moveItem(at: file, to: dest.appendingPathComponent(QiDictSync.file))
        }
    }

    func receive(_ data: Data, from: String, state: inout DictCheckpoint) throws {
        guard from.lowercased() != state.installationID.lowercased(), from != scope.deviceID else { return }
        let file = snapshot(from)
        if (try? Data(contentsOf: file)) != data {
            try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: file, options: .atomic)
        }
        record(data, from: from, state: &state)
    }

    private func record(_ data: Data, from: String, state: inout DictCheckpoint) {
        let hash = Data(SHA256.hash(data: data)).base64EncodedString()
        state.remotePending[from] = state.remoteApplied[from] == hash ? nil : hash
    }

    func reconcile(_ state: inout DictCheckpoint) throws {
        state.remotePending.removeAll()
        guard fm.fileExists(atPath: sync.path) else { return }
        for dir in try fm.contentsOfDirectory(at: sync, includingPropertiesForKeys: nil) {
            let id = dir.lastPathComponent
            guard Self.valid(id), id.lowercased() != state.installationID.lowercased() else { continue }
            let file = snapshot(id)
            if fm.fileExists(atPath: file.path) {
                record(try Data(contentsOf: file), from: id, state: &state)
            }
        }
    }

    func stamp(_ file: URL) -> String? {
        guard let a = try? fm.attributesOfItem(atPath: file.path),
              let date = a[.modificationDate] as? Date else { return nil }
        return "\(date.timeIntervalSince1970)-\(a[.size] ?? 0)-\(a[.systemFileNumber] ?? 0)"
    }

    // LevelDB 数据文件与 WAL；排除仅随打开/诊断变化的 LOG、LOCK 等文件。
    func localSignature() -> String? {
        var directory: ObjCBool = false
        guard fm.fileExists(atPath: db.path, isDirectory: &directory) else { return nil }
        guard directory.boolValue else { return stamp(db) }
        guard let files = try? fm.contentsOfDirectory(at: db, includingPropertiesForKeys: nil) else { return nil }
        let entries = files.filter { ["log", "ldb", "sst"].contains($0.pathExtension) }
            .compactMap { f in stamp(f).map { f.lastPathComponent + ":" + $0 } }.sorted()
        return entries.isEmpty ? nil : Data(SHA256.hash(data: Data(entries.joined().utf8))).base64EncodedString()
    }
}
