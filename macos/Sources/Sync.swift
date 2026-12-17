import AppKit
import Foundation
import YiQiCore

typealias QiKey = YiQiCore.QiKey
typealias Clip = YiQiCore.QiClip
typealias Frame = YiQiCore.QiFrame
typealias SyncStatus = YiQiCore.QiSyncStatus
typealias Pairing = YiQiCore.QiPairing

final class Store {
    static let dir: URL = {
        let d = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("YiQi")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        return d
    }()

    static var pairCode: String? {
        get { try? String(contentsOf: dir.appendingPathComponent("pair.txt"), encoding: .utf8) }
        set {
            let f = dir.appendingPathComponent("pair.txt")
            if let v = newValue {
                _ = FileManager.default.createFile(atPath: f.path, contents: Data(v.utf8),
                                               attributes: [.posixPermissions: 0o600])
            } else {
                try? FileManager.default.removeItem(at: f)
            }
        }
    }

    static var betaUpdates: Bool {
        get { FileManager.default.fileExists(atPath: dir.appendingPathComponent("beta-updates").path) }
        set {
            let f = dir.appendingPathComponent("beta-updates")
            if newValue { _ = FileManager.default.createFile(atPath: f.path, contents: nil) } else { try? FileManager.default.removeItem(at: f) }
        }
    }

    static let deviceID: String = {
        let f = dir.appendingPathComponent("device-id")
        if let s = try? String(contentsOf: f, encoding: .utf8), !s.isEmpty { return s }
        let id = UUID().uuidString
        try? id.write(to: f, atomically: true, encoding: .utf8)
        return id
    }()
}


private final class MacClipboard: QiClipboardAdapter {
    let pasteboard: NSPasteboard
    init(_ pasteboard: NSPasteboard) { self.pasteboard = pasteboard }
    var changeCount: Int { pasteboard.changeCount }
    var isRemoteHandoff: Bool {
        pasteboard.types?.contains(NSPasteboard.PasteboardType(QiClipboardState.remoteHandoffType)) == true
    }
    func readText() -> String? {
        guard !isRemoteHandoff else { return nil }
        return pasteboard.string(forType: .string)
    }
    func writeText(_ text: String) {
        // Never fetch the old body while replacing it; always apply host-only scope.
        _ = pasteboard.prepareForNewContents(with: [.currentHostOnly])
        pasteboard.setString(text, forType: .string)
    }
}
private final class MacSyncStorage: QiSyncStorage {
    let deviceID: String
    var directory: URL { Store.dir }
    var latestClip: QiCachedText?
    init(deviceID: String) { self.deviceID = deviceID }
}
final class ClipboardSync: YiQiCore.QiClipboardSync, @unchecked Sendable {
    private var pollTimer: Timer?
    private var wakeObserver: NSObjectProtocol?
    init(pasteboard: NSPasteboard = .general, deviceID: String = Store.deviceID) {
        super.init(clipboard: MacClipboard(pasteboard), storage: MacSyncStorage(deviceID: deviceID),
                   initialChangeCount: pasteboard.changeCount, pingInterval: 30, role: .host)
        pollTimer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: true) { [weak self] _ in
            self?.syncLocalPasteboardIfNeeded()
        }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification,
            object: nil, queue: .main) { [weak self] _ in
            self?.reconnectNow()
            self?.dict?.syncNow()
        }
    }
    deinit {
        pollTimer?.invalidate()
        if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) }
    }
}
