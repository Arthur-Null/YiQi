import Foundation
import UIKit
import YiQiCore

typealias QiKey = YiQiCore.QiKey
typealias QiClip = YiQiCore.QiClip
typealias QiSyncStatus = YiQiCore.QiSyncStatus
typealias QiPairing = YiQiCore.QiPairing

private final class IOSClipboard: QiClipboardAdapter {
    var changeCount: Int { UIPasteboard.general.changeCount }
    func readText() -> String? {
        let pasteboard = UIPasteboard.general
        return pasteboard.hasStrings ? pasteboard.string : nil
    }
    func writeText(_ text: String) { UIPasteboard.general.string = text }
}
private final class IOSSyncStorage: QiSyncStorage {
    let deviceID: String
    var directory: URL { QiStore.containerDir }
    init(deviceID: String) { self.deviceID = deviceID }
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
