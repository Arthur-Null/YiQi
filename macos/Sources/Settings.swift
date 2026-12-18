import AppKit
import Combine
import SwiftUI
import YiQiCore

final class Model: ObservableObject {
    enum Page { case home, airdrop }
    @Published var page: Page = .home
    @Published var scheme: Scheme = Rime.scheme
    @Published var status: SyncStatus = .unpaired
    @Published var pairCode: String? = Store.pairCode
    @Published var message: String?
    @Published var codeInput = ""
    @Published var serverInput = ""
    @Published var busy = false
    @Published var inviteCode: String?
    @Published var inviteDeadline = Date()
    @Published var hotkey: Hotkey = Rime.hotkey
    @Published var recording = false
    // C1: 输入法状态由 InputSourceRecovery 维护（恢复中 / 已就绪 / 用户停用 / 需手动添加 / 本体缺失）
    @Published var inputSource: InputSourceState = InputSourceRecovery.shared.state
    @Published var update: QiReleaseChecker.Release?
    @Published var updateMessage: String?
    @Published var installPhase: UpdateInstallPhase = .idle
    @Published var betaUpdates = Store.betaUpdates {
        didSet { Store.betaUpdates = betaUpdates; checkUpdate(manual: true) }
    }
    let sync = ClipboardSync()
    // 隔空传送：常驻进程持有，关掉设置窗口照常后台收发
    let air = AirDrop()
    private var monitor: Any?
    private var bag: Set<AnyCancellable> = []
    static let appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"

    /// 下载、校验、授权、安装进行中：禁止重复点击。
    var installing: Bool {
        switch installPhase {
        case .downloading, .verifying, .authorizing, .installing: return true
        case .idle, .failed: return false
        }
    }

    init() {
        sync.dict = DictSync()
        InputSourceRecovery.shared.$state.removeDuplicates().sink { [weak self] s in self?.inputSource = s }.store(in: &bag)
        Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { _ in Rime.checkDeployment() }
        sync.onStatus = { [weak self] s in
            self?.status = s
            self?.air.connectionChanged(s)
        }
        sync.onAirDropProbe = { [weak self] r in self?.air.probed(r) }
        sync.onAirDropEvent = { [weak self] e in self?.air.event(e) }
        air.configure(pairCode.flatMap(QiKey.init(pairCode:)))
        checkUpdate()
        Timer.scheduledTimer(withTimeInterval: 6 * 3600, repeats: true) { [weak self] _ in self?.checkUpdate() }
        sync.configure(pairCode.flatMap(QiKey.init(pairCode:)))
        Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self else { return }
            let s = Rime.scheme
            if self.scheme != s { self.scheme = s }
            // C1: 只读轮询；首次安装用户刚手动添加才切换过去，升级恢复与用户自己重新启用都不抢当前输入法
            InputSourceRecovery.shared.poll()
        }
    }

    var serverHost: String? { pairCode.flatMap(QiKey.init(pairCode:))?.server.host }

    func checkUpdate(manual: Bool = false) {
        guard !installing else { return } // 安装进行中不换掉正在装的版本
        if manual { updateMessage = "正在检查…" }
        Updater.check(includeBeta: Store.betaUpdates) { [weak self] r in
            DispatchQueue.main.async {
                guard let self, !self.installing else { return }
                if self.update != r { self.installPhase = .idle }
                self.update = r
                if manual || self.updateMessage == "正在检查…" {
                    self.updateMessage = r != nil ? nil : "已是最新版本"
                }
                // C2: 告诉输入法下拉菜单是否显示「有新版本」
                let flag = Store.dir.appendingPathComponent("update-available.txt")
                if let r { try? r.version.write(to: flag, atomically: true, encoding: .utf8) } else { try? FileManager.default.removeItem(at: flag) }
            }
        }
    }

    /// 一键更新：下载 → 校验签名 → 系统授权 → 安装并自动重启，各阶段由 Updater 回报。
    func installUpdate() {
        guard let r = update, !installing else { return }
        installPhase = .downloading(0)
        Updater.install(r) { [weak self] phase in
            DispatchQueue.main.async { self?.installPhase = phase }
        }
    }

    func openUpdatePage() {
        guard let r = update else { return }
        Updater.openInBrowser(r)
    }

    func choose(_ s: Scheme) {
        Rime.request(s)
        scheme = s
    }

    private func save(_ k: QiKey) {
        Store.pairCode = k.pairCode
        pairCode = Store.pairCode
        codeInput = ""
        message = nil
        busy = false
        air.configure(k)
        sync.configure(k)
    }

    private func finish(_ r: Result<QiKey, Pairing.Failure>) {
        busy = false
        switch r {
        case .success(let k): save(k)
        case .failure(let e): message = e.message
        }
    }

    // C5, C7: 新设备凭已同步设备给出的临时密码加入
    func join() {
        busy = true
        message = "正在加入…"
        Pairing.join(server: serverInput, code: codeInput) { self.finish($0) }
    }

    // C5, C7: 第一台设备凭服务器给出的临时密码注册同步组
    func register() {
        busy = true
        message = "正在注册…"
        Pairing.register(server: serverInput, code: codeInput) { self.finish($0) }
    }

    func startInvite() {
        guard let code = sync.startInvite() else { message = "需要先连上服务器才能添加设备。"; return }
        inviteCode = code
        inviteDeadline = Date().addingTimeInterval(300)
        message = nil
    }

    func stopInvite() {
        sync.stopInvite()
        inviteCode = nil
    }

    func leave() {
        let a = NSAlert()
        a.messageText = "让这台电脑退出同步组？"
        a.informativeText = "之后需要在其他已同步的设备上点「添加设备」才能重新加入。"
        a.addButton(withTitle: "退出")
        a.addButton(withTitle: "取消")
        guard a.runModal() == .alertFirstButtonReturn else { return }
        stopInvite()
        Store.pairCode = nil
        pairCode = nil
        air.configure(nil)
        sync.configure(nil)
    }

    // C2: 录制新的切换快捷键；Esc 取消
    func recordHotkey() {
        recording = true
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            guard let self else { return e }
            if e.keyCode == 53 { self.stopRecording(); return nil }
            if let h = Hotkey(event: e) {
                Rime.setHotkey(h)
                self.hotkey = h
                self.stopRecording()
            } else {
                NSSound.beep()
            }
            return nil
        }
    }

    func stopRecording() {
        recording = false
        if let m = monitor { NSEvent.removeMonitor(m) }
        monitor = nil
    }

    /// 打开隔空传送页：已连上就立即对账；还没探测过能力就补探一次。
    func openAirDropPage() {
        if air.phase == .ok { air.refresh() } else if pairCode != nil, status == .connected { air.retry(sync) }
    }

    /// 「关联我的其他设备 → 去关联」：复用 6 位临时密码流程；未入组时回到设置页填写服务器地址。
    func linkOtherDevice() {
        page = .home
        if pairCode != nil, inviteCode == nil { startInvite() }
    }

    func resetHotkey() {
        Rime.setHotkey(Rime.defaultHotkey)
        hotkey = Rime.defaultHotkey
    }
}

// C6: 设置窗配色、圆角与状态圆点取自 design/tokens.json（settingsApp / status），自动跟随系统深浅色。
enum QiColor {
    private static func token(_ light: UInt32, _ dark: UInt32) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let hex = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                           blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
        })
    }

    static let canvas = token(0xF2F3F7, 0x121214)
    static let card = token(0xFFFFFF, 0x1E1E21)
    static let border = token(0xE2E4EA, 0x3A3A3F)
    static let accent = token(0x2FB36D, 0x2BAA66)
    static let connected = token(0x2FB36D, 0x3CC87D)
    static let warning = token(0xE68A00, 0xE68A00)
    static let danger = token(0xE05252, 0xE05252)
    static let inactive = token(0x8E8E93, 0x8E8E93)
}

private struct Card<Content: View>: View {
    var title: String?
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let title { Text(title).font(.headline) }
            content
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(QiColor.card))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(QiColor.border, lineWidth: 1))
    }
}

struct SettingsView: View {
    @ObservedObject var model: Model

    private func note(_ s: String) -> some View {
        Text(s).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    var body: some View {
        if model.page == .airdrop {
            AirDropView(model: model, air: model.air)
        } else {
            home
        }
    }

    private var airDropEntry: some View {
        Button { model.page = .airdrop } label: {
            HStack(spacing: 12) {
                Image(systemName: "square.and.arrow.up")
                    .font(.system(size: 15))
                    .foregroundStyle(QiColor.accent)
                    .frame(width: 32, height: 32)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(QiColor.accentSoft))
                VStack(alignment: .leading, spacing: 2) {
                    Text("隔空传送")
                    Text("把文件发到同组的手机或另一台电脑").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "chevron.right").font(.system(size: 12, weight: .semibold)).foregroundStyle(.tertiary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var home: some View {
        VStack(alignment: .leading, spacing: 18) {
            if let u = model.update { updateCard(u) }
            inputSourceCard
            Card(title: "输入方式") {
                    Picker("", selection: Binding(get: { model.scheme }, set: { model.choose($0) })) {
                        ForEach(Scheme.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                    HStack {
                        Text("切换快捷键")
                        Button(model.recording ? "请按下新的快捷键…（Esc 取消）" : model.hotkey.label) {
                            model.recording ? model.stopRecording() : model.recordHotkey()
                        }
                        if model.hotkey != Rime.defaultHotkey && !model.recording {
                            Button("恢复默认") { model.resetHotkey() }
                        }
                    }
                    note("快捷键需包含 Ctrl 或 Option（F1–F12 可单独使用）。也可以点菜单栏的一炁图标，选「切换至全拼 / 小鹤双拼」。")
                    if model.inputSource == .userDisabled {
                        // 用户自己停用的：只轻提示，不弹「还差一步」
                        HStack(spacing: 6) {
                            note("一炁输入法目前没有在系统输入法中启用。")
                            Button("打开输入法设置") { Rime.openInputSourceSettings() }.buttonStyle(.link).font(.callout)
                        }
                    }
            }

            Card(title: "剪贴板与词库同步") {
                    HStack(spacing: 8) {
                        Circle().fill(model.status == .connected ? QiColor.connected : (model.status == .unpaired ? QiColor.inactive : QiColor.warning))
                            .frame(width: 8, height: 8)
                        Text(model.status.label)
                        Spacer()
                        if let host = model.serverHost {
                            Text(host).foregroundStyle(.secondary)
                        }
                    }
                    if model.pairCode != nil {
                        if let code = model.inviteCode {
                            inviteView(code)
                        } else {
                            HStack {
                                Button("添加设备…") { model.startInvite() }.buttonStyle(.borderedProminent)
                                Button("退出同步组…") { model.leave() }.foregroundStyle(QiColor.danger)
                            }
                            note("要让手机或另一台电脑加入，点「添加设备」，会生成一个 6 位临时密码。")
                        }
                    } else {
                        Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 8) {
                            GridRow {
                                Text("服务器地址")
                                TextField("例如 yiqi.example.com", text: $model.serverInput).textFieldStyle(.roundedBorder)
                            }
                            GridRow {
                                Text("临时密码")
                                TextField("6 位数字", text: $model.codeInput).textFieldStyle(.roundedBorder).frame(width: 120)
                            }
                        }
                        HStack {
                            Button("加入同步组") { model.join() }.buttonStyle(.borderedProminent).disabled(model.busy)
                            note("临时密码在已同步的设备上点「添加设备」获得。")
                        }
                        HStack {
                            Button("注册新同步组") { model.register() }.disabled(model.busy)
                            note("第一台设备用这个；临时密码在服务器上运行 yiqi-relay code 生成，10 分钟内有效。")
                        }
                    }
                    if let m = model.message {
                        Text(m).font(.callout).foregroundStyle(QiColor.warning).fixedSize(horizontal: false, vertical: true)
                    }
                    note("复制的文字和学到的新词会在本机加密后，经你的服务器同步到同组的其他设备，在那里直接粘贴、直接出词。")
                    Divider()
                    airDropEntry
            }
            HStack(spacing: 8) {
                Spacer()
                if model.update == nil, let m = model.updateMessage {
                    Text(m).font(.caption).foregroundStyle(.secondary)
                }
                Text("版本 \(Model.appVersion)").font(.caption).foregroundStyle(.secondary)
                Toggle("接受测试版更新", isOn: $model.betaUpdates).toggleStyle(.checkbox).controlSize(.small)
                    .disabled(model.installing)
                Button("检查更新") { model.checkUpdate(manual: true) }.controlSize(.small).disabled(model.installing)
            }
        }

        .padding(20)
        .frame(width: 560)
        .background(QiColor.canvas)
        .tint(QiColor.accent)
    }

    // C1: 恢复期间只显示进度，不提前弹「还差一步」；确认超时或首次安装确实需要时才给系统设置引导
    @ViewBuilder private var inputSourceCard: some View {
        switch model.inputSource {
        case .missingBundle:
            Card { Text("还没有装好输入法本体，请重新打开安装包。").foregroundStyle(QiColor.danger) }
        case .checking, .recovering:
            Card {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(model.inputSource == .recovering ? "正在恢复输入法状态…" : "正在检查输入法…").font(.callout)
                }
            }
        case .needsManualSetup:
            Card {
                // C1: 新版 macOS 需要用户在系统设置里添加一次输入法，这里一步步引导
                VStack(alignment: .leading, spacing: 6) {
                    Text("还差一步：把一炁添加到系统输入法").font(.headline).foregroundStyle(QiColor.danger)
                    Text("1. 点下面的「打开输入法设置」\n2. 在「文字输入」的「输入法」一行点「编辑…」，再点左下角的 +\n3. 左边选「简体中文」，右边选「一炁输入法」，点「添加」")
                        .font(.callout).fixedSize(horizontal: false, vertical: true)
                    note("如果列表里找不到「一炁输入法」：第一次安装后需要注销并重新登录一次 Mac，系统才会列出它。添加好后这里会自动消失。")
                    Button("打开输入法设置") { Rime.openInputSourceSettings() }.buttonStyle(.borderedProminent)
                }
            }
        case .ready, .userDisabled:
            EmptyView()
        }
    }

    // 一键更新卡片：真实下载进度、校验、授权、安装；失败给出原因、「重试」与「前往下载页手动安装」
    private func updateCard(_ u: QiReleaseChecker.Release) -> some View {
        Card {
            HStack {
                Text("有新版本 \(u.version)（当前 \(Model.appVersion)）").font(.headline)
                Spacer()
                if model.installPhase == .idle {
                    Button("下载并安装") { model.installUpdate() }.buttonStyle(.borderedProminent)
                } else if model.installing {
                    Button("正在更新…") {}.buttonStyle(.borderedProminent).disabled(true)
                }
            }
            switch model.installPhase {
            case .idle:
                if let m = model.updateMessage { note(m) }
            case .downloading(let p):
                let v = min(max(p, 0), 1)
                ProgressView(value: v)
                note("正在下载… \(Int((v * 100).rounded()))%")
            case .verifying:
                HStack(spacing: 8) { ProgressView().controlSize(.small); note("正在校验签名…") }
            case .authorizing:
                HStack(spacing: 8) { ProgressView().controlSize(.small); note("请在系统弹窗中授权安装…") }
            case .installing:
                HStack(spacing: 8) { ProgressView().controlSize(.small); note("正在安装更新，完成后将自动重启…") }
            case .failed(let msg):
                Text(msg.isEmpty ? "更新失败，请重试。" : msg)
                    .font(.callout).foregroundStyle(QiColor.danger).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("重试") { model.installUpdate() }.buttonStyle(.borderedProminent)
                    Button("前往下载页手动安装") { model.openUpdatePage() }
                }
            }
        }
    }

    private func inviteView(_ code: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("在新设备的一炁设置里填写：").font(.callout)
            Text("服务器地址  \(model.serverHost ?? "")").font(.title3)
            HStack(alignment: .firstTextBaseline) {
                Text("临时密码").font(.title3)
                Text("\(String(code.prefix(3))) \(String(code.suffix(3)))")
                    .font(.system(size: 34, weight: .semibold, design: .monospaced))
            }
            TimelineView(.periodic(from: .now, by: 1)) { ctx in
                let left = max(0, Int(model.inviteDeadline.timeIntervalSince(ctx.date)))
                Text(left > 0 ? "\(left / 60):\(String(format: "%02d", left % 60)) 内有效，请保持此窗口打开" : "已过期，请重新生成")
                    .font(.callout).foregroundStyle(.secondary)
            }
            HStack {
                Button("完成") { model.stopInvite() }.buttonStyle(.borderedProminent)
                Button("重新生成") { model.startInvite() }
            }
        }
    }
}
