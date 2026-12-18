import Carbon
import Combine
import Foundation

// C1: 输入法在系统里的状态。设置窗口据此决定显示什么：恢复中只显示进度，
// 只有确认超时或首次安装确实需要手动添加时，才出现「还差一步」引导。
enum InputSourceState: Equatable {
    case checking          // 首次安装：正在登记并尝试启用
    case recovering        // 升级后：正在恢复升级前的启用 / 选中状态
    case ready             // 已在系统「已启用」列表里
    case userDisabled      // 用户主动停用过（或升级前就是停用的）：保持原样，不催
    case needsManualSetup  // 需要用户到系统设置里手动添加一次
    case missingBundle     // 输入法本体不在 /Library/Input Methods
}

/// 安装器在升级时写下的一次性状态（~/Library/Application Support/YiQi/upgrade-state.json，10 分钟内有效）。
struct UpgradeState: Decodable {
    var transactionId: String?
    var uid: Int?
    var timestamp: Double
    var isUpgrade: Bool?
    var inputMethodReplaced: Bool
    var previousFingerprint: String?
    var newFingerprint: String?
    var preParentRegistered: Bool?
    var preParentEnabled: Bool?
    var preModeEnabled: Bool?
    var preSelectedSourceId: String?
    var querySucceeded: Bool?
    var result: String?
    var errorMessage: String?

    func summary(age: Double) -> String {
        func v<T>(_ x: T?) -> String { x.map { "\($0)" } ?? "nil" }
        let parts: [String] = [
            "tx=\(v(transactionId))", "uid=\(v(uid))", "age=\(Int(age))s", "isUpgrade=\(v(isUpgrade))",
            "replaced=\(inputMethodReplaced)", "prev=\(v(previousFingerprint))", "new=\(v(newFingerprint))",
            "preRegistered=\(v(preParentRegistered))", "preParent=\(v(preParentEnabled))", "preMode=\(v(preModeEnabled))",
            "preSelected=\(v(preSelectedSourceId))", "query=\(v(querySucceeded))", "result=\(v(result))",
            "error=\(v(errorMessage))",
        ]
        return parts.joined(separator: " ")
    }

    /// 升级前查询成功且父输入法与「简体」模式都未启用：用户主动停用，升级后保持停用。
    var userDisabledBefore: Bool {
        querySucceeded == true && preParentEnabled == false && preModeEnabled == false
    }
}

/// 输入法恢复过程的逐步日志：每次 TIS 调用的真实 OSStatus、目标 ID、能力标记与复核结果。
enum TISLog {
    static let file = Store.dir.appendingPathComponent("tis-recovery.log")
    private static let formatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    static func write(_ line: String) {
        let text = "\(formatter.string(from: Date())) [pid \(getpid())] \(line)\n"
        let fm = FileManager.default
        // 只留最近的内容：超过 512 KB 时丢掉前一半
        if let size = (try? fm.attributesOfItem(atPath: file.path))?[.size] as? Int, size > 512 * 1024,
           let old = try? Data(contentsOf: file) {
            try? old.suffix(size / 2).write(to: file, options: .atomic)
        }
        guard let data = text.data(using: .utf8) else { return }
        if let h = try? FileHandle(forWritingTo: file) {
            defer { try? h.close() }
            _ = try? h.seekToEnd()
            try? h.write(contentsOf: data)
        } else {
            fm.createFile(atPath: file.path, contents: data, attributes: [.posixPermissions: 0o600])
        }
    }
}

/// C1: 输入法恢复状态机。
/// - 升级且输入法本体没换：不做任何 TIS 写操作，不重新部署，不抢焦点。
/// - 升级换了本体、但升级前用户就停用了：保持停用，不催。
/// - 升级换了本体、升级前已启用：在主线程按 0 / 0.25 / 0.75 / 1.5 / 3 / 5 / 8 秒重试
///   「登记 → 启用父输入法与简体模式 → 复核已启用列表」，系统发来「已启用列表变化」时提前复核；
///   只有升级前选中的就是一炁、且期间用户没主动切走，才恢复选中。
/// - 首次安装：登记、尝试启用并切换过去；新版 macOS 不允许时转为手动添加引导。
final class InputSourceRecovery: ObservableObject {
    static let shared = InputSourceRecovery()

    @Published private(set) var state: InputSourceState = .checking
    /// 本次启动消费到的升级状态（已校验）；Rime 的部署标记迁移也据此判断输入法本体是否换过。
    private(set) var upgrade: UpgradeState?
    /// 升级恢复超时、需要用户处理时调用（打开设置窗口）。
    var onNeedsAttention: (() -> Void)?

    private static let upgradeFile = Store.dir.appendingPathComponent("upgrade-state.json")
    private static let onboardedFile = Store.dir.appendingPathComponent("input-source-onboarded")
    private static let upgradeOffsets: [TimeInterval] = [0, 0.25, 0.75, 1.5, 3, 5, 8]
    private static let installOffsets: [TimeInterval] = [0, 0.25, 0.75, 1.5]

    private var recovering = false
    private var isUpgradeRecovery = false
    private var session = 0
    private var wantSelect = false
    private var selectedAtStart: String?
    private var userSwitchedAway = false
    /// 手动添加后是否切换过去：首次安装是；升级恢复失败时，仅当升级前选中的就是一炁。
    private var selectOnManualAdd = true
    private var observing = false

    var isRecovering: Bool { recovering }

    private init() {}

    // MARK: - 启动

    /// 启动时调用一次。返回 true 表示这是一次已校验的升级启动：调用方不要因为输入法状态弹出设置窗口抢焦点。
    @discardableResult
    func start(firstLaunch: Bool) -> Bool {
        observe()
        upgrade = Self.consumeUpgradeState()
        guard Rime.squirrelInstalled else {
            TISLog.write("start: 输入法本体不存在 \(Rime.inputMethodApp)")
            state = .missingBundle
            return upgrade?.isUpgrade ?? false
        }
        if let u = upgrade, u.isUpgrade != false {
            if !u.inputMethodReplaced {
                TISLog.write("start: 升级未替换输入法本体，不做任何 TIS 写操作")
                settle()
            } else if u.userDisabledBefore {
                TISLog.write("start: 升级前父输入法与简体模式均未启用（用户主动停用），保持停用")
                markOnboarded()
                settle()
            } else {
                let pre = u.preSelectedSourceId ?? "nil"
                wantSelect = Self.isYiQi(u.preSelectedSourceId)
                TISLog.write("start: 升级替换了输入法本体，恢复启用；升级前选中 \(pre)，恢复选中=\(wantSelect)")
                begin(upgrade: true, select: wantSelect)
            }
            return true
        }
        if firstLaunch || upgrade?.isUpgrade == false {
            TISLog.write("start: 首次安装，登记并尝试启用、切换")
            begin(upgrade: false, select: true)
        } else {
            // 普通启动：只在系统还没登记时补登记，不替用户启用或切换
            if Rime.source(Rime.sourceID) == nil { Rime.register() }
            settle()
        }
        return false
    }

    /// 读出并立即删除升级状态文件（单次消费）；过期、属于其他用户或格式不对的都丢弃。
    private static func consumeUpgradeState() -> UpgradeState? {
        let fm = FileManager.default
        guard let data = try? Data(contentsOf: upgradeFile) else { return nil }
        do { try fm.removeItem(at: upgradeFile) } catch { TISLog.write("upgrade-state: 删除失败 \(error.localizedDescription)") }
        guard let s = try? JSONDecoder().decode(UpgradeState.self, from: data) else {
            TISLog.write("upgrade-state: 格式无法解析，已丢弃")
            return nil
        }
        let age = Date().timeIntervalSince1970 - s.timestamp
        let summary = s.summary(age: age)
        if let uid = s.uid, uid != Int(getuid()) {
            TISLog.write("upgrade-state: 属于 uid \(uid)（当前 \(getuid())），已丢弃 \(summary)")
            return nil
        }
        guard age <= 600, age >= -60 else {
            TISLog.write("upgrade-state: 已过期或时间异常，已丢弃 \(summary)")
            return nil
        }
        TISLog.write("upgrade-state: 已消费 \(summary)")
        return s
    }

    // MARK: - 重试序列

    private func begin(upgrade: Bool, select: Bool) {
        session += 1
        let current = session
        recovering = true
        isUpgradeRecovery = upgrade
        wantSelect = select
        selectedAtStart = Rime.currentSourceID()
        userSwitchedAway = false
        state = upgrade ? .recovering : .checking
        TISLog.write("begin: session=\(current) 当前选中 \(selectedAtStart ?? "nil")")
        let offsets = upgrade ? Self.upgradeOffsets : Self.installOffsets
        for (i, t) in offsets.enumerated() {
            DispatchQueue.main.asyncAfter(deadline: .now() + t) { [weak self] in
                guard let self, self.recovering, self.session == current else { return }
                self.attempt(i, last: i == offsets.count - 1, at: t)
            }
        }
    }

    private func attempt(_ i: Int, last: Bool, at t: TimeInterval) {
        TISLog.write("attempt \(i + 1) @\(t)s")
        // 每次重新查询，不沿用可能已失效的 TISInputSource 引用
        if Rime.source(Rime.parentID) == nil || Rime.source(Rime.sourceID) == nil {
            Rime.register()
        }
        let before = Rime.enabledIDs()
        for id in [Rime.parentID, Rime.sourceID] where before?.contains(id) != true {
            Rime.enable(id)
        }
        if verify(tag: "attempt \(i + 1)") {
            finish(success: true)
        } else if last {
            finish(success: false)
        }
    }

    /// 以系统「已启用」列表（TISCreateInputSourceList(nil, false)）为准复核，不单凭 noErr。
    @discardableResult
    private func verify(tag: String) -> Bool {
        guard let ids = Rime.enabledIDs() else {
            TISLog.write("\(tag) verify: 查询已启用列表失败")
            return false
        }
        let parent = ids.contains(Rime.parentID), mode = ids.contains(Rime.sourceID)
        TISLog.write("\(tag) verify: parentEnabled=\(parent) modeEnabled=\(mode)")
        return mode
    }

    private func finish(success: Bool) {
        let upgrade = isUpgradeRecovery
        recovering = false
        session += 1 // 取消尚未执行的重试
        if success {
            markOnboarded()
            restoreSelectionIfAllowed()
            state = .ready
            TISLog.write("finish: 已启用")
            Rime.checkDeployment()
        } else {
            selectOnManualAdd = upgrade ? wantSelect : true
            state = .needsManualSetup
            TISLog.write("finish: 超时仍未启用，转为手动添加引导（upgrade=\(upgrade)）")
            if upgrade { onNeedsAttention?() }
        }
    }

    private func restoreSelectionIfAllowed() {
        guard wantSelect else { return }
        guard !userSwitchedAway else {
            TISLog.write("select: 期间用户主动切到其他输入法，不恢复选中")
            return
        }
        let cur = Rime.currentSourceID()
        guard cur != Rime.sourceID else {
            TISLog.write("select: 已是一炁，无需切换")
            return
        }
        Rime.select(Rime.sourceID)
    }

    // MARK: - 系统通知与轮询

    private func observe() {
        guard !observing else { return }
        observing = true
        let center = DistributedNotificationCenter.default()
        center.addObserver(forName: Notification.Name(kTISNotifyEnabledKeyboardInputSourcesChanged as String),
                           object: nil, queue: .main) { [weak self] _ in
            guard let self, self.recovering else { return }
            TISLog.write("notify: 已启用输入法列表变化")
            if self.verify(tag: "notify") { self.finish(success: true) }
        }
        center.addObserver(forName: Notification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String),
                           object: nil, queue: .main) { [weak self] _ in
            guard let self, self.recovering else { return }
            let cur = Rime.currentSourceID()
            if let cur, !Self.isYiQi(cur), cur != self.selectedAtStart {
                self.userSwitchedAway = true
                TISLog.write("notify: 用户切换到 \(cur)，之后不再恢复选中")
            }
        }
    }

    /// 设置窗口每秒调用：只读查询，按状态迁移；恢复进行中不插手。
    func poll() {
        guard !recovering else { return }
        if state == .missingBundle {
            if Rime.squirrelInstalled { settle() }
            return
        }
        guard Rime.squirrelInstalled else {
            state = .missingBundle
            return
        }
        let on = Rime.inputSourceEnabled
        switch (state, on) {
        case (.ready, false):
            TISLog.write("poll: 一炁已从已启用列表移除（用户停用），保持停用")
            state = .userDisabled
        case (.needsManualSetup, true):
            // 首次安装 / 恢复失败后用户刚在系统设置里手动添加
            TISLog.write("poll: 用户已手动添加，切换=\(selectOnManualAdd)")
            markOnboarded()
            state = .ready
            if selectOnManualAdd, Rime.currentSourceID() != Rime.sourceID { Rime.select(Rime.sourceID) }
            Rime.checkDeployment()
        case (.userDisabled, true), (.checking, true), (.recovering, true):
            // 用户自己重新启用：只更新状态，不切换、不抢焦点
            TISLog.write("poll: 已启用（未切换）")
            markOnboarded()
            state = .ready
            Rime.checkDeployment()
        default:
            break
        }
    }

    /// 只读地确定当前状态，不做任何 TIS 写操作。
    private func settle() {
        if Rime.inputSourceEnabled {
            markOnboarded()
            state = .ready
        } else if upgrade?.userDisabledBefore == true
                    || FileManager.default.fileExists(atPath: Self.onboardedFile.path) {
            state = .userDisabled
        } else {
            selectOnManualAdd = true
            state = .needsManualSetup
        }
        TISLog.write("settle: \(state)")
    }

    private func markOnboarded() {
        let f = Self.onboardedFile
        if !FileManager.default.fileExists(atPath: f.path) { FileManager.default.createFile(atPath: f.path, contents: nil) }
    }

    static func isYiQi(_ id: String?) -> Bool {
        guard let id else { return false }
        return id == Rime.parentID || id.hasPrefix(Rime.parentID + ".")
    }
}
