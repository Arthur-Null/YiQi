import Photos
import SwiftUI
import UIKit
import UniformTypeIdentifiers

// 隔空传送页（与 Android 基准 1:1）：系统返回 + 居中标题「隔空传送」；「我的设备」圆角卡片，每台设备右侧品牌绿「传文件」；
// 末行「关联我的其他设备 → 去关联」；「待接收文件」带「接收」「拒收」；「传送记录」带进度、取消、重试与导出。
// 色值取自 design/tokens.json（见 ContentView 的 Color.qi*）。

extension Color {
    static let qiAccentSoft = Color(UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 43 / 255, green: 170 / 255, blue: 102 / 255, alpha: 0.16)
            : UIColor(red: 47 / 255, green: 179 / 255, blue: 109 / 255, alpha: 0.1)
    })
    static let qiDanger = Color(red: 0xE0 / 255, green: 0x52 / 255, blue: 0x52 / 255)
}

private struct Pill: View {
    let title: String
    var filled = true
    let action: () -> Void
    @Environment(\.isEnabled) private var enabled
    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .padding(.horizontal, 14)
                .frame(minWidth: 64, minHeight: 30)
                .foregroundStyle(filled ? Color.white : Color.qiAccent)
                .background(Capsule().fill(filled ? Color.qiAccent : Color.qiAccentSoft))
                .opacity(enabled ? 1 : 0.4)
        }
        .buttonStyle(.borderless)
    }
}

private struct ShareSheet: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }
    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}

/// 「存储到文件」：系统文件导出（复制一份，私有副本保留）。
private struct FileExporter: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        UIDocumentPickerViewController(forExporting: [url], asCopy: true)
    }
    func updateUIViewController(_ vc: UIDocumentPickerViewController, context: Context) {}
}

private struct Export: Identifiable {
    enum Kind { case files, share }
    let kind: Kind
    let url: URL
    var id: String { "\(kind)-\(url.path)" }
}

struct AirDropView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var air: AirDropModel
    @Environment(\.dismiss) private var dismiss

    @State private var importTarget: AirDropModel.Device?
    @State private var importing = false
    @State private var export: Export?
    @State private var renaming = false
    @State private var nameInput = ""
    @State private var renameError: String?
    @State private var removing: AirDropModel.Device?
    @State private var rejecting: AirDropModel.Row?
    @State private var cancelling: AirDropModel.Row?

    var body: some View {
        List {
            if let blocked {
                Section {
                    HStack(spacing: 12) {
                        Text(blocked.0).font(.callout).fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                        if let button = blocked.1 { Pill(title: button) { onBlocked() } }
                    }
                    .padding(.vertical, 4)
                }
                .listRowBackground(Color.qiCard)
            }
            if let m = air.message {
                Section {
                    Text(m).font(.callout).foregroundStyle(Color.qiWarning)
                }
                .listRowBackground(Color.qiCard)
            }
            if showMain {
                Section {
                    selfRow
                    ForEach(air.devices) { deviceRow($0) }
                    linkRow
                } header: {
                    Text("我的设备")
                } footer: {
                    Text(deviceHint)
                }
                .listRowBackground(Color.qiCard)

                Section("待接收文件") {
                    if air.inbox.isEmpty { empty("暂无待接收文件") }
                    ForEach(air.inbox) { transferRow($0, fresh: true) }
                }
                .listRowBackground(Color.qiCard)

                Section {
                    if air.records.isEmpty { empty("暂无传送记录") }
                    ForEach(air.records) { transferRow($0, fresh: false) }
                } header: {
                    Text("传送记录")
                } footer: {
                    Text("点「接收」后文件保存在一炁 App 内，可再「存储到文件」或「分享」。文件经你的服务器加密中转，默认保留 24 小时。")
                }
                .listRowBackground(Color.qiCard)
            }
        }
        .scrollContentBackground(.hidden)
        .background(Color.qiCanvas)
        .navigationTitle("隔空传送")
        .navigationBarTitleDisplayMode(.inline)
        .tint(.qiAccent)
        .refreshable { air.refresh() }
        .onAppear { model.openAirDrop() }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.item], allowsMultipleSelection: false) { result in
            guard let target = importTarget else { return }
            importTarget = nil
            if case .success(let urls) = result, let url = urls.first { air.send(url, to: target) }
        }
        .sheet(item: $export) { e in
            switch e.kind {
            case .files: FileExporter(url: e.url)
            case .share: ShareSheet(url: e.url).presentationDetents([.medium, .large])
            }
        }
        .alert("本机名称", isPresented: $renaming) {
            TextField("本机名称", text: $nameInput)
            Button("保存") { saveName() }
            Button("取消", role: .cancel) { renameError = nil }
        } message: {
            if let renameError { Text(renameError) }
        }
        .alert("从列表移除「\(removing.map { $0.valid ? $0.name : "未知设备" } ?? "")」？", isPresented: Binding(
            get: { removing != nil }, set: { if !$0 { removing = nil } })) {
            Button("从列表移除", role: .destructive) { if let d = removing { air.remove(d) }; removing = nil }
            Button("取消", role: .cancel) { removing = nil }
        } message: {
            Text("仅从设备列表移除。该设备重新上线后会再次出现，仍可同步和接收文件。")
        }
        .alert("拒绝接收这个文件？", isPresented: Binding(get: { rejecting != nil }, set: { if !$0 { rejecting = nil } })) {
            Button("拒收", role: .destructive) { if let r = rejecting { air.reject(r) }; rejecting = nil }
            Button("取消", role: .cancel) { rejecting = nil }
        } message: {
            Text("「\(rejecting?.fileName ?? "文件")」会被拒收，中转服务器上的副本随即删除，对方需要重新发送。")
        }
        .alert("取消发送？", isPresented: Binding(get: { cancelling != nil }, set: { if !$0 { cancelling = nil } })) {
            Button("取消发送", role: .destructive) { if let r = cancelling { air.cancel(r) }; cancelling = nil }
            Button("继续发送", role: .cancel) { cancelling = nil }
        } message: {
            Text("「\(cancelling?.fileName ?? "文件")」将不再发给 \(cancelling?.peer ?? "对方")。")
        }
    }

    // MARK: 状态提示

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

    private func onBlocked() {
        switch air.phase {
        case .unpaired, .auth: dismiss()
        default: air.retry(model.sync)
        }
    }

    private var deviceHint: String {
        if air.devices.isEmpty { return "关联另一台设备后即可传文件。" }
        if air.devices.contains(where: { !$0.online }) { return "对方离线时也能发送：对方上线后可接收，文件默认保留 24 小时。" }
        return "点设备右侧「传文件」，选一个文件发送。"
    }

    private func empty(_ text: String) -> some View {
        Text(text).font(.callout).foregroundStyle(.secondary).frame(maxWidth: .infinity).padding(.vertical, 10)
    }

    // MARK: 设备

    private func icon(_ formFactor: String, tint: Color = .qiAccent, bg: Color = .qiAccentSoft) -> some View {
        let name = formFactor == "desktop" ? "desktopcomputer" : formFactor == "tablet" ? "ipad" : formFactor == "link" ? "link" : "iphone"
        return Image(systemName: name)
            .font(.system(size: 18))
            .foregroundStyle(tint)
            .frame(width: 40, height: 40)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(bg))
    }

    private var selfRow: some View {
        HStack(spacing: 12) {
            icon(air.formFactor)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(air.selfName).lineLimit(1).truncationMode(.middle)
                    Text("本机").font(.caption2.weight(.semibold)).foregroundStyle(Color.qiAccent)
                        .padding(.horizontal, 6).padding(.vertical, 1)
                        .background(Capsule().fill(Color.qiAccentSoft))
                }
                Text("不能发给自己").font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button("编辑名称") {
                nameInput = air.selfName
                renameError = nil
                renaming = true
            }
            .buttonStyle(.borderless)
            .font(.subheadline)
            .foregroundStyle(Color.qiAccent)
        }
        .padding(.vertical, 4)
    }

    private func saveName() {
        let input = nameInput
        air.rename(input) { error in
            // 失败：保留输入并附原因再弹一次，供重试
            if let error {
                renameError = error
                nameInput = input
                renaming = true
            }
        }
    }

    private func deviceRow(_ d: AirDropModel.Device) -> some View {
        HStack(spacing: 12) {
            icon(d.formFactor)
            VStack(alignment: .leading, spacing: 2) {
                Text(d.valid ? d.name : "未知设备").lineLimit(1).truncationMode(.middle)
                HStack(spacing: 5) {
                    Circle().fill(d.online ? Color.qiConnected : Color.qiInactive).frame(width: 8, height: 8) // tokens statusDotSize
                    Text(d.online ? "在线" : lastSeen(d.lastSeenAt))
                }
                .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Menu {
                Button("从列表移除", role: .destructive) { removing = d }
            } label: {
                Image(systemName: "ellipsis").foregroundStyle(.secondary).frame(width: 32, height: 32)
            }
            .accessibilityLabel("\(d.name) 更多操作")
            Pill(title: "传文件") {
                importTarget = d
                importing = true
            }
            .disabled(!d.valid)
            .accessibilityLabel(d.valid ? "传文件给 \(d.name)" : "无法验证这台设备，暂时不能发送")
        }
        .padding(.vertical, 4)
    }

    private var linkRow: some View {
        HStack(spacing: 12) {
            icon("link", tint: .secondary, bg: .qiCanvas)
            Text("关联我的其他设备")
            Spacer()
            Pill(title: "去关联") {
                // 已入组：回设置页直接生成 6 位临时密码；未入组：回设置页填写服务器地址
                if model.pairCode != nil, model.inviteCode == nil { model.startInvite() }
                dismiss()
            }
        }
        .padding(.vertical, 4)
    }

    // MARK: 传送

    private func label(_ r: AirDropModel.Row) -> (String, Color) {
        switch r.kind {
        case .sending: return ("发送中", .secondary)
        case .waiting: return ("等待对方接收", .secondary)
        case .delivered: return ("对方已接收", .qiConnected)
        case .sendCancelled: return ("已取消发送", .secondary)
        case .sendRejected: return ("对方已拒绝", .qiWarning)
        case .sendExpired: return ("已过期", .qiWarning)
        case .sendFailed: return ("发送失败", .qiDanger)
        case .ready: return ("待接收", .secondary)
        case .receiving: return ("接收中", .secondary)
        case .savedPending: return ("已保存，等待确认", .secondary)
        case .saved: return ("已保存", .qiConnected)
        case .cancelled: return ("对方已取消发送", .secondary)
        case .rejected: return ("已拒绝", .qiWarning)
        case .expired: return ("文件已过期，请对方重新发送", .qiWarning)
        case .receiveFailed: return ("接收失败", .qiDanger)
        }
    }

    private func transferRow(_ r: AirDropModel.Row, fresh: Bool) -> some View {
        let (text, tone) = label(r)
        let moving = r.kind == .sending || r.kind == .receiving
        var state = text
        if moving && r.total > 0 { state += " \(AirDropModel.formatSize(r.bytes)) / \(AirDropModel.formatSize(r.total))" }
        if let e = r.error, !e.isEmpty { state += "：" + e }
        if r.file != nil { state += " · 已保存在一炁 App 内" }
        let meta = [(r.out ? "发给 " : "来自 ") + r.peer, AirDropModel.formatSize(r.size), fresh ? timeLeft(r.expiresAt) : timeText(r.time)]
            .filter { !$0.isEmpty }.joined(separator: " · ")

        return HStack(alignment: .top, spacing: 12) {
            Image(systemName: r.out ? "arrow.up" : "arrow.down")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Color.qiAccent)
                .frame(width: 26, height: 26)
                .background(Circle().fill(Color.qiAccentSoft))
            VStack(alignment: .leading, spacing: 4) {
                Text(r.fileName).lineLimit(1).truncationMode(.middle)
                Text(meta).font(.caption).foregroundStyle(.secondary)
                if moving {
                    ProgressView(value: r.total > 0 ? min(1, Double(r.bytes) / Double(r.total)) : 0).tint(.qiAccent)
                }
                Text(state).font(.caption).foregroundStyle(tone).fixedSize(horizontal: false, vertical: true)
                actions(r)
            }
        }
        .padding(.vertical, 4)
        .listRowBackground(fresh ? Color.qiAccentSoft : Color.qiCard)
    }

    @ViewBuilder private func actions(_ r: AirDropModel.Row) -> some View {
        let file = r.file
        if r.canReceive || r.canReject || r.canRetry || r.canCancel || file != nil {
            HStack(spacing: 14) {
                Spacer(minLength: 0)
                if r.canReject { Button("拒收") { rejecting = r }.foregroundStyle(Color.qiDanger) }
                if r.canRetry { Button("重试") { air.retry(r) } }
                if r.canCancel {
                    Button(r.out ? "取消发送" : "取消下载") { if r.out { cancelling = r } else { air.cancel(r) } }
                }
                if let file {
                    Button("存储到文件") { export = Export(kind: .files, url: file) }
                    Button("分享") { export = Export(kind: .share, url: file) }
                    if r.isMedia { Button("保存到照片") { saveToPhotos(file) } }
                }
                if r.canReceive { Pill(title: "接收") { air.receive(r) } }
            }
            .font(.subheadline)
            .buttonStyle(.borderless)
            .padding(.top, 2)
        }
    }

    private func saveToPhotos(_ url: URL) {
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else {
                DispatchQueue.main.async { air.message = "没有保存到照片的权限，可在系统设置里允许一炁添加照片" }
                return
            }
            let video = UTType(filenameExtension: url.pathExtension)?.conforms(to: .movie) == true
            PHPhotoLibrary.shared().performChanges({
                let options = PHAssetResourceCreationOptions()
                options.shouldMoveFile = false // 私有副本保留
                PHAssetCreationRequest.forAsset().addResource(with: video ? .video : .photo, fileURL: url, options: options)
            }) { ok, _ in
                DispatchQueue.main.async { air.message = ok ? "已保存到照片" : "保存到照片失败，私有副本仍保留" }
            }
        }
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
