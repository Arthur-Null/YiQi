import Foundation
import YiQiCore

typealias Gzip = YiQiCore.QiGzip

final class DictSync: YiQiCore.QiDictSync {
    init(userDir: URL = Rime.userDir, trigger: @escaping () -> Void = DictSync.postSync) {
        super.init(userDir: userDir, trigger: QiRimeSyncClosure { trigger(); return true })
    }
    static func postSync() {
        DistributedNotificationCenter.default().postNotificationName(
            .init("YiQiSyncNotification"), object: nil, userInfo: nil, deliverImmediately: true)
    }
}
