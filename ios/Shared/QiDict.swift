import Foundation
import YiQiCore

typealias QiGzip = YiQiCore.QiGzip

// 扩展中的所有控制器共享同一个引擎。重新显示时先取消尚未拿到引擎锁的维护。
enum QiEngineAccess {
    static let engine = NSRecursiveLock()
    static let visibility = NSLock()
    static var visible = true
}

final class QiDictSync: YiQiCore.QiDictSync {
    init(userDir: URL = QiStore.rimeUserDir, trigger: (() -> Bool)?) {
        let guarded = trigger.map { action in
            QiRimeSyncClosure {
                QiEngineAccess.engine.withLock {
                    guard !QiEngineAccess.visibility.withLock({ QiEngineAccess.visible }) else { return false }
                    return action()
                }
            }
        }
        super.init(userDir: userDir, trigger: guarded)
        if guarded != nil { super.setKeyboardVisible(true) }
    }

    override func setKeyboardVisible(_ visible: Bool) {
        QiEngineAccess.visibility.withLock { QiEngineAccess.visible = visible }
        super.setKeyboardVisible(visible)
    }

    override func isCurrentGroup(_ verifier: String) -> Bool {
        verifier.isEmpty || QiStore.pairCode.flatMap(QiKey.init(pairCode:))?.verifier == verifier
    }
}
