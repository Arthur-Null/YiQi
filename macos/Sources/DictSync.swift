import CoreGraphics
import Foundation
import YiQiCore

typealias Gzip = YiQiCore.QiGzip

struct MaintenanceRecord: Decodable {
    let generation: String
    let result: Bool
    let timestamp: TimeInterval

    static func read(_ kind: String, in dir: URL, generation: String) -> MaintenanceRecord? {
        let path = dir.appendingPathComponent(".yiqi-\(kind)-result.json")
        guard let data = try? Data(contentsOf: path),
              let record = try? JSONDecoder().decode(Self.self, from: data),
              record.generation == generation, record.timestamp.isFinite else { return nil }
        return record
    }
}

final class DictSync: YiQiCore.QiDictSync {
    init(userDir: URL = Rime.userDir, trigger: (() -> Void)? = nil) {
        super.init(userDir: userDir, trigger: QiRimeSyncClosure {
            if let trigger { trigger(); return true }
            guard FileManager.default.fileExists(atPath: userDir.appendingPathComponent("rime_frost.userdb").path),
                  Self.idle else { return false }
            let generation = UUID().uuidString
            let start = Date().timeIntervalSince1970
            Self.postSync(generation)
            // 在专用队列等待输入法确认，通知投递本身不代表维护成功。
            let deadline = ProcessInfo.processInfo.systemUptime + 39
            repeat {
                if let record = MaintenanceRecord.read("sync", in: userDir, generation: generation) {
                    return record.timestamp >= start && record.result
                }
                Thread.sleep(forTimeInterval: 0.25)
            } while ProcessInfo.processInfo.systemUptime < deadline
            return false
        })
    }

    private static var idle: Bool {
        let events: [CGEventType] = [.keyDown, .keyUp, .flagsChanged, .mouseMoved, .leftMouseDown,
                                    .rightMouseDown, .otherMouseDown, .leftMouseDragged, .scrollWheel]
        return events.allSatisfy {
            let seconds = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0)
            return seconds.isFinite && seconds >= 15 && seconds < Double.greatestFiniteMagnitude
        }
    }

    static func postSync(_ generation: String = UUID().uuidString) {
        DistributedNotificationCenter.default().postNotificationName(
            .init("YiQiSyncNotification"), object: generation, userInfo: nil, deliverImmediately: true)
    }
}
