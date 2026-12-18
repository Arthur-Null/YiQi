import Foundation
import Carbon
import notify

@main
enum UpdateHelper {
    // NSAppleScript runs on the main thread of a separate, unprivileged process
    // so the companion remains responsive while the authorization sheet is up.
    static func authorize(_ args: [String]) throws {
        try PackageVerifier.verifyHelper()
        let source = """
        on authorize(pkgPath, pkgVersion, pkgDigest)
            do shell script "/Applications/YiQi.app/Contents/Helpers/YiQiUpdateHelper --install " & quoted form of pkgPath & " " & quoted form of pkgVersion & " " & quoted form of pkgDigest with administrator privileges
        end authorize
        """
        let event = NSAppleEventDescriptor(eventClass: AEEventClass(kASAppleScriptSuite),
                                           eventID: AEEventID(kASSubroutineEvent), targetDescriptor: nil,
                                           returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
        event.setParam(NSAppleEventDescriptor(string: "authorize"), forKeyword: AEKeyword(keyASSubroutineName))
        let params = NSAppleEventDescriptor.list()
        for (index, arg) in args.dropFirst(2).enumerated() {
            params.insert(NSAppleEventDescriptor(string: arg), at: index + 1)
        }
        event.setParam(params, forKeyword: AEKeyword(keyDirectObject))
        guard let script = NSAppleScript(source: source) else { throw UpdateError("无法请求管理员授权。") }
        var error: NSDictionary?
        script.executeAppleEvent(event, error: &error)
        if let error {
            if error[NSAppleScript.errorNumber] as? Int == -128 { exit(2) }
            throw UpdateError(error[NSAppleScript.errorMessage] as? String ?? "管理员授权或安装失败。")
        }
    }

    static func copyPackage(_ path: String, to destination: URL) throws {
        let fd = open(path, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK)
        guard fd >= 0 else { throw UpdateError("安装包路径无效。") }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_nlink == 1,
              (1...PackageVerifier.maxSize).contains(st.st_size) else { throw UpdateError("安装包文件异常。") }
        let out = open(destination.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW_ANY, 0o600)
        guard out >= 0 else { throw UpdateError("无法创建安装副本。") }
        defer { close(out) }
        let input = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        let output = FileHandle(fileDescriptor: out, closeOnDealloc: false)
        var remaining = Int(st.st_size)
        while remaining > 0 {
            guard let data = try input.read(upToCount: min(remaining, 1 << 20)), !data.isEmpty
            else { throw UpdateError("安装包读取失败。") }
            try output.write(contentsOf: data)
            remaining -= data.count
        }
    }

    static func install(_ pkg: URL) throws {
        // Launch a new session with no inherited pipes to the companion or its authorization process.
        let argv = ["/usr/sbin/installer", "-pkg", pkg.path, "-target", "/"].map { strdup($0) } + [nil]
        let env = PackageVerifier.environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { (argv + env).forEach { free($0) } }
        var attr: posix_spawnattr_t?
        var actions: posix_spawn_file_actions_t?
        let failure = UpdateError("系统安装失败。")
        guard posix_spawnattr_init(&attr) == 0, posix_spawn_file_actions_init(&actions) == 0 else { throw failure }
        defer { posix_spawnattr_destroy(&attr); posix_spawn_file_actions_destroy(&actions) }
        guard posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT)) == 0 else { throw failure }
        for fd: Int32 in 0...2 {
            guard posix_spawn_file_actions_addopen(&actions, fd, "/dev/null", O_RDWR, 0) == 0 else { throw failure }
        }
        var pid: pid_t = 0
        guard posix_spawn(&pid, "/usr/sbin/installer", &actions, &attr, argv, env) == 0 else { throw failure }
        var status: Int32 = 0
        while waitpid(pid, &status, 0) < 0 {
            if errno != EINTR { throw failure }
        }
        guard status == 0 else { throw failure }
    }

    static func privileged(_ args: [String]) throws {
        umask(0o077)
        signal(SIGHUP, SIG_IGN)
        let lock = open("/private/var/run/im.yiqi.update.lock", O_CREAT | O_RDWR | O_NOFOLLOW_ANY, 0o600)
        guard lock >= 0, flock(lock, LOCK_EX | LOCK_NB) == 0 else { throw UpdateError("另一个更新正在进行。") }
        defer { close(lock) }
        try PackageVerifier.verifyHelper()
        let work = URL(fileURLWithPath: "/private/var/tmp/yiqi-update." + UUID().uuidString)
        guard mkdir(work.path, 0o700) == 0 else { throw UpdateError("无法创建临时安装目录。") }
        defer { try? FileManager.default.removeItem(at: work) }
        let pkg = work.appendingPathComponent("YiQi-macOS.pkg")
        try copyPackage(args[2], to: pkg)
        let data = try Data(contentsOf: URL(fileURLWithPath: "/Applications/YiQi.app/Contents/Info.plist"))
        guard let info = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              info["CFBundleIdentifier"] as? String == "im.yiqi.app",
              let current = info["CFBundleShortVersionString"] as? String else { throw UpdateError("无法确认当前版本。") }
        _ = try PackageVerifier.verify(pkg, current: current, version: args[3], digest: args[4], size: nil)
        notify_post(PackageVerifier.installing)
        try install(pkg)
    }

    static func main() {
        let args = CommandLine.arguments
        guard args.count == 5 else { exit(1) }
        do {
            if geteuid() == 0 && args[1] == "--install" {
                try privileged(args)
            } else if geteuid() != 0 && args[1] == "--authorize" {
                try authorize(args)
            } else { exit(1) }
        } catch {
            FileHandle.standardError.write(Data(error.localizedDescription.utf8))
            exit(1)
        }
    }
}
