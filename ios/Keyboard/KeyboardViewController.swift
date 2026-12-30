import UIKit

// C1, C2, C3: iOS 键盘扩展主控制器：连接 librime 雾凇词库、小鹤/全拼切换与跨设备剪贴板同步。
final class KeyboardViewController: UIInputViewController {
    private let topBar = KeyboardTopBar()
    private let keyboardView = KeyboardView()
    private let engine = QiRimeEngine.shared
    // C3: iOS 每次弹出键盘都会在同一扩展进程里新建控制器；同步连接与宽限期计时器按进程共享，
    // 新控制器复用同一条 WebSocket，不会出现两条重复连接。
    private static let sharedSync: QiClipboardSync = {
        let sync = QiClipboardSync()
        sync.dict = QiDictSync { QiRimeEngine.shared.syncUserData() }
        return sync
    }()
    private static var disconnectGrace: Timer?
    private static weak var activeController: KeyboardViewController?
    // 当前 onIncomingClip 绑定的控制器；它被释放后弱引用自动为 nil
    private static weak var clipOwner: KeyboardViewController?
    private var sync: QiClipboardSync { Self.sharedSync }

    private var currentSnapshot = QiRimeSnapshot(
        committed: "", preedit: "", candidates: [], highlightedIndex: 0,
        isComposing: false, schema: .flypy, asciiMode: false
    )
    private var clipSuggestion: String?
    // 退格上滑清空（design/mobile-keyboard.json backspaceSwipeClear）：进行中的正文事务与 5 秒撤回快照，仅存内存
    private var clearOperation: TextClearOperation?
    private var undoText: String?
    private var undoDocument: UUID?
    private var undoExpiry: DispatchWorkItem?
    /// 清空事务结束后的短暂窗口：宿主迟到的 textDidChange 回声不算外部改动
    private var clearEchoUntil: CFTimeInterval = 0
    private static let undoTimeout: TimeInterval = 5
    private static let clearEchoWindow: CFTimeInterval = 0.3
    // 本控制器置过「键盘可见」且尚未在 viewWillDisappear 撤销；deinit 兜底只在它为 true 时生效
    private var markedVisible = false
    private var dismissedClipTS: Int64 = 0
    // C3: 键盘开着时轮询剪贴板 changeCount（只比对计数，不读正文），有新复制立即推送
    private var pasteboardTimer: Timer?
    private var pasteboardObserver: NSObjectProtocol?
    // 首次剪贴板检查延后执行，键盘先完整渲染上屏；键盘提前收起则取消
    private var initialPasteboardCheck: DispatchWorkItem?
    private static let initialPasteboardCheckDelay: TimeInterval = 0.4
    // 切输入框 / 短切 App 时保留长连接，5 秒内重新出现无需重新握手；更久则在系统挂起扩展前干净断开
    private static let disconnectGraceInterval: TimeInterval = 5
    private static let pasteboardPollInterval: TimeInterval = 1.5

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = KeyboardTheme.background

        let stack = UIStackView(arrangedSubviews: [topBar, keyboardView])
        stack.axis = .vertical
        stack.spacing = 0
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: view.topAnchor),
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])

        topBar.emojiHeader = keyboardView.emojiTabBar
        // 顶行键的长按 / 上滑气泡要能盖到候选栏上：承载在整个键盘根视图里
        keyboardView.popupHost = view
        wireCallbacks()
        engine.startIfNeeded()
        currentSnapshot = engine.snapshot()
        refreshUI()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        engine.startIfNeeded()
        engine.syncSchemaFromStore()
        currentSnapshot = engine.snapshot()
        // 按键触感档位在主 App 设置页修改，经 App Group 共享；每次弹出键盘时读取并预热震动器
        KeyHaptics.shared.level = QiStore.haptic
        KeyHaptics.shared.prepare()

        // C3: 键盘弹出时先用缓存瞬出剪贴板气泡，再连接（或探活）中转，最后推送期间本机新复制的文本。
        Self.activeController = self
        Self.disconnectGrace?.invalidate()
        Self.disconnectGrace = nil
        // C9: 键盘显示期间不自动跑 Rime 全局维护（会卡输入）；到点的维护顺延到收起后
        sync.dict?.setKeyboardVisible(true)
        markedVisible = true
        // 远端剪贴板到达即刷新当前键盘的候选栏气泡与剪贴板面板（面板读 QiStore.latestClip，已由同步层写入）
        Self.clipOwner = self
        sync.onIncomingClip = { [weak self] clip in
            guard let self else { return }
            if clip.ts != self.dismissedClipTS { self.clipSuggestion = clip.text }
            self.refreshUI()
        }
        if hasFullAccess { sync.reloadCachedState() }
        loadRecentCachedClip()
        refreshUI()
        if hasFullAccess {
            // 同 key 已连接时 configure 只做 ensureConnected 探活，复用同一条连接
            sync.configure(QiStore.pairCode.flatMap(QiKey.init(pairCode:)))
            scheduleInitialPasteboardCheck()
            startPasteboardWatch()
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        // 屏幕底部边缘的系统手势会延迟按键按下，关闭延迟让底行按键和中间按键一样跟手
        view.window?.gestureRecognizers?.forEach { $0.delaysTouchesBegan = false }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        // 收键盘时作废所有进行中的触摸（连删计时、气泡、退格状态），系统丢掉 ended 事件也不会残留
        keyboardView.cancelAllTouches()
        stopPasteboardWatch()
        // 收键盘即销毁撤回快照
        discardUndo()
        markedVisible = false
        // 新控制器已接管时（它的 viewWillAppear 可能先于本控制器的 viewWillDisappear），不安排断开
        guard Self.activeController === self else { return }
        Self.activeController = nil
        // C9: 收起后在 5 秒宽限期内补做顺延的词库维护；推到下一轮 runloop，不拖慢收起动画，
        // 期间新控制器已接管（键盘又弹出）则不通知
        DispatchQueue.main.async {
            guard KeyboardViewController.activeController == nil else { return }
            KeyboardViewController.sharedSync.dict?.setKeyboardVisible(false)
        }
        // 不立即断开：宽限期内键盘重新出现（切输入框、短切 App）就沿用原连接
        Self.disconnectGrace?.invalidate()
        Self.disconnectGrace = Timer.scheduledTimer(withTimeInterval: Self.disconnectGraceInterval, repeats: false) { _ in
            KeyboardViewController.disconnectGrace = nil
            guard KeyboardViewController.activeController == nil else { return }
            KeyboardViewController.sharedSync.disconnect()
        }
    }

    deinit {
        initialPasteboardCheck?.cancel()
        pasteboardTimer?.invalidate()
        if let o = pasteboardObserver { NotificationCenter.default.removeObserver(o) }
        // 回调仍绑定在本控制器（弱引用已随释放清空）时解绑；已被新控制器接管则不动
        if Self.clipOwner == nil { Self.sharedSync.onIncomingClip = nil }
        // 兜底：未经 viewWillDisappear 就被释放时也要解除「键盘可见」（置 false 会触发一次维护，正常收起已做过则不重复）。
        // 释放时自身的弱引用已清空，activeController 为 nil 即说明没有新控制器接管
        if markedVisible, Self.activeController == nil { Self.sharedSync.dict?.setKeyboardVisible(false) }
    }

    private func startPasteboardWatch() {
        if pasteboardObserver == nil {
            pasteboardObserver = NotificationCenter.default.addObserver(
                forName: UIPasteboard.changedNotification, object: nil, queue: .main
            ) { [weak self] _ in self?.sync.syncLocalPasteboardIfNeeded() }
        }
        guard pasteboardTimer == nil else { return }
        // syncLocalPasteboardIfNeeded 先比对 changeCount，未变化时不读剪贴板正文，不会触发粘贴提示
        let timer = Timer(timeInterval: Self.pasteboardPollInterval, repeats: true) { [weak self] _ in
            self?.sync.syncLocalPasteboardIfNeeded()
        }
        timer.tolerance = 0.1
        RunLoop.main.add(timer, forMode: .common)
        pasteboardTimer = timer
    }

    private func scheduleInitialPasteboardCheck() {
        initialPasteboardCheck?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.initialPasteboardCheck = nil
            self.sync.syncLocalPasteboardIfNeeded()
        }
        initialPasteboardCheck = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.initialPasteboardCheckDelay, execute: work)
    }

    private func stopPasteboardWatch() {
        initialPasteboardCheck?.cancel()
        initialPasteboardCheck = nil
        pasteboardTimer?.invalidate()
        pasteboardTimer = nil
        if let o = pasteboardObserver {
            NotificationCenter.default.removeObserver(o)
            pasteboardObserver = nil
        }
    }

    override func textDidChange(_ textInput: UITextInput?) {
        super.textDidChange(textInput)
        // 清空事务据此确认宿主已回传光标移动，再开始删除
        clearOperation?.hostTextDidChange()
        invalidateUndoIfTextChanged()
        refreshUI()
    }

    // MARK: - 退格上滑清空与撤回

    /// 密码框（含 iOS 安全输入）禁止上滑清空，也绝不读取或缓存正文
    private var canClearField: Bool { textDocumentProxy.isSecureTextEntry != true }

    private func clearField() {
        // 会话绑定：只在拿得到有效 documentIdentifier 时清空；事务每次续行与写入前都复核它没变
        guard clearOperation == nil, canClearField, let document = textDocumentProxy.safeDocumentIdentifier else { return }
        // 先撤掉未上屏的拼音组合（不上屏拼音，也不留残字）
        if currentSnapshot.isComposing {
            apply(engine.clearComposition())
        }
        let op = TextClearOperation(proxy: textDocumentProxy, isSessionValid: { [weak self] in
            self?.textDocumentProxy.safeDocumentIdentifier == document
        }) { [weak self] outcome in
            guard let self else { return }
            self.clearOperation = nil
            self.clearEchoUntil = CACurrentMediaTime() + Self.clearEchoWindow
            // 空输入框 / 空行不产生撤回快照，也不覆盖仍然有效的撤回；快照只绑定发起清空的那个输入框
            if case .cleared(let text) = outcome, !text.isEmpty,
               self.textDocumentProxy.safeDocumentIdentifier == document {
                self.showUndo(text, document: document)
            }
            self.refreshUI()
        }
        clearOperation = op
        op.start()
    }

    private func showUndo(_ text: String, document: UUID) {
        undoExpiry?.cancel()
        undoText = text
        undoDocument = document
        // DispatchTime 基于开机时长（单调时钟），不受改系统时间影响
        let work = DispatchWorkItem { [weak self] in
            self?.discardUndo()
            self?.refreshUI()
        }
        undoExpiry = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.undoTimeout, execute: work)
    }

    private func discardUndo() {
        undoExpiry?.cancel()
        undoExpiry = nil
        undoText = nil
        undoDocument = nil
    }

    private func restoreUndo() {
        guard clearOperation == nil, let text = undoText, let document = undoDocument else { return }
        discardUndo()
        if currentSnapshot.isComposing {
            apply(engine.clearComposition())
        }
        // 插回前再复核：同一输入框、非密码框、无选区、光标所在段仍为空；任何一项不符就只销毁快照。
        // 不看 hasText：多行正文里其他段落存在时它恒为 true，撤回只还原被清空的那一段
        let p = textDocumentProxy
        guard p.safeDocumentIdentifier == document, p.isSecureTextEntry != true, p.isCurrentParagraphEmpty else {
            refreshUI()
            return
        }
        p.insertText(text)
        refreshUI()
    }

    /// 撤回只在被清空的段落仍保持清空后的样子时有效：换了输入框，或当前段不再为空（新打字、光标移到有字的段落），立即销毁。
    /// 清空事务进行中及结束后片刻的回声不算外部改动。
    private func invalidateUndoIfTextChanged() {
        guard undoText != nil else { return }
        // 切框 / 收键盘时宿主文档已失效，documentIdentifier 读到 nil：立即销毁，绝不跨框恢复
        guard let document = textDocumentProxy.safeDocumentIdentifier, document == undoDocument else {
            discardUndo()
            return
        }
        guard clearOperation == nil, CACurrentMediaTime() >= clearEchoUntil else { return }
        if !textDocumentProxy.isCurrentParagraphEmpty { discardUndo() }
    }

    /// 任何一次用户编辑（打字、退格、选词、粘贴、移光标）开始前调用：清空事务进行中时丢弃本次输入，否则销毁撤回快照。
    private func beginEdit() -> Bool {
        guard clearOperation == nil else { return false }
        if undoText != nil { discardUndo() }
        return true
    }

    // C2: 外接蓝牙/iPad 键盘时同样支持自定义快捷键切换小鹤双拼与全拼。
    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        for press in presses {
            guard let key = press.key else { continue }
            let ctrl = key.modifierFlags.contains(.control)
            let alt = key.modifierFlags.contains(.alternate)
            let shift = key.modifierFlags.contains(.shift)
            if matchesConfiguredHotkey(key.charactersIgnoringModifiers, ctrl: ctrl, alt: alt, shift: shift) {
                toggleScheme()
                return
            }
        }
        super.pressesBegan(presses, with: event)
    }

    private func matchesConfiguredHotkey(_ ch: String, ctrl: Bool, alt: Bool, shift: Bool) -> Bool {
        var mods: [String] = []
        if ctrl { mods.append("Control") }
        if alt { mods.append("Alt") }
        if shift { mods.append("Shift") }
        let spec = (mods + [ch.lowercased()]).joined(separator: "+")
        return QiStore.hotkey.rime.contains { $0.lowercased() == spec.lowercased() }
    }

    private func wireCallbacks() {
        topBar.onOpenSettings = { [weak self] in self?.openHostApp() }
        topBar.onToggleScheme = { [weak self] in self?.toggleScheme() }
        topBar.onSelectCandidate = { [weak self] idx in self?.selectCandidate(idx) }
        topBar.onLoadMoreCandidates = { [weak self] in self?.loadMoreCandidates() }
        topBar.onToggleExpandCandidates = { [weak self] in self?.togglePanel(.candidates) }
        topBar.onTapClipboardSuggestion = { [weak self] text in
            guard let self else { return }
            self.handleDirectText(text)
            self.dismissClipSuggestion()
        }
        topBar.onTapUndo = { [weak self] in self?.restoreUndo() }
        topBar.onCloseUndo = { [weak self] in
            self?.discardUndo()
            self?.refreshUI()
        }
        topBar.onCloseClipboardSuggestion = { [weak self] in self?.dismissClipSuggestion() }
        topBar.onToggleEmoji = { [weak self] in self?.togglePanel(.emoji) }
        topBar.onToggleClipboardPanel = { [weak self] in self?.togglePanel(.clipboard) }
        topBar.onDismissKeyboard = { [weak self] in self?.dismissKeyboard() }

        keyboardView.onLetter = { [weak self] letter in self?.handleLetter(letter) }
        // F24：键盘面板上的独立「换行」入口（123 页 / 全符号页换行键、逗号句号气泡「换行」）统一传来 "\n"，
        // 在此入口改发单个 CR（U+000D）：微信等聊天框按 replacementText == "\n" 拦截为发送，CR 不被拦截而仍是换行
        // （与开源 iOS Rime 输入法 Hamster 的 #换行 做法一致）。CR 无反馈时也不补发 LF，否则仍会触发发送。
        // 只在本入口映射：剪贴板气泡 / 剪贴板面板粘贴直接调 handleDirectText，多行文本保留原 "\n"；
        // 右下角动态回车走 onReturn / handleReturn，空闲态仍发 "\n"。
        keyboardView.onDirectText = { [weak self] text in
            self?.handleDirectText(text == "\n" ? "\r" : text)
        }
        keyboardView.onBackspace = { [weak self] in self?.handleBackspace() }
        keyboardView.onSpace = { [weak self] in self?.handleSpace() }
        keyboardView.onReturn = { [weak self] in self?.handleReturn() }
        keyboardView.onToggleLang = { [weak self] in
            guard let self else { return }
            self.currentSnapshot = self.engine.toggleAsciiMode()
            self.refreshUI()
        }
        keyboardView.globeTarget = (self, #selector(handleInputModeList(from:with:)))
        keyboardView.canSlideCursor = { [weak self] in !(self?.currentSnapshot.isComposing ?? false) }
        keyboardView.onMoveCursor = { [weak self] delta in
            guard let self, self.beginEdit() else { return }
            self.textDocumentProxy.adjustTextPosition(byCharacterOffset: delta)
        }
        keyboardView.onClearAll = { [weak self] in self?.clearField() }
        keyboardView.canClearAll = { [weak self] in
            guard let self else { return false }
            return self.clearOperation == nil && self.canClearField
        }
        keyboardView.onSelectCandidate = { [weak self] idx in self?.selectCandidate(idx) }
        keyboardView.onLoadMoreCandidates = { [weak self] in self?.loadMoreCandidates() }
        keyboardView.onPageChange = { [weak self] _ in self?.refreshUI() }
        keyboardView.onPasteClipboard = { [weak self] in
            guard let self, let t = QiStore.latestClip?.text, !t.isEmpty else { return }
            self.handleDirectText(t)
            self.keyboardView.closePanel()
        }
        keyboardView.onRefreshClipboard = { [weak self] in
            guard let self else { return }
            if self.hasFullAccess {
                self.sync.reconnectNow()
                self.sync.syncLocalPasteboardIfNeeded()
            }
            self.loadRecentCachedClip()
            self.refreshUI()
        }
    }

    private func togglePanel(_ panel: KeyboardPage) {
        if keyboardView.currentPage == panel {
            keyboardView.closePanel()
        } else {
            keyboardView.setPage(panel)
        }
    }

    private func dismissClipSuggestion() {
        clipSuggestion = nil
        dismissedClipTS = QiStore.latestClip?.ts ?? Int64(Date().timeIntervalSince1970 * 1000)
        refreshUI()
    }

    // 键盘左上角齿轮：通过 yiqi://settings 唤起一炁主 App 的设置页
    private func openHostApp() {
        guard let url = URL(string: "yiqi://settings") else { return }
        var responder: UIResponder? = self
        let selector = NSSelectorFromString("openURL:options:completionHandler:")
        while let r = responder {
            if r is UIApplication, r.responds(to: selector) {
                typealias OpenURL = @convention(c) (AnyObject, Selector, URL, NSDictionary, Any?) -> Void
                let imp = r.method(for: selector)
                unsafeBitCast(imp, to: OpenURL.self)(r, selector, url, NSDictionary(), nil)
                return
            }
            responder = r.next
        }
        extensionContext?.open(url, completionHandler: nil)
    }

    private func loadRecentCachedClip() {
        guard let cached = QiStore.latestClip, !cached.text.isEmpty else { return }
        // cached.ts 是发送端的时钟，对端时钟偏慢时会把刚到的内容误判为过期；优先用本机写入缓存文件的时间
        let file = QiStore.containerDir.appendingPathComponent("latest-clip.json")
        let receivedMs = (try? FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date)
            .map { Int64($0.timeIntervalSince1970 * 1000) } ?? cached.ts
        let ageMs = Int64(Date().timeIntervalSince1970 * 1000) - receivedMs
        if ageMs < KeyboardTheme.clipboardSuggestionTimeout && cached.ts != dismissedClipTS {
            clipSuggestion = cached.text
        }
    }

    private func toggleScheme() {
        let next = currentSnapshot.schema.toggled
        currentSnapshot = engine.switchScheme(next)
        refreshUI()
    }

    private func handleLetter(_ letter: String) {
        guard beginEdit() else { return }
        if currentSnapshot.asciiMode {
            textDocumentProxy.insertText(letter)
            return
        }
        guard let scalar = letter.unicodeScalars.first else { return }
        let res = engine.processKey(code: Int32(scalar.value))
        apply(res.snapshot)
        if !res.handled && res.snapshot.committed.isEmpty {
            textDocumentProxy.insertText(letter)
        }
    }

    private func handleDirectText(_ text: String) {
        guard beginEdit() else { return }
        if currentSnapshot.isComposing {
            let snap = engine.commitComposition()
            apply(snap)
        }
        textDocumentProxy.insertText(text)
    }

    private func handleBackspace() {
        guard beginEdit() else { return }
        if currentSnapshot.isComposing {
            let res = engine.processKey(code: 0xFF08) // XK_BackSpace
            apply(res.snapshot)
            return
        }
        textDocumentProxy.deleteBackward()
    }

    private func handleSpace() {
        guard beginEdit() else { return }
        if currentSnapshot.isComposing {
            let res = engine.processKey(code: 0x0020) // XK_space
            apply(res.snapshot)
            return
        }
        textDocumentProxy.insertText(" ")
    }

    private func handleReturn() {
        guard beginEdit() else { return }
        // 拼音态回车交给 Rime（express_editor: Return → commit_raw_input），上屏原始字母，
        // 与安卓 / 桌面端一致；空格才上屏高亮候选。
        if currentSnapshot.isComposing {
            let res = engine.processKey(code: 0xFF0D) // XK_Return
            apply(res.handled ? res.snapshot : engine.commitComposition())
            return
        }
        textDocumentProxy.insertText("\n")
    }

    private func selectCandidate(_ idx: Int) {
        guard beginEdit() else { return }
        let snap = engine.selectCandidate(at: idx)
        apply(snap)
    }

    // 候选按需分页：横向候选栏或展开面板滚到末端时续读一批，已有候选与索引不变
    private func loadMoreCandidates() {
        guard currentSnapshot.isComposing, currentSnapshot.hasMoreCandidates else { return }
        currentSnapshot = engine.loadMoreCandidates(batchSize: 60)
        refreshUI()
    }

    private func apply(_ snap: QiRimeSnapshot) {
        if !snap.committed.isEmpty {
            textDocumentProxy.insertText(snap.committed)
        }
        currentSnapshot = snap
        if !snap.isComposing && keyboardView.currentPage == .candidates {
            keyboardView.closePanel()
        }
        refreshUI()
    }

    // C6: 回车键文案随输入框类型变化，与安卓 enterLabels 一致
    private var returnKeyLabel: String {
        let key: String
        switch textDocumentProxy.returnKeyType {
        case .go, .route, .join: key = "go"
        case .done, .continue: key = "done"
        case .next: key = "next"
        case .search, .google, .yahoo: key = "search"
        case .send: key = "send"
        default: key = "default"
        }
        return KeyboardLayout.enterLabels[key] ?? "换行"
    }

    /// F23：发送 / 搜索 / 前往类主要提交动作（与安卓 IME_ACTION_SEND / SEARCH / GO 一致），回车键用品牌绿强调色
    private var returnKeyIsPrimary: Bool {
        switch textDocumentProxy.returnKeyType {
        case .send, .search, .google, .yahoo, .go, .route, .join: return true
        default: return false
        }
    }

    private func refreshUI() {
        topBar.update(
            snapshot: currentSnapshot,
            clipSuggestion: clipSuggestion,
            expanded: keyboardView.currentPage == .candidates,
            showEmojiTabs: keyboardView.currentPage == .emoji,
            showUndo: undoText != nil
        )
        keyboardView.configure(
            asciiMode: currentSnapshot.asciiMode,
            schemeTitle: currentSnapshot.schema.title,
            returnLabel: returnKeyLabel,
            returnAccent: returnKeyIsPrimary,
            showGlobe: needsInputModeSwitchKey,
            candidates: currentSnapshot.candidates,
            hasMoreCandidates: currentSnapshot.hasMoreCandidates,
            latestClip: QiStore.latestClip?.text,
            hasFullAccess: hasFullAccess
        )
    }
}
