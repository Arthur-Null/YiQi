import Foundation
import UIKit
import UniformTypeIdentifiers
import YiQiCore

typealias QiKey = YiQiCore.QiKey
typealias QiClip = YiQiCore.QiClip
typealias QiSyncStatus = YiQiCore.QiSyncStatus
typealias QiPairing = YiQiCore.QiPairing

private final class IOSClipboard: QiClipboardAdapter {
    private static let queue = DispatchQueue(label: "im.yiqi.pasteboard", qos: .utility)
    var changeCount: Int { UIPasteboard.general.changeCount }
    func readText() -> String? {
        // Synchronous reads are never allowed to block the keyboard's main thread.
        guard !Thread.isMainThread else { return nil }
        return Self.readPasteboardText()
    }
    private static func readPasteboardText() -> String? {
        let pasteboard = UIPasteboard.general
        return pasteboard.hasStrings ? pasteboard.string : nil
    }
    func readTextAsync(_ completion: @escaping @Sendable (String?) -> Void) {
        Self.queue.async { completion(Self.readPasteboardText()) }
    }
    func writeText(_ text: String) {
        UIPasteboard.general.setItems([[UTType.utf8PlainText.identifier: text]], options: [.localOnly: true])
    }
}
private final class IOSSyncStorage: QiSyncStorage {
    let deviceID: String
    var directory: URL { QiStore.containerDir }
    init(deviceID: String) { self.deviceID = deviceID }
    var lastChangeCount: Int? {
        get { QiStore.lastPasteboardChangeCount }
        set { QiStore.lastPasteboardChangeCount = newValue }
    }
    var latestClip: QiCachedText? {
        get { QiStore.latestClip.map { QiCachedText(text: $0.text, ts: $0.ts, fromRemote: $0.fromRemote) } }
        set { QiStore.latestClip = newValue.map { CachedClip(text: $0.text, ts: $0.ts, fromRemote: $0.fromRemote) } }
    }
}
final class QiClipboardSync: YiQiCore.QiClipboardSync, @unchecked Sendable {
    init(deviceID: String = QiStore.deviceID) {
        super.init(clipboard: IOSClipboard(), storage: IOSSyncStorage(deviceID: deviceID))
    }
}
