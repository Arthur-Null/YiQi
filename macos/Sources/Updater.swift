import AppKit
import Foundation
import YiQiCore
import notify

enum UpdateInstallPhase: Equatable {
    case idle
    case downloading(Double)
    case verifying
    case authorizing
    case installing
    case failed(String)
}

enum Updater {
    typealias Release = QiReleaseChecker.Release
    static let expectedTeamID = "P2D24C8SS5"
    static let asset = "YiQi-macOS.pkg"
    static var current: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "" }

    static func check(includeBeta: Bool, completion: @escaping (QiReleaseChecker.Release?) -> Void) {
        check(includeBeta: includeBeta) { release, _ in completion(release) }
    }

    static func check(includeBeta: Bool, _ done: @escaping (Release?, Bool) -> Void) {
        QiReleaseChecker.check(assetName: asset, current: current, includeBeta: includeBeta, done)
    }

    static func install(_ release: QiReleaseChecker.Release, onPhase: @escaping (UpdateInstallPhase) -> Void) {
        UpdateDownload(release, onPhase).start()
    }

    static func openInBrowser(_ release: QiReleaseChecker.Release) {
        if accepts(release.download, release) { NSWorkspace.shared.open(release.download) }
    }

    fileprivate static func accepts(_ url: URL, _ release: Release, redirect: Bool = false) -> Bool {
        guard url.scheme == "https", url.port == nil, url.user == nil, url.password == nil,
              url.fragment == nil, let host = url.host else { return false }
        if redirect && ["release-assets.githubusercontent.com", "objects.githubusercontent.com"].contains(host) {
            return true
        }
        return host == "github.com" && url.query == nil &&
            url.path == "/Arthur-Null/YiQi/releases/download/v\(release.version)/\(asset)"
    }
}

// URLSession owns the delegate until invalidation. All mutable state is confined
// to its serial delegate queue. The UI only receives main-queue notifications.
private final class UpdateDownload: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    let release: Updater.Release
    let callback: (UpdateInstallPhase) -> Void
    private var failure: String?
    private var finished = false

    init(_ release: Updater.Release, _ callback: @escaping (UpdateInstallPhase) -> Void) {
        self.release = release
        self.callback = callback
    }

    private func phase(_ value: UpdateInstallPhase) {
        DispatchQueue.main.async { self.callback(value) }
    }

    func start() {
        guard PackageVerifier.team == Updater.expectedTeamID, Updater.accepts(release.download, release),
              QiReleaseChecker.isNewer(release.version, than: Updater.current),
              release.size.map({ (1...PackageVerifier.maxSize).contains($0) }) ?? true
        else { phase(.failed("更新地址、版本或大小异常。")); return }
        phase(.downloading(0))
        let session = URLSession(configuration: .ephemeral, delegate: self, delegateQueue: nil)
        session.downloadTask(with: release.download).resume()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        guard let url = request.url, Updater.accepts(url, release, redirect: true) else {
            failure = "下载重定向地址不受信任。"
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite total: Int64) {
        let expected = release.size ?? total
        if totalBytesWritten > (release.size ?? PackageVerifier.maxSize) || total > PackageVerifier.maxSize {
            failure = "安装包大小异常。"
            downloadTask.cancel()
        } else if expected > 0 {
            phase(.downloading(min(1, Double(totalBytesWritten) / Double(expected))))
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        finished = true
        guard failure == nil, let response = downloadTask.response as? HTTPURLResponse, response.statusCode == 200,
              let url = response.url, Updater.accepts(url, release, redirect: true)
        else { phase(.failed(failure ?? "下载更新失败。")); return }
        let fm = FileManager.default
        let cache = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches/im.yiqi.app/updates")
        let dir = cache.appendingPathComponent(UUID().uuidString)
        let pkg = dir.appendingPathComponent(Updater.asset)
        do {
            try fm.createDirectory(at: cache, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            guard mkdir(dir.path, 0o700) == 0 else { throw UpdateError("无法创建更新目录。") }
            defer { try? fm.removeItem(at: dir) }
            try fm.moveItem(at: location, to: pkg)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: pkg.path)
            phase(.downloading(1))
            phase(.verifying)
            let digest = try PackageVerifier.verify(pkg, current: Updater.current, version: release.version,
                                                    digest: release.digest, size: release.size)
            try PackageVerifier.verifyHelper()
            try authorize(pkg, digest: digest)
            phase(.idle)
        } catch {
            phase(.failed(error.localizedDescription))
        }
    }

    private func authorize(_ pkg: URL, digest: String) throws {
        let helper = Process()
        helper.executableURL = URL(fileURLWithPath: PackageVerifier.helper)
        helper.arguments = ["--authorize", pkg.path, release.version, digest]
        let errors = Pipe()
        helper.standardError = errors
        var token: Int32 = 0
        // The installer restarts this app. Once root has its own verified copy,
        // release our cache before that restart. A notification never grants trust.
        let registered = notify_register_dispatch(PackageVerifier.installing, &token, .main) { [weak self] _ in
            try? FileManager.default.removeItem(at: pkg.deletingLastPathComponent())
            self?.callback(.installing)
        } == NOTIFY_STATUS_OK
        defer { if registered { notify_cancel(token) } }
        phase(.authorizing)
        try helper.run()
        let message = errors.fileHandleForReading.readDataToEndOfFile()
        helper.waitUntilExit()
        if helper.terminationStatus == 2 { return }
        guard helper.terminationStatus == 0 else {
            throw UpdateError(message.isEmpty ? "系统安装失败。" : String(decoding: message, as: UTF8.self))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        session.finishTasksAndInvalidate()
        if !finished { phase(.failed(failure ?? error?.localizedDescription ?? "下载更新失败。")) }
    }
}
