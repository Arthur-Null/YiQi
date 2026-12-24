import Combine
import SwiftUI
import UIKit

final class AppModel: ObservableObject {
    @Published var scheme: QiScheme = QiStore.scheme
    @Published var status: QiSyncStatus = .unpaired
    @Published var pairCode: String? = QiStore.pairCode
    @Published var message: String?
    @Published var serverInput = ""
    @Published var codeInput = ""
    @Published var busy = false
    @Published var inviteCode: String?
    @Published var inviteDeadline = Date()
    @Published var keyboardEnabled = false
    @Published var update: QiUpdater.Release?
    @Published var updateMessage: String?
    // 按键触感档位写入 App Group，键盘下次弹出即生效
    @Published var haptic = QiStore.haptic {
        didSet { QiStore.haptic = haptic }
    }
    @Published var betaUpdates = QiStore.betaUpdates {
        didSet { QiStore.betaUpdates = betaUpdates; checkUpdate(manual: true) }
    }

    // 主 App 是隔空传送宿主（role: .host）；键盘扩展不传 role，不会误报在线
    let sync = QiClipboardSync(role: .host)
    let air = AirDropModel()
    private var inviteExpiry: DispatchWorkItem?

    init() {
        QiStore.prepareRimeData()
        refreshKeyboardEnabled()
        sync.onStatus = { [weak self] s in
            self?.status = s
            self?.air.connectionChanged(s)
        }
        sync.onAirDropProbe = { [weak self] r in self?.air.probed(r) }
        sync.onAirDropEvent = { [weak self] e in self?.air.event(e) }
        let key = pairCode.flatMap(QiKey.init(pairCode:))
        attachDict(key)
        air.configure(key)
        sync.configure(key)
        checkUpdate()
    }

    var serverHost: String? { pairCode.flatMap(QiKey.init(pairCode:))?.server.host }

    func onBecomeActive() {
        refreshKeyboardEnabled()
        scheme = QiStore.scheme
        // 回前台在挂起期间可能已过 5 分钟：先清掉过期邀请码，再复用健康连接。
        // 不能 reconnectNow()——强拆 WebSocket 会让服务端销毁绑在旧连接上的邀请码，界面却仍显示它。
        expireInviteIfNeeded()
        sync.ensureConnected()
        sync.syncLocalPasteboardIfNeeded()
        openAirDrop() // 回前台自动对账，高亮新到的待接收文件
    }

    /// 打开隔空传送页 / 回前台：已连上就立即对账；还没探测过能力就补探一次。
    func openAirDrop() {
        if air.phase == .ok { air.refresh() } else if pairCode != nil, status == .connected { air.retry(sync) }
    }

    func refreshKeyboardEnabled() {
        let modes = UserDefaults.standard.array(forKey: "AppleKeyboards") as? [String] ?? []
        keyboardEnabled = modes.contains(QiStore.keyboardBundleID)
    }

    func choose(_ s: QiScheme) {
        QiStore.requestScheme(s)
        scheme = s
    }

    private func save(_ k: QiKey) {
        // 换组才换实例；同组重存时 configure 只探活不重连，换掉会让新实例收不到 connected
        if QiStore.pairCode != k.pairCode { attachDict(k) }
        QiStore.pairCode = k.pairCode
        pairCode = QiStore.pairCode
        codeInput = ""
        message = nil
        busy = false
        air.configure(k)
        sync.configure(k)
    }

    private func finish(_ r: Result<QiKey, QiPairing.Failure>) {
        busy = false
        switch r {
        case .success(let k): save(k)
        case .failure(let e): message = e.message
        }
    }

    func join() {
        busy = true
        message = "正在加入…"
        QiPairing.join(server: serverInput, code: codeInput) { self.finish($0) }
    }

    func register() {
        busy = true
        message = "正在注册…"
        QiPairing.register(server: serverInput, code: codeInput) { self.finish($0) }
    }

    func startInvite() {
        guard let code = sync.startInvite() else {
            message = "需要先连上服务器才能添加设备。"
            return
        }
        inviteCode = code
        inviteDeadline = Date().addingTimeInterval(300)
        message = nil
        inviteExpiry?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.expireInviteIfNeeded() }
        inviteExpiry = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 300, execute: w)
    }

    func stopInvite() {
        inviteExpiry?.cancel()
        inviteExpiry = nil
        sync.stopInvite()
        inviteCode = nil
    }

    /// 倒计时归零（或挂起期间已到期）即收回邀请码，界面不留过期死码。
    private func expireInviteIfNeeded() {
        guard inviteCode != nil, Date() >= inviteDeadline else { return }
        stopInvite()
        message = "临时密码已过期，如需添加设备请重新生成。"
    }

    func leave() {
        stopInvite()
        QiStore.pairCode = nil
        pairCode = nil
        air.configure(nil)
        sync.configure(nil)
        attachDict(nil)
    }

    /// C9: 主 App 的词库同步只收发快照（transfer-only）：下载远端快照落盘、上传扩展已导出的本机快照。
    /// 绝不调 Rime 同步——App 与键盘扩展同时打开 LevelDB 会损坏用户词库；合并由键盘扩展完成。
    /// 换组 / 退组时换掉实例，旧组的计时器与上传指纹随旧实例释放，不串到新组。
    private func attachDict(_ key: QiKey?) {
        sync.dict = key == nil ? nil : QiDictSync(trigger: nil)
    }

    func checkUpdate(manual: Bool = false) {
        if manual { updateMessage = "正在检查…" }
        QiUpdater.check(includeBeta: QiStore.betaUpdates) { [weak self] r, ok in
            self?.update = r
            if manual || self?.updateMessage == "正在检查…" {
                self?.updateMessage = r != nil ? nil : (ok ? "已是最新版本" : "暂时无法检查更新，请稍后再试")
            }
        }
    }
}

@main
struct YiQiApp: App {
    @StateObject private var model = AppModel()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            ContentView(model: model)
                .onChange(of: scenePhase) { phase in
                    if phase == .active { model.onBecomeActive() }
                    if phase == .active { GlyphProbe.startForCurrentProcess() }
                }
                // 键盘左上角齿轮通过 yiqi://settings 唤起本页
                .onOpenURL { _ in model.onBecomeActive() }
        }
    }
}
