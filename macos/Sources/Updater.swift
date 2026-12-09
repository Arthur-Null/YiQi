import AppKit
import Foundation
import YiQiCore

enum Updater {
    typealias Release = QiReleaseChecker.Release
    static let releases = QiReleaseChecker.releases
    static var current: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0" }
    static func isNewer(_ value: String, than current: String) -> Bool {
        QiReleaseChecker.isNewer(value, than: current)
    }
    static func check(includeBeta: Bool, _ done: @escaping (Release?, Bool) -> Void) {
        QiReleaseChecker.check(assetName: "YiQi-macOS.pkg", current: current, includeBeta: includeBeta, done)
    }
    static func install(_ r: Release, _ done: @escaping (String?) -> Void) {
        URLSession.shared.downloadTask(with: r.download) { tmp, resp, err in
            DispatchQueue.main.async {
                guard let tmp, (resp as? HTTPURLResponse)?.statusCode == 200 else {
                    done("下载失败\(err.map { "：\($0.localizedDescription)" } ?? "")，请稍后重试。")
                    return
                }
                let dest = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
                    .appendingPathComponent("YiQi-\(r.version).pkg")
                try? FileManager.default.removeItem(at: dest)
                do {
                    try FileManager.default.moveItem(at: tmp, to: dest)
                    NSWorkspace.shared.open(dest)
                    done(nil)
                } catch {
                    done("保存安装包失败：\(error.localizedDescription)")
                }
            }
        }.resume()
    }
}
