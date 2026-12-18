import Foundation
import MachO

@main
enum InputMethodInstaller {
    static let fm = FileManager.default
    static let parent = "/Library/Input Methods"
    static let staging = "/Library/Application Support/YiQi"
    static let staged = staging + "/YiQiInput.app"
    static let target = parent + "/YiQiInput.app"
    static let identifier = "im.yiqi.inputmethod.YiQi"
    enum Failure: Error { case unsafePath, invalidBundle, exchange, rollback }

    // Only trusted directories may participate in a path-based rename or removal.
    static func exists(_ path: String) throws -> Bool {
        var st = stat()
        if lstat(path, &st) != 0 {
            if errno == ENOENT { return false }
            throw Failure.unsafePath
        }
        guard st.st_mode & S_IFMT == S_IFDIR, st.st_uid == 0, st.st_mode & 0o022 == 0 else {
            throw Failure.unsafePath
        }
        return true
    }

    static func info(_ path: String) throws -> [String: Any] {
        let fd = open(path + "/Contents/Info.plist", O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK)
        guard fd >= 0 else { throw Failure.invalidBundle }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard let data = try file.read(upToCount: 1 << 20),
              let dict = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              dict["CFBundleIdentifier"] as? String == identifier,
              dict["CFBundleExecutable"] as? String == "YiQiInput" else { throw Failure.invalidBundle }
        return dict
    }

    static func validate(_ path: String) throws -> String {
        guard try exists(path) else { throw Failure.invalidBundle }
        for subpath in try fm.subpathsOfDirectory(atPath: path) {
            var st = stat()
            guard lstat(path + "/" + subpath, &st) == 0, st.st_uid == 0,
                  st.st_mode & 0o022 == 0, [S_IFDIR, S_IFREG].contains(st.st_mode & S_IFMT)
            else { throw Failure.unsafePath }
        }
        let dict = try info(path)
        guard let hash = dict["YiQiInputFingerprint"] as? String,
              hash.range(of: #"\A[a-f0-9]{64}\z"#, options: .regularExpression) != nil else {
            throw Failure.invalidBundle
        }
        let fd = open(path + "/Contents/MacOS/YiQiInput", O_RDONLY | O_NOFOLLOW_ANY)
        guard fd >= 0 else { throw Failure.invalidBundle }
        defer { close(fd) }
        var header = mach_header_64()
        let count = MemoryLayout<mach_header_64>.size
        guard read(fd, &header, count) == count, header.magic == MH_MAGIC_64,
              header.cputype == CPU_TYPE_ARM64, header.filetype == MH_EXECUTE else { throw Failure.invalidBundle }

        let check = Process()
        check.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        var args = ["--verify", "--strict", "--deep"]
        #if !ADHOC
        args += ["-R", #"=anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = "P2D24C8SS5""#]
        #endif
        check.arguments = args + [path]
        try check.run()
        check.waitUntilExit()
        guard check.terminationStatus == 0 else { throw Failure.invalidBundle }
        return hash
    }

    static func install(_ hash: String, upgrading: Bool) throws -> Bool {
        if upgrading && (try? validate(target)) == hash { return false }
        let work = parent + "/.yiqi-" + UUID().uuidString
        guard mkdir(work, 0o700) == 0 else { throw Failure.unsafePath }
        var preserveBackup = false
        defer { if !preserveBackup { try? fm.removeItem(atPath: work) } }
        let candidate = work + "/YiQiInput.app"
        try fm.copyItem(atPath: staged, toPath: candidate)
        guard try validate(candidate) == hash else { throw Failure.invalidBundle }
        let flag = UInt32(upgrading ? RENAME_SWAP : RENAME_EXCL)
        guard renameatx_np(AT_FDCWD, candidate, AT_FDCWD, target, flag) == 0 else { throw Failure.exchange }
        guard (try? validate(target)) == hash else {
            guard renameatx_np(AT_FDCWD, target, AT_FDCWD, candidate, flag) == 0 else {
                preserveBackup = true
                throw Failure.rollback
            }
            throw Failure.invalidBundle
        }
        return true
    }

    static func run() throws {
        guard geteuid() == 0, CommandLine.arguments.count == 3, CommandLine.arguments[2] == "/",
              try exists("/Library"), try exists("/Library/Application Support"), try exists(parent)
        else { throw Failure.unsafePath }
        _ = try exists(staging)
        let upgrading = try exists(target)
        if CommandLine.arguments[1] == "prepare" {
            if try exists(staged) {
                _ = try info(staged)
                try fm.removeItem(atPath: staged)
            }
            return
        }
        guard CommandLine.arguments[1] == "install" else { throw Failure.unsafePath }
        let hash = try validate(staged)
        let replaced = try install(hash, upgrading: upgrading)
        try? fm.removeItem(atPath: staged)
        let legacy = parent + "/YiQiInput.localized"
        if replaced, (try? exists(legacy)) == true, (try? info(legacy)) != nil {
            try? fm.removeItem(atPath: legacy)
        }
        print(replaced ? "replaced" : "unchanged", hash)
    }

    static func main() {
        do { try run() } catch {
            FileHandle.standardError.write(Data("YiQi input installation failed: \(error)\n".utf8))
            exit(1)
        }
    }
}
