import AppKit
import SwiftUI
import UniformTypeIdentifiers

// 隔空传送页（设置窗口内的二级页，微信输入法式布局）：‹ 返回 + 标题；「我的设备」圆角卡片，每台设备右侧绿色「传文件」；
// 卡片末行「关联我的其他设备 / 去关联」；下面是待接收文件与传送记录。色值取自 design/tokens.json（见 QiColor）。

extension QiColor {
    static let accentSoft = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(srgbRed: 43 / 255, green: 170 / 255, blue: 102 / 255, alpha: 0.16)
            : NSColor(srgbRed: 47 / 255, green: 179 / 255, blue: 109 / 255, alpha: 0.1)
    })
}

private struct ListCard<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        VStack(spacing: 0) { content }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(QiColor.card))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(QiColor.border, lineWidth: 1))
    }
}

private struct Pill: View {
    let title: String
    var filled = true
    let action: () -> Void
    @Environment(\.isEnabled) private var enabled
    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 13, weight: .medium))
                .padding(.horizontal, 14)
                .frame(height: 28)
                .foregroundStyle(filled ? Color.white : QiColor.accent)
                .background(Capsule().fill(filled ? QiColor.accent : QiColor.accentSoft))
                .opacity(enabled ? 1 : 0.4)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}

struct AirDropView: View {
    @ObservedObject var model: Model
    @ObservedObject var air: AirDrop
    @State private var editing = false
    @State private var nameInput = ""
    @State private var target: String?
    @FocusState private var nameFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    if let blocked { notice(blocked.0, blocked.1) }
                    if let m = air.message {
                        Text(m).font(.callout).foregroundStyle(QiColor.warning).fixedSize(horizontal: false, vertical: true)
                    }
                    if showMain {
                        section("我的设备")
                        ListCard { deviceRows }
                        hint(deviceHint)
                        section("待接收文件")
                        ListCard {
                            if air.inbox.isEmpty { empty("暂无待接收文件") }
                            ForEach(Array(air.inbox.enumerated()), id: \.element.id) { i, r in
                                if i > 0 { Divider().padding(.leading, 48) }
                                transferRow(r, fresh: true)
                            }
                        }
                        section("传送记录")
                        ListCard {
                            if air.records.isEmpty { empty("暂无传送记录") }
                            ForEach(Array(air.records.enumerated()), id: \.element.id) { i, r in
                                if i > 0 { Divider().padding(.leading, 48) }
                                transferRow(r, fresh: false)
                            }
                        }
                        hint("收到的文件自动保存到下载目录中的 YiQi 文件夹。文件经你的服务器加密中转，默认保留 24 小时。")
                    }
                }
                .padding(20)
            }
        }
        .frame(width: 560, height: 600)
        .background(QiColor.canvas)
        .tint(QiColor.accent)
        .onAppear { model.openAirDropPage() }
        .onExitCommand { if editing { editing = false } else { model.page = .home } }
    }

    // MARK: 顶栏与提示

    private var header: some View {
        ZStack {
            Text("隔空传送").font(.headline)
            HStack {
                Button { model.page = .home } label: {
                    HStack(spacing: 2) {
                        Image(systemName: "chevron.left").font(.system(size: 13, weight: .semibold))
                        Text("返回")
                    }
                    .foregroundStyle(QiColor.accent)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .keyboardShortcut("[", modifiers: .command)
                Spacer()
            }
        }
        .padding(.horizontal, 16)
        .frame(height: 44)
    }

    private var showMain: Bool {
        switch air.phase {
        case .ok, .network: return true
        default: return false
        }
    }

    private var blocked: (String, String?)? {
        switch air.phase {
        case .ok: return nil
        case .unpaired: return ("请先加入同步组，才能向其他设备传文件", "去关联")
        case .checking: return ("正在连接中转服务器…", nil)
        case .upgrade: return ("当前中转服务器暂不支持隔空传送，请升级中转服务后重试", "重新检查")
        case .auth: return ("同步组认证已失效，请检查配对：在设置页退出同步组后重新加入。", "检查配对")
        case .network(let m): return ("网络异常，暂时无法连接隔空传送" + (m.isEmpty ? "" : "：" + m), "重试")
        }
    }

    private func notice(_ text: String, _ button: String?) -> some View {
        HStack(alignment: .center, spacing: 12) {
            Text(text).font(.callout).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            if let button {
                Pill(title: button, filled: true) {
                    switch air.phase {
                    case .unpaired, .auth: model.page = .home
                    default: air.retry(model.sync)
                    }
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(QiColor.card))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(QiColor.border, lineWidth: 1))
    }

    private func section(_ title: String) -> some View {
        Text(title).font(.subheadline.weight(.medium)).foregroundStyle(.secondary).padding(.leading, 4).padding(.top, 10)
    }

    private func hint(_ text: String) -> some View {
        Text(text).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true).padding(.horizontal, 4)
    }

    private func empty(_ text: String) -> some View {
        Text(text).font(.callout).foregroundStyle(.secondary).frame(maxWidth: .infinity).padding(.vertical, 18)
    }

    private var deviceHint: String {
        if air.devices.isEmpty { return "关联另一台设备后即可传文件。" }
        if air.devices.contains(where: { !$0.online }) {
            return "对方离线时也能发送：对方上线后可接收，文件默认保留 24 小时。也可以把单个文件直接拖到设备行上发送。"
        }
        return "也可以把单个文件直接拖到设备行上发送。"
    }

    // MARK: 设备

    private func icon(_ formFactor: String) -> some View {
        let name = formFactor == "mobile" ? "iphone" : formFactor == "tablet" ? "ipad" : "desktopcomputer"
        return Image(systemName: name)
            .font(.system(size: 17))
            .foregroundStyle(QiColor.accent)
            .frame(width: 36, height: 36)
            .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(QiColor.accentSoft))
    }

    @ViewBuilder private var deviceRows: some View {
        selfRow
        ForEach(air.devices) { d in
            Divider().padding(.leading, 60)
            deviceRow(d)
        }
        Divider().padding(.leading, 60)
        HStack(spacing: 12) {
            Image(systemName: "link")
                .font(.system(size: 16))
                .foregroundStyle(.secondary)
                .frame(width: 36, height: 36)
                .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(QiColor.canvas))
            Text("关联我的其他设备")
            Spacer()
            Pill(title: "去关联") { model.linkOtherDevice() }
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 60)
    }

    private var selfRow: some View {
        HStack(spacing: 12) {
            icon("desktop")
            if editing {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        TextField("本机名称", text: $nameInput)
                            .textFieldStyle(.roundedBorder)
                            .focused($nameFocused)
                            .onSubmit(saveName)
                        Button("保存", action: saveName).buttonStyle(.borderedProminent).controlSize(.small)
                        Button("取消") { editing = false; air.renameError = nil }.controlSize(.small)
                    }
                    if let e = air.renameError { Text(e).font(.caption).foregroundStyle(QiColor.danger) }
                }
            } else {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(air.selfName).lineLimit(1).truncationMode(.middle)
                        Text("本机").font(.caption2.weight(.medium)).foregroundStyle(QiColor.accent)
                            .padding(.horizontal, 6).padding(.vertical, 1)
                            .background(Capsule().fill(QiColor.accentSoft))
                    }
                    Text("不能发给自己").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("编辑名称") {
                    nameInput = air.selfName
                    air.renameError = nil
                    editing = true
                    nameFocused = true
                }
                .buttonStyle(.borderless)
                .foregroundStyle(QiColor.accent)
            }
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 60)
    }

    private func saveName() {
        air.rename(nameInput) { ok in if ok { editing = false } }
    }

    private func deviceRow(_ d: AirDrop.Device) -> some View {
        HStack(spacing: 12) {
            icon(d.formFactor)
            VStack(alignment: .leading, spacing: 2) {
                Text(d.valid ? d.name : "未知设备").lineLimit(1).truncationMode(.middle)
                HStack(spacing: 5) {
                    Circle().fill(d.online ? QiColor.connected : QiColor.inactive).frame(width: 8, height: 8) // tokens statusDotSize
                    Text(d.online ? "在线" : lastSeen(d.lastSeenAt))
                }
                .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Menu {
                Button("从列表移除") { confirmRemove(d) }
            } label: {
                Image(systemName: "ellipsis")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("更多操作")
            Pill(title: "传文件") { air.pick(d) }
                .disabled(!d.valid)
                .help(d.valid ? "传文件给 \(d.name)" : "无法验证这台设备，暂时不能发送")
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 60)
        .background(target == d.id ? QiColor.accentSoft : Color.clear)
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(target == d.id ? QiColor.accent : Color.clear, lineWidth: 2))
        .onDrop(of: [UTType.fileURL], isTargeted: Binding(get: { target == d.id }, set: { target = $0 ? d.id : (target == d.id ? nil : target) })) { providers in
            guard d.valid else { return false }
            loadURLs(providers) { air.drop($0, on: d) }
            return true
        }
    }

    private func loadURLs(_ providers: [NSItemProvider], _ done: @escaping ([URL]) -> Void) {
        var urls: [URL] = []
        let group = DispatchGroup()
        for p in providers {
            group.enter()
            _ = p.loadObject(ofClass: URL.self) { url, _ in
                DispatchQueue.main.async {
                    if let url, url.isFileURL { urls.append(url) }
                    group.leave()
                }
            }
        }
        group.notify(queue: .main) { done(providers.count == urls.count ? urls : []) }
    }

    private func confirmRemove(_ d: AirDrop.Device) {
        let a = NSAlert()
        a.messageText = "从列表移除「\(d.valid ? d.name : "未知设备")」？"
        a.informativeText = "仅从设备列表移除。该设备重新上线后会再次出现，仍可同步和接收文件。"
        a.addButton(withTitle: "从列表移除")
        a.addButton(withTitle: "取消")
        if a.runModal() == .alertFirstButtonReturn { air.remove(d) }
    }

    // MARK: 传送

    private func transferRow(_ r: AirDrop.Row, fresh: Bool) -> some View {
        let out: Bool
        let label: String
        let tone: Color?
        var moving = false
        switch r.kind {
        case .out(let s):
            out = true
            switch s {
            case .sending: (label, tone) = ("发送中", nil); moving = true
            case .waiting: (label, tone) = ("等待对方接收", nil)
            case .received: (label, tone) = ("对方已接收", QiColor.connected)
            case .cancelled: (label, tone) = ("已取消发送", nil)
            case .rejected: (label, tone) = ("对方已拒绝", QiColor.warning)
            case .expired: (label, tone) = ("已过期", QiColor.warning)
            case .failed: (label, tone) = ("发送失败", QiColor.danger)
            }
        case .inbound(let s):
            out = false
            switch s {
            case .ready: (label, tone) = ("待接收", nil)
            case .receiving: (label, tone) = ("接收中", nil); moving = true
            case .savedPending: (label, tone) = ("已保存，等待确认", nil)
            case .saved: (label, tone) = ("已保存", QiColor.connected)
            case .cancelled: (label, tone) = ("对方已取消发送", nil)
            case .rejected: (label, tone) = ("已拒绝", QiColor.warning)
            case .expired: (label, tone) = ("文件已过期，请对方重新发送", QiColor.warning)
            case .failed: (label, tone) = ("接收失败", QiColor.danger)
            }
        }
        var stateText = label
        if moving && r.total > 0 { stateText += " \(AirDrop.formatSize(r.bytes)) / \(AirDrop.formatSize(r.total))" }
        if let e = r.error, !e.isEmpty { stateText += "：" + e }
        let meta = [(out ? "发给 " : "来自 ") + r.peer, AirDrop.formatSize(r.size), fresh ? timeLeft(r.expiresAt) : timeText(r.time)]
            .filter { !$0.isEmpty }.joined(separator: " · ")

        return HStack(alignment: .top, spacing: 12) {
            Image(systemName: out ? "arrow.up" : "arrow.down")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(QiColor.accent)
                .frame(width: 24, height: 24)
                .background(Circle().fill(QiColor.accentSoft))
            VStack(alignment: .leading, spacing: 4) {
                Text(r.fileName).lineLimit(1).truncationMode(.middle)
                Text(meta).font(.caption).foregroundStyle(.secondary)
                if moving {
                    ProgressView(value: r.total > 0 ? min(1, Double(r.bytes) / Double(r.total)) : 0)
                        .progressViewStyle(.linear).tint(QiColor.accent)
                }
                HStack(spacing: 12) {
                    Text(stateText).font(.caption).foregroundStyle(tone ?? Color.secondary).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    if r.canCancel { Button(out ? "取消发送" : "取消下载") { confirmCancel(r, out: out) }.buttonStyle(.link) }
                    if r.canReject { Button("拒绝") { confirmReject(r) }.buttonStyle(.link).foregroundStyle(QiColor.danger) }
                    if r.canRetry { Button("重试") { air.retry(r) }.buttonStyle(.link) }
                    if r.canReveal { Button("在访达中打开") { air.reveal(r) }.buttonStyle(.link) }
                }
                .font(.caption)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(fresh ? QiColor.accentSoft.opacity(0.5) : Color.clear)
    }

    private func confirmCancel(_ r: AirDrop.Row, out: Bool) {
        guard out else { air.cancel(r); return }
        let a = NSAlert()
        a.messageText = "取消发送？"
        a.informativeText = "「\(r.fileName)」将不再发给 \(r.peer)。"
        a.addButton(withTitle: "取消发送")
        a.addButton(withTitle: "继续发送")
        if a.runModal() == .alertFirstButtonReturn { air.cancel(r) }
    }

    private func confirmReject(_ r: AirDrop.Row) {
        let a = NSAlert()
        a.messageText = "拒绝接收这个文件？"
        a.informativeText = "「\(r.fileName)」会被拒收，中转服务器上的副本随即删除，对方需要重新发送。"
        a.addButton(withTitle: "拒绝")
        a.addButton(withTitle: "取消")
        if a.runModal() == .alertFirstButtonReturn { air.reject(r) }
    }

    // MARK: 时间

    private func hm(_ d: Date) -> String {
        let c = Calendar.current.dateComponents([.hour, .minute], from: d)
        return String(format: "%02d:%02d", c.hour ?? 0, c.minute ?? 0)
    }

    private func lastSeen(_ ms: Int64) -> String {
        guard ms > 0 else { return "最近活跃 · 未知" }
        let d = Date(timeIntervalSince1970: Double(ms) / 1000)
        let c = Calendar.current.dateComponents([.year, .month, .day], from: d)
        return "最近活跃 · \(c.year ?? 0)/\(c.month ?? 0)/\(c.day ?? 0) \(hm(d))"
    }

    private func timeText(_ ms: Int64) -> String {
        guard ms > 0 else { return "" }
        let d = Date(timeIntervalSince1970: Double(ms) / 1000)
        let cal = Calendar.current
        if cal.isDateInToday(d) { return "今天 \(hm(d))" }
        let c = cal.dateComponents([.year, .month, .day], from: d)
        if c.year == cal.component(.year, from: Date()) { return "\(c.month ?? 0)月\(c.day ?? 0)日 \(hm(d))" }
        return "\(c.year ?? 0)/\(c.month ?? 0)/\(c.day ?? 0) \(hm(d))"
    }

    private func timeLeft(_ ms: Int64) -> String {
        let left = Int((Double(ms) / 1000 - Date().timeIntervalSince1970) / 60)
        if ms == 0 || left <= 0 { return "即将过期" }
        return left < 60 ? "剩余 \(left) 分钟" : "剩余 \(left / 60) 小时"
    }
}
