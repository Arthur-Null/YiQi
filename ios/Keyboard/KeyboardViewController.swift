import UIKit

// C1, C2, C3: iOS 键盘扩展主控制器：连接 librime 雾凇词库、小鹤/全拼切换与跨设备剪贴板同步。
final class KeyboardViewController: UIInputViewController {
    private let topBar = KeyboardTopBar()
    private let keyboardView = KeyboardView()
    private let engine = QiRimeEngine.shared
    private let sync = QiClipboardSync()
    private lazy var dictSync = QiDictSync { [weak self] in self?.engine.syncUserData() ?? false }

    private var currentSnapshot = QiRimeSnapshot(
        committed: "", preedit: "", candidates: [], highlightedIndex: 0,
        isComposing: false, schema: .flypy, asciiMode: false
    )
    private var clipSuggestion: String?
    private var dismissedClipTS: Int64 = 0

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

        // C3: 键盘弹出时连接中转同步剪贴板；若刚收到其他设备复制的文本，立即在候选栏展示并写入系统剪贴板。
        if hasFullAccess {
            sync.onIncomingClip = { [weak self] clip in
                self?.clipSuggestion = clip.text
                self?.refreshUI()
            }
            sync.dict = dictSync
            sync.configure(QiStore.pairCode.flatMap(QiKey.init(pairCode:)))
            sync.syncLocalPasteboardIfNeeded()
        }
        loadRecentCachedClip()
        refreshUI()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        // 屏幕底部边缘的系统手势会延迟按键按下，关闭延迟让底行按键和中间按键一样跟手
        view.window?.gestureRecognizers?.forEach { $0.delaysTouchesBegan = false }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        sync.disconnect()
    }

    override func textDidChange(_ textInput: UITextInput?) {
        super.textDidChange(textInput)
        refreshUI()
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
        topBar.onCloseClipboardSuggestion = { [weak self] in self?.dismissClipSuggestion() }
        topBar.onToggleEmoji = { [weak self] in self?.togglePanel(.emoji) }
        topBar.onToggleClipboardPanel = { [weak self] in self?.togglePanel(.clipboard) }
        topBar.onDismissKeyboard = { [weak self] in self?.dismissKeyboard() }

        keyboardView.onLetter = { [weak self] letter in self?.handleLetter(letter) }
        keyboardView.onDirectText = { [weak self] text in self?.handleDirectText(text) }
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
            self?.textDocumentProxy.adjustTextPosition(byCharacterOffset: delta)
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
        let ageMs = Int64(Date().timeIntervalSince1970 * 1000) - cached.ts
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
        if currentSnapshot.isComposing {
            let snap = engine.commitComposition()
            apply(snap)
        }
        textDocumentProxy.insertText(text)
    }

    private func handleBackspace() {
        if currentSnapshot.isComposing {
            let res = engine.processKey(code: 0xFF08) // XK_BackSpace
            apply(res.snapshot)
            return
        }
        textDocumentProxy.deleteBackward()
    }

    private func handleSpace() {
        if currentSnapshot.isComposing {
            let res = engine.processKey(code: 0x0020) // XK_space
            apply(res.snapshot)
            return
        }
        textDocumentProxy.insertText(" ")
    }

    private func handleReturn() {
        if currentSnapshot.isComposing {
            let snap = engine.commitComposition()
            apply(snap)
            return
        }
        textDocumentProxy.insertText("\n")
    }

    private func selectCandidate(_ idx: Int) {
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

    private func refreshUI() {
        topBar.update(
            snapshot: currentSnapshot,
            clipSuggestion: clipSuggestion,
            expanded: keyboardView.currentPage == .candidates,
            showEmojiTabs: keyboardView.currentPage == .emoji
        )
        keyboardView.configure(
            asciiMode: currentSnapshot.asciiMode,
            schemeTitle: currentSnapshot.schema.title,
            returnLabel: returnKeyLabel,
            showGlobe: needsInputModeSwitchKey,
            candidates: currentSnapshot.candidates,
            hasMoreCandidates: currentSnapshot.hasMoreCandidates,
            latestClip: QiStore.latestClip?.text,
            hasFullAccess: hasFullAccess
        )
    }
}
