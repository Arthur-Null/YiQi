import Foundation
import YiQiCore

typealias QiGzip = YiQiCore.QiGzip

final class QiDictSync: YiQiCore.QiDictSync {
    init(userDir: URL = QiStore.rimeUserDir, trigger: @escaping () -> Bool) {
        super.init(userDir: userDir, trigger: QiRimeSyncClosure(trigger))
    }
}
