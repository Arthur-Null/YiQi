import Foundation
import YiQiCore

enum QiUpdater {
    typealias Release = QiReleaseChecker.Release
    static let releases = QiReleaseChecker.releases
    static var current: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0" }
    static func isNewer(_ value: String, than current: String) -> Bool {
        QiReleaseChecker.isNewer(value, than: current)
    }
    static func check(includeBeta: Bool, _ done: @escaping (Release?, Bool) -> Void) {
        QiReleaseChecker.check(assetName: "YiQi-iOS.ipa", current: current, includeBeta: includeBeta, done)
    }
}
