import Foundation
import Carbon

private struct UpgradeState: Codable {
    var transactionId: String
    var uid = getuid()
    var timestamp = Date().timeIntervalSince1970
    var isUpgrade = false
    var inputMethodReplaced = false
    var previousFingerprint: String?
    var newFingerprint = ""
    var preParentRegistered = false
    var preParentEnabled = false
    var preModeEnabled = false
    var preSelectedSourceId: String?
    var querySucceeded = false
    var result = "pending"
    var errorMessage: String?
}

@main
enum TISHelper {
    static let parent = "im.yiqi.inputmethod.YiQi"
    static let app = "/Library/Input Methods/YiQiInput.app"
    static let fm = FileManager.default

    static func id(_ source: TISInputSource) -> String? {
        guard let value = TISGetInputSourceProperty(source, kTISPropertyInputSourceID) else { return nil }
        return Unmanaged<CFString>.fromOpaque(value).takeUnretainedValue() as String
    }

    private static func snapshot(_ transaction: String) -> UpgradeState {
        var state = UpgradeState(transactionId: transaction)
        state.isUpgrade = fm.fileExists(atPath: app) || fm.fileExists(atPath: "/Applications/YiQi.app")
        if let data = fm.contents(atPath: app + "/Contents/Info.plist"),
           let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] {
            state.previousFingerprint = info["YiQiInputFingerprint"] as? String
        }
        guard let all = TISCreateInputSourceList(nil, true)?.takeRetainedValue() as? [TISInputSource],
              let enabled = TISCreateInputSourceList(nil, false)?.takeRetainedValue() as? [TISInputSource],
              let selected = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
              let current = id(selected) else { return state }
        state.preParentRegistered = all.contains { id($0) == parent }
        state.preParentEnabled = enabled.contains { id($0) == parent }
        state.preModeEnabled = enabled.contains { id($0) == parent + ".Hans" }
        state.preSelectedSourceId = current
        state.querySucceeded = true
        return state
    }

    private static func write(_ state: UpgradeState, to url: URL) throws {
        let temp = url.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        let fd = open(temp.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? fm.removeItem(at: temp) }
        try file.write(contentsOf: JSONEncoder().encode(state))
        try file.close()
        guard rename(temp.path, url.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
    }

    static func main() throws {
        let args = CommandLine.arguments
        guard getuid() != 0, geteuid() == getuid(), args.count >= 3,
              UUID(uuidString: args[2]) != nil else { exit(1) }
        umask(0o077)
        let dir = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/YiQi")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let temp = dir.appendingPathComponent(".upgrade-snapshot.json")
        if args[1] == "snapshot" {
            try write(snapshot(args[2]), to: temp)
            return
        }
        guard args[1] == "finalize", args.count == 5 else { exit(1) }
        var state = UpgradeState(transactionId: args[2])
        if let data = try? Data(contentsOf: temp),
           let saved = try? JSONDecoder().decode(UpgradeState.self, from: data),
           saved.uid == getuid(), saved.transactionId == args[2] {
            state = saved
        }
        state.inputMethodReplaced = args[3] == "replaced"
        state.newFingerprint = args[4]
        state.result = "succeeded"
        let output = dir.appendingPathComponent("upgrade-state.json")
        try write(state, to: output)
        try? fm.removeItem(at: temp)

        let agents = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents")
        try fm.createDirectory(at: agents, withIntermediateDirectories: true)
        let plist: [String: Any] = [
            "Label": "im.yiqi.app", "RunAtLoad": true, "LimitLoadToSessionType": "Aqua",
            "ProgramArguments": ["/Applications/YiQi.app/Contents/MacOS/YiQi", "--background"]
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try data.write(to: agents.appendingPathComponent("im.yiqi.app.plist"), options: .atomic)
    }
}
