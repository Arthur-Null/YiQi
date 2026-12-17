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
    // Legacy synchronous entry points never touch pasted/XPC on the main thread.
    var changeCount: Int { QiStore.lastPasteboardChangeCount ?? -1 }
    func readText() -> String? { nil }
    func writeText(_ text: String) { writeTextAsync(text) { _ in } }

    func readStateAsync(_ completion: @escaping @Sendable (QiClipboardState) -> Void) {
        Self.queue.async {
            let board = UIPasteboard.general
            completion(QiClipboardState(changeCount: board.changeCount,
                isRemoteHandoff: board.types.contains(QiClipboardState.remoteHandoffType)))
        }
    }
    func readTextAsync(_ completion: @escaping @Sendable (String?) -> Void) {
        Self.queue.async {
            let board = UIPasteboard.general
            // Core must have committed this count before asking for any body data.
            guard QiStore.lastPasteboardChangeCount == board.changeCount,
                  !board.types.contains(QiClipboardState.remoteHandoffType) else {
                completion(nil); return
            }
            completion(board.hasStrings ? board.string : nil)
        }
    }
    func writeTextAsync(_ text: String, _ completion: @escaping @Sendable (Int) -> Void) {
        Self.queue.async {
            let board = UIPasteboard.general
            board.setItems([[UTType.utf8PlainText.identifier: text]], options: [.localOnly: true])
            let count = board.changeCount
            QiStore.lastPasteboardChangeCount = count
            completion(count)
        }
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
    /// role 只有主 App 传 .host（隔空传送宿主）；键盘扩展不传，保持 nil：不发 hello、不协商 airdrop-v1，行为与以前完全一致。
    init(deviceID: String = QiStore.deviceID, role: QiAirDropRole? = nil) {
        super.init(clipboard: IOSClipboard(), storage: IOSSyncStorage(deviceID: deviceID), role: role)
    }
}
