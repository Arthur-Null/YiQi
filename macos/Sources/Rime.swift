import AppKit
import Carbon
import CryptoKit
import Foundation

enum Scheme: String, CaseIterable {
    case flypy = "rime_frost_double_pinyin_flypy"
    case quanpin = "rime_frost"

    var title: String { self == .flypy ? "小鹤双拼" : "全拼" }
    var short: String { self == .flypy ? "鹤" : "全" }
}

enum Rime {
    static let userDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Rime")
    static let inputMethodApp = "/Library/Input Methods/YiQiInput.app"
    static let squirrel = inputMethodApp + "/Contents/MacOS/YiQiInput"
    static let sharedDir = URL(fileURLWithPath: inputMethodApp + "/Contents/SharedSupport")
    static let parentID = "im.yiqi.inputmethod.YiQi"
    static let sourceID = "im.yiqi.inputmethod.YiQi.Hans"
    private static let stateFile = userDir.appendingPathComponent("qi_schema.txt")

    // C2: 读写当前输入方式（与输入法内的 qi_switch.lua 共用 qi_schema.txt）。
    static var scheme: Scheme {
        guard let s = try? String(contentsOf: stateFile, encoding: .utf8),
              let id = s.split(separator: " ").first, let sc = Scheme(rawValue: String(id))
        else { return .flypy }
        return sc
    }

    static func request(_ s: Scheme) {
        let seq = "ui-\(Int(Date().timeIntervalSince1970 * 1000))"
        try? "\(s.rawValue) \(seq)\n".write(to: stateFile, atomically: true, encoding: .utf8)
    }

    private static func sha(_ url: URL) -> String? {
        guard let d = try? Data(contentsOf: url) else { return nil }
        return SHA256.hash(data: d).map { String(format: "%02x", $0) }.joined()
    }

    // C2: 旧版把词库与配置复制进了用户目录，现在它们随输入法本体提供；
    // 删除用户目录里这些旧副本（用户改过的保留），之后重新部署。每份输入法数据（指纹）只做一次。
    static func cleanUpLegacyData() {
        let fp = dataFingerprint
        migrateLegacyMarkers(fp)
        let marker = Store.dir.appendingPathComponent("rime-cleaned-\(fp)")
        if !FileManager.default.fileExists(atPath: marker.path) {
            cleanUp(userDir: userDir, shared: sharedDir)
            ensureUserCopies()
            FileManager.default.createFile(atPath: marker.path, contents: nil)
        }
        checkDeployment()
        // F21：伴侣启动时在后台探测本机缺字形，供候选过滤（缓存命中则直接跳过）
        GlyphProbe.start()
    }

    // 部署标记绑定输入法本体里的数据指纹（YiQiDataFingerprint），而不是伴侣自己的版本号：
    // 只更新伴侣、输入法没换时，标记仍然有效，不会无意义地重新部署。
    private static let fingerprintPrefixes = ["fp-", "im-", "mt-"]

    static var dataFingerprint: String {
        let plist = URL(fileURLWithPath: inputMethodApp + "/Contents/Info.plist")
        let info = NSDictionary(contentsOf: plist) as? [String: Any]
        if let fp = info?["YiQiDataFingerprint"] as? String, !fp.isEmpty { return "fp-" + safeName(fp) }
        if let v = info?["CFBundleShortVersionString"] as? String, !v.isEmpty {
            return "im-" + safeName(v + "-" + (info?["CFBundleVersion"] as? String ?? ""))
        }
        if let m = (try? FileManager.default.attributesOfItem(atPath: plist.path))?[.modificationDate] as? Date {
            return "mt-\(Int(m.timeIntervalSince1970))"
        }
        return "mt-0"
    }

    private static func safeName(_ s: String) -> String {
        let ok = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
        let cleaned = String(s.map { ok.contains($0) ? $0 : "_" })
        if cleaned.count <= 80 { return cleaned }
        return SHA256.hash(data: Data(s.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static var deployed: URL { Store.dir.appendingPathComponent("rime-deployed-\(dataFingerprint)") }
    private static var request: URL { Store.dir.appendingPathComponent("rime-request-\(dataFingerprint)") }
    private static var lastRequest = Date.distantPast

    /// 首次升级到按指纹记标记的版本：如果旧版按伴侣版本号记下的部署成功标记还在，
    /// 且输入法本体没有换过，就承接下来，避免一次无意义的重新部署。
    private static func migrateLegacyMarkers(_ fp: String) {
        let fm = FileManager.default
        let newDeployed = Store.dir.appendingPathComponent("rime-deployed-\(fp)")
        guard !fm.fileExists(atPath: newDeployed.path) else { return }
        let names = (try? fm.contentsOfDirectory(atPath: Store.dir.path)) ?? []
        func legacy(_ prefix: String) -> [URL] {
            names.filter { n in
                guard n.hasPrefix(prefix) else { return false }
                let rest = n.dropFirst(prefix.count)
                return !fingerprintPrefixes.contains { rest.hasPrefix($0) }
            }
            .map { Store.dir.appendingPathComponent($0) }
            .sorted { modified($0) > modified($1) }
        }
        guard let old = legacy("rime-deployed-").first else { return }
        let unchanged: Bool
        if let u = InputSourceRecovery.shared.upgrade {
            unchanged = !u.inputMethodReplaced
        } else {
            // 没有安装器留下的升级状态时，以旧标记是否晚于当前输入法本体落盘来判断
            unchanged = modified(old) >= inputMethodInstalled
        }
        guard unchanged else {
            TISLog.write("deploy-marker: 输入法本体已更换，不承接旧标记 \(old.lastPathComponent)")
            return
        }
        do {
            try fm.copyItem(at: old, to: newDeployed)
            TISLog.write("deploy-marker: 承接 \(old.lastPathComponent) → \(newDeployed.lastPathComponent)")
        } catch {
            TISLog.write("deploy-marker: 承接失败 \(error.localizedDescription)")
            return
        }
        let newCleaned = Store.dir.appendingPathComponent("rime-cleaned-\(fp)")
        if !legacy("rime-cleaned-").isEmpty, !fm.fileExists(atPath: newCleaned.path) {
            fm.createFile(atPath: newCleaned.path, contents: nil)
        }
    }

    private static func modified(_ u: URL) -> Date {
        (try? FileManager.default.attributesOfItem(atPath: u.path))?[.modificationDate] as? Date ?? .distantPast
    }

    /// 输入法本体最近一次落盘的时间（取包目录与 Info.plist 的创建 / 修改时间中最晚的）。
    private static var inputMethodInstalled: Date {
        [inputMethodApp, inputMethodApp + "/Contents/Info.plist"].flatMap { path -> [Date] in
            let a = (try? FileManager.default.attributesOfItem(atPath: path)) ?? [:]
            return [a[.creationDate] as? Date, a[.modificationDate] as? Date].compactMap { $0 }
        }.max() ?? .distantFuture
    }

    static func checkDeployment() {
        // 恢复输入法期间不启动部署，免得和系统重新登记输入法抢在一起
        guard !InputSourceRecovery.shared.isRecovering else { return }
        guard !FileManager.default.fileExists(atPath: deployed.path) else { return }
        if let generation = try? String(contentsOf: request, encoding: .utf8),
           let record = MaintenanceRecord.read("deploy", in: userDir, generation: generation), record.result {
            try? Data(generation.utf8).write(to: deployed, options: .atomic)
            return
        }
        if Date().timeIntervalSince(lastRequest) >= 120 && inputSourceEnabled { deploy() }
    }

    // C1: 输入法附带的脚本插件只在用户目录里找这些数据文件（农历），补一份过去
    static func ensureUserCopies() {
        for rel in ["lua/lunar.db"] {
            let dst = userDir.appendingPathComponent(rel)
            if FileManager.default.fileExists(atPath: dst.path) { continue }
            try? FileManager.default.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? FileManager.default.copyItem(at: sharedDir.appendingPathComponent(rel), to: dst)
        }
    }

    @discardableResult
    static func cleanUp(userDir: URL, shared: URL) -> Bool {
        let fm = FileManager.default
        let manifestFile = userDir.appendingPathComponent("qi_installed.json")
        let manifest = (try? Data(contentsOf: manifestFile)).flatMap { try? JSONDecoder().decode([String: String].self, from: $0) }
        var removed = false
        for name in ["default.custom.yaml", "rime_frost_double_pinyin_flypy.custom.yaml", "rime_frost.custom.yaml"] {
            let u = userDir.appendingPathComponent(name)
            if let t = try? String(contentsOf: u, encoding: .utf8), t.hasPrefix("# C2:") { try? fm.removeItem(at: u); removed = true }
        }
        let base = shared.resolvingSymlinksInPath().path
        if let e = fm.enumerator(at: shared, includingPropertiesForKeys: [.isDirectoryKey]) {
            for case let src as URL in e where (try? src.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory != true {
                let rel = String(src.resolvingSymlinksInPath().path.dropFirst(base.count + 1))
                if rel.hasPrefix("build/") { continue }
                let dst = userDir.appendingPathComponent(rel)
                guard let cur = sha(dst) else { continue }
                if let manifest, let old = manifest[rel], cur != old { continue }
                try? fm.removeItem(at: dst)
                removed = true
            }
        }
        for name in ["qi_installed.json", "qi_data_version.txt"] { try? fm.removeItem(at: userDir.appendingPathComponent(name)) }
        return removed
    }

    static func deploy() {
        guard FileManager.default.isExecutableFile(atPath: squirrel) else { return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: squirrel)
        let generation = UUID().uuidString
        lastRequest = Date()
        do {
            try Data(generation.utf8).write(to: request, options: .atomic)
            try? FileManager.default.removeItem(at: deployed)
        } catch { return }
        p.arguments = ["--reload", generation]
        try? p.run()
        // F21：输入法数据（探测清单）可能随部署更换，重新核对缺字缓存
        GlyphProbe.start()
    }

    static var squirrelInstalled: Bool { FileManager.default.isExecutableFile(atPath: squirrel) }

    // C1: 注册 / 启用 / 选中分开调用，每一步都把真实 OSStatus、目标 ID 和能力标记写进 tis-recovery.log。
    // 每次都重新查询 TISInputSource，不缓存可能已失效的引用。
    static func source(_ id: String) -> TISInputSource? {
        let filter = [kTISPropertyInputSourceID as String: id] as CFDictionary
        return (TISCreateInputSourceList(filter, true)?.takeRetainedValue() as? [TISInputSource])?.first
    }

    private static func id(of s: TISInputSource) -> String? {
        guard let p = TISGetInputSourceProperty(s, kTISPropertyInputSourceID) else { return nil }
        return Unmanaged<CFString>.fromOpaque(p).takeUnretainedValue() as String
    }

    private static func flag(_ s: TISInputSource, _ key: CFString) -> String {
        guard let p = TISGetInputSourceProperty(s, key) else { return "?" }
        return CFBooleanGetValue(Unmanaged<CFBoolean>.fromOpaque(p).takeUnretainedValue()) ? "1" : "0"
    }

    private static func capabilities(_ s: TISInputSource) -> String {
        let parts = [
            "enableCapable=" + flag(s, kTISPropertyInputSourceIsEnableCapable),
            "selectCapable=" + flag(s, kTISPropertyInputSourceIsSelectCapable),
            "enabled=" + flag(s, kTISPropertyInputSourceIsEnabled),
            "selected=" + flag(s, kTISPropertyInputSourceIsSelected),
        ]
        return parts.joined(separator: " ")
    }

    /// 系统「已启用」列表里的输入源 ID；查询失败返回 nil。
    static func enabledIDs() -> Set<String>? {
        guard let list = TISCreateInputSourceList(nil, false)?.takeRetainedValue() as? [TISInputSource] else { return nil }
        return Set(list.compactMap(id(of:)))
    }

    // C1: 以系统的「已启用」列表为准；输入模式自身的启用属性在未添加时也可能显示为真
    static var inputSourceEnabled: Bool { enabledIDs()?.contains(sourceID) ?? false }

    static func currentSourceID() -> String? {
        guard let s = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue() else { return nil }
        return id(of: s)
    }

    @discardableResult
    static func register() -> OSStatus {
        let status = TISRegisterInputSource(URL(fileURLWithPath: inputMethodApp) as CFURL)
        let parent = source(parentID) != nil, mode = source(sourceID) != nil
        TISLog.write("register \(inputMethodApp): OSStatus=\(status) parentFound=\(parent) modeFound=\(mode)")
        return status
    }

    @discardableResult
    static func enable(_ target: String) -> OSStatus? {
        guard let s = source(target) else {
            TISLog.write("enable \(target): 未找到输入源")
            return nil
        }
        let before = capabilities(s)
        let status = TISEnableInputSource(s)
        let after = source(target).map(capabilities) ?? "未找到"
        TISLog.write("enable \(target): OSStatus=\(status) before{\(before)} after{\(after)}")
        return status
    }

    @discardableResult
    static func select(_ target: String) -> OSStatus? {
        guard let s = source(target) else {
            TISLog.write("select \(target): 未找到输入源")
            return nil
        }
        let status = TISSelectInputSource(s)
        TISLog.write("select \(target): OSStatus=\(status) \(capabilities(s)) current=\(currentSourceID() ?? "nil")")
        return status
    }

    static func openInputSourceSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension")!)
    }

    // C2: 切换快捷键由用户设置，保存为 Rime 按键写法（空格分隔的多种写法），qi_switch.lua 读取。
    private static let hotkeyFile = userDir.appendingPathComponent("qi_hotkey.txt")
    static let defaultHotkey = Hotkey(rime: ["Control+Shift+1", "Control+Shift+exclam"], label: "Ctrl + Shift + 1")

    static var hotkey: Hotkey {
        guard let s = try? String(contentsOf: hotkeyFile, encoding: .utf8) else { return defaultHotkey }
        let lines = s.split(separator: "\n", maxSplits: 1).map(String.init)
        guard lines.count == 2 else { return defaultHotkey }
        return Hotkey(rime: lines[1].split(separator: " ").map(String.init), label: lines[0])
    }

    static func setHotkey(_ h: Hotkey) {
        try? FileManager.default.createDirectory(at: userDir, withIntermediateDirectories: true)
        try? "\(h.label)\n\(h.rime.joined(separator: " "))\n".write(to: hotkeyFile, atomically: true, encoding: .utf8)
    }
}

struct Hotkey: Equatable {
    var rime: [String]
    var label: String

    private static let names: [UInt16: (String, String?)] = [
        0: ("a", nil), 1: ("s", nil), 2: ("d", nil), 3: ("f", nil), 4: ("h", nil), 5: ("g", nil), 6: ("z", nil),
        7: ("x", nil), 8: ("c", nil), 9: ("v", nil), 11: ("b", nil), 12: ("q", nil), 13: ("w", nil), 14: ("e", nil),
        15: ("r", nil), 16: ("y", nil), 17: ("t", nil), 31: ("o", nil), 32: ("u", nil), 34: ("i", nil), 35: ("p", nil),
        37: ("l", nil), 38: ("j", nil), 40: ("k", nil), 45: ("n", nil), 46: ("m", nil),
        18: ("1", "exclam"), 19: ("2", "at"), 20: ("3", "numbersign"), 21: ("4", "dollar"), 23: ("5", "percent"),
        22: ("6", "asciicircum"), 26: ("7", "ampersand"), 28: ("8", "asterisk"), 25: ("9", "parenleft"),
        29: ("0", "parenright"), 27: ("minus", "underscore"), 24: ("equal", "plus"), 33: ("bracketleft", "braceleft"),
        30: ("bracketright", "braceright"), 42: ("backslash", "bar"), 41: ("semicolon", "colon"),
        39: ("apostrophe", "quotedbl"), 43: ("comma", "less"), 47: ("period", "greater"), 44: ("slash", "question"),
        50: ("grave", "asciitilde"), 49: ("space", nil), 48: ("Tab", nil),
        122: ("F1", nil), 120: ("F2", nil), 99: ("F3", nil), 118: ("F4", nil), 96: ("F5", nil), 97: ("F6", nil),
        98: ("F7", nil), 100: ("F8", nil), 101: ("F9", nil), 109: ("F10", nil), 103: ("F11", nil), 111: ("F12", nil),
    ]

    // C2: 由按下的组合键生成快捷键；必须带 Ctrl 或 Option（功能键 F1–F12 除外），以免和打字冲突。
    init?(event: NSEvent) {
        guard let (base, shifted) = Hotkey.names[event.keyCode] else { return nil }
        let f = event.modifierFlags
        let isF = base.hasPrefix("F") && base.count > 1
        guard f.contains(.control) || f.contains(.option) || isF else { return nil }
        var mods: [String] = []
        var label: [String] = []
        if f.contains(.control) { mods.append("Control"); label.append("Ctrl") }
        if f.contains(.option) { mods.append("Alt"); label.append("Option") }
        if f.contains(.shift) { mods.append("Shift"); label.append("Shift") }
        let symbols = ["minus": "-", "equal": "=", "bracketleft": "[", "bracketright": "]", "backslash": "\\",
                       "semicolon": ";", "apostrophe": "'", "comma": ",", "period": ".", "slash": "/", "grave": "`",
                       "space": "Space"]
        label.append(base.count == 1 ? base.uppercased() : (symbols[base] ?? base))
        var rime = [(mods + [base]).joined(separator: "+")]
        if f.contains(.shift), let sh = shifted { rime.append((mods + [sh]).joined(separator: "+")) }
        self.rime = rime
        self.label = label.joined(separator: " + ")
    }

    init(rime: [String], label: String) {
        self.rime = rime
        self.label = label
    }
}
