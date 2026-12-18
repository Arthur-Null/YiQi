import AppKit
import Combine
import CoreImage.CIFilterBuiltins
import SwiftUI
import UserNotifications

final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    let model = Model()
    var window: NSWindow?

    func applicationDidFinishLaunching(_ n: Notification) {
        let first = !FileManager.default.fileExists(atPath: Store.dir.appendingPathComponent("welcomed").path)
        // C1: 先消费安装器留下的升级状态，决定恢复输入法的方式：没换本体就不碰 TIS，
        // 升级前已启用就在后台重试恢复，用户停用的保持停用；首次安装才直接切换过去。
        let recovery = InputSourceRecovery.shared
        recovery.onNeedsAttention = { [weak self] in self?.openSettings() }
        let upgraded = recovery.start(firstLaunch: first)
        // 部署标记按输入法数据指纹迁移 / 检查，必须在读到升级状态之后
        Rime.cleanUpLegacyData()
        LoginItem.ensure()
        NSApp.mainMenu = editMenu()
        // 升级后的后台启动不因输入法状态或未入组弹窗抢焦点：恢复超时才由 onNeedsAttention 打开设置窗口
        let needsSetup = !upgraded && (recovery.state == .needsManualSetup || recovery.state == .missingBundle)
        // C2: 输入法下拉菜单里的「一炁输入法设置…」通过这个通知打开设置窗口
        DistributedNotificationCenter.default().addObserver(forName: .init("im.yiqi.app.openSettings"), object: nil,
                                                            queue: .main) { [weak self] _ in self?.openSettings() }
        // 输入法下拉菜单里的「隔空传送…」
        DistributedNotificationCenter.default().addObserver(forName: .init("im.yiqi.app.openAirDrop"), object: nil,
                                                            queue: .main) { [weak self] _ in self?.openAirDrop() }
        AirDrop.setUpNotifications(delegate: self)
        if CommandLine.arguments.contains("--airdrop") { model.page = .airdrop } // 菜单打开时 YiQi 还没运行：启动后直接进隔空传送页
        let background = CommandLine.arguments.contains("--background")
        // 不带 --background 的启动是用户自己打开的（或菜单「隔空传送…」），照常显示窗口
        if first || needsSetup || !background || (!upgraded && model.pairCode == nil) {
            FileManager.default.createFile(atPath: Store.dir.appendingPathComponent("welcomed").path, contents: nil)
            openSettings()
        }
    }

    // C5: 设置窗口里要能粘贴；后台程序没有主菜单，粘贴快捷键靠这个编辑菜单生效
    private func editMenu() -> NSMenu {
        let main = NSMenu()
        let appItem = NSMenuItem()
        appItem.submenu = NSMenu()
        appItem.submenu?.addItem(withTitle: "关闭窗口", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        main.addItem(appItem)
        let editItem = NSMenuItem()
        let edit = NSMenu(title: "编辑")
        edit.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "复制", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit
        main.addItem(editItem)
        return main
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        openSettings()
        return true
    }

    func openAirDrop() {
        model.page = .airdrop
        openSettings()
    }

    // 「文件已保存」通知：前台也显示横幅；点通知或「在访达中显示」都在访达中选中文件
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        AirDrop.handle(response)
        completionHandler()
    }

    func openSettings() {
        model.checkUpdate()
        if window == nil {
            let w = NSWindow(contentViewController: NSHostingController(rootView: SettingsView(model: model)))
            w.title = "一炁输入法"
            w.styleMask = [.titled, .closable]
            w.isReleasedWhenClosed = false
            w.center()
            window = w
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}

enum LoginItem {
    static func ensure() {
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents")
        let plist = dir.appendingPathComponent("im.yiqi.app.plist")
        let exe = Bundle.main.executablePath ?? "/Applications/YiQi.app/Contents/MacOS/YiQi"
        let args = [exe, "--background"]
        let dict: [String: Any] = ["Label": "im.yiqi.app", "ProgramArguments": args, "RunAtLoad": true,
                                   "LimitLoadToSessionType": "Aqua"]
        if let old = NSDictionary(contentsOf: plist) as? [String: Any],
           (old["ProgramArguments"] as? [String]) == args { return }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        (dict as NSDictionary).write(to: plist, atomically: true)
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
