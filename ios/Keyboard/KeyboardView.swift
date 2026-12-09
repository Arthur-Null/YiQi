import UIKit

// C6: 单个按键：圆角 6pt、底部 1pt 阴影；按下只换底色，标签 / 图标原地刷新，不重建视图。
final class KeyCell: UIView {
    let spec: KeySpec
    let mainLabel = UILabel()
    let hintLabel = UILabel()
    private let iconView = UIImageView()
    private(set) var icon: KeyIcon?

    var pressed = false { didSet { if pressed != oldValue { updateBackground() } } }
    var enabled = true { didSet { alpha = enabled ? 1 : 0.45 } }

    init(spec: KeySpec) {
        self.spec = spec
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        layer.cornerRadius = KeyboardTheme.keyCornerRadius
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOffset = CGSize(width: 0, height: 1)
        layer.shadowOpacity = 0.13
        layer.shadowRadius = 0

        mainLabel.textAlignment = .center
        mainLabel.adjustsFontSizeToFitWidth = true
        mainLabel.minimumScaleFactor = 0.6
        hintLabel.textAlignment = .center
        hintLabel.font = .systemFont(ofSize: 9)
        hintLabel.textColor = KeyboardTheme.hint
        iconView.contentMode = .center
        addSubview(mainLabel)
        addSubview(hintLabel)
        addSubview(iconView)

        let textColor = spec.style == .accent ? KeyboardTheme.accentText : KeyboardTheme.text
        mainLabel.textColor = textColor
        iconView.tintColor = textColor
        switch spec.action {
        case .letter: mainLabel.font = .systemFont(ofSize: 20)
        case .text: mainLabel.font = .systemFont(ofSize: spec.style == .fn ? 17 : 19)
        default: mainLabel.font = .systemFont(ofSize: 15, weight: .medium)
        }
        mainLabel.text = spec.label
        setIcon(spec.icon)
        updateBackground()
    }

    required init?(coder: NSCoder) { fatalError() }

    func setIcon(_ newIcon: KeyIcon?) {
        guard newIcon != icon || iconView.image == nil else { return }
        icon = newIcon
        iconView.image = newIcon.flatMap { KeyIcons.image($0, size: 24) }
        iconView.isHidden = newIcon == nil
    }

    func setHint(_ text: String?) {
        hintLabel.text = text
        hintLabel.isHidden = text?.isEmpty ?? true
        setNeedsLayout()
    }

    private func updateBackground() {
        switch spec.style {
        case .normal: backgroundColor = pressed ? KeyboardTheme.keyHighlight : KeyboardTheme.keyBack
        case .fn: backgroundColor = pressed ? KeyboardTheme.fnHighlight : KeyboardTheme.fnBack
        case .accent: backgroundColor = pressed ? KeyboardTheme.accentHighlight : KeyboardTheme.accentBack
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        layer.shadowPath = UIBezierPath(roundedRect: bounds, cornerRadius: KeyboardTheme.keyCornerRadius).cgPath
        iconView.frame = bounds
        if hintLabel.isHidden {
            mainLabel.frame = bounds.insetBy(dx: 2, dy: 0)
        } else {
            hintLabel.frame = CGRect(x: 0, y: 2, width: bounds.width, height: 11)
            mainLabel.frame = CGRect(x: 2, y: 8, width: bounds.width - 4, height: bounds.height - 9)
        }
    }
}

// C6: 一页按键网格，按 mobile-keyboard.json 的百分比宽度逐行排布；行间空隙与按键间隙也归属最近按键，方便盲打。
final class KeyGridView: UIView {
    private(set) var cellRows: [[KeyCell]] = []
    private var rows: [[RowItem]] = []
    private var rowFrames: [CGRect] = []

    var cells: [KeyCell] { cellRows.flatMap { $0 } }

    func setRows(_ newRows: [[RowItem]]) {
        cells.forEach { $0.removeFromSuperview() }
        rows = newRows
        cellRows = newRows.map { row in
            row.compactMap { item -> KeyCell? in
                guard case .key(let spec) = item else { return nil }
                let c = KeyCell(spec: spec)
                addSubview(c)
                return c
            }
        }
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let n = CGFloat(max(rows.count, 1))
        let vGap = KeyboardTheme.verticalGap
        let hGap = KeyboardTheme.horizontalGap
        let rowH = (bounds.height - vGap * (n - 1)) / n
        rowFrames = []
        for (ri, row) in rows.enumerated() {
            let y = CGFloat(ri) * (rowH + vGap)
            rowFrames.append(CGRect(x: 0, y: y - vGap / 2, width: bounds.width, height: rowH + vGap))
            var x: CGFloat = 0
            var ci = 0
            for item in row {
                let w = bounds.width * item.width / 100
                if case .key = item {
                    cellRows[ri][ci].frame = CGRect(x: x + hGap / 2, y: y, width: w - hGap, height: rowH).integral
                    ci += 1
                }
                x += w
            }
        }
    }

    func cell(at p: CGPoint) -> KeyCell? {
        guard !rowFrames.isEmpty, bounds.insetBy(dx: -4, dy: -12).contains(p) else { return nil }
        var ri = rowFrames.firstIndex { p.y < $0.maxY } ?? rowFrames.count - 1
        ri = max(0, min(ri, cellRows.count - 1))
        return cellRows[ri].min { abs($0.frame.midX - p.x) - $0.frame.width / 2 < abs($1.frame.midX - p.x) - $1.frame.width / 2 }
    }
}

// C6: 表情面板：格子无底色，按屏宽等分列宽，点一下即上屏。
final class EmojiPanel: UIScrollView {
    var onPick: ((String) -> Void)?
    private var labels: [UILabel] = []

    static let emojis: [String] = [
        "😀", "😃", "😄", "😁", "😆", "😅", "🤣", "😂",
        "🙂", "🙃", "😉", "😊", "😇", "🥰", "😍", "🤩",
        "😘", "😗", "😋", "😛", "😜", "🤪", "😝", "🤗",
        "🤭", "🤫", "🤔", "🤐", "🤨", "😐", "😑", "😶",
        "😏", "😒", "🙄", "😬", "😌", "😔", "😪", "😴",
        "😷", "🤒", "🤕", "🤢", "🤮", "🥵", "🥶", "😵",
        "🤯", "🤠", "🥳", "😎", "🤓", "🧐", "😕", "😟",
        "🙁", "😮", "😯", "😲", "😳", "🥺", "😦", "😨",
        "😰", "😥", "😢", "😭", "😱", "😖", "😣", "😞",
        "👍", "👎", "👏", "🙌", "🤝", "🙏", "💪", "👌",
        "❤️", "🧡", "💛", "💚", "💙", "💜", "🖤", "✨",
        "🎉", "🔥", "💯", "✅", "❌", "⭐", "🌙", "☀️",
    ]

    override init(frame: CGRect) {
        super.init(frame: frame)
        showsVerticalScrollIndicator = false
        KeyboardTheme.disableEdgeEffects(self)
        for e in Self.emojis {
            let l = UILabel()
            l.text = e
            l.font = .systemFont(ofSize: 27)
            l.textAlignment = .center
            addSubview(l)
            labels.append(l)
        }
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tap(_:))))
    }

    required init?(coder: NSCoder) { fatalError() }

    private var columns: Int { max(7, Int(bounds.width / 46)) }
    private let rowHeight: CGFloat = 44

    override func layoutSubviews() {
        super.layoutSubviews()
        let cols = columns
        let w = bounds.width / CGFloat(cols)
        for (i, l) in labels.enumerated() {
            l.frame = CGRect(x: CGFloat(i % cols) * w, y: CGFloat(i / cols) * rowHeight, width: w, height: rowHeight)
        }
        let rowsCount = (labels.count + cols - 1) / cols
        contentSize = CGSize(width: bounds.width, height: CGFloat(rowsCount) * rowHeight)
    }

    @objc private func tap(_ gr: UITapGestureRecognizer) {
        let p = gr.location(in: self)
        let cols = columns
        let idx = Int(p.y / rowHeight) * cols + Int(p.x / (bounds.width / CGFloat(cols)))
        guard idx >= 0, idx < Self.emojis.count else { return }
        onPick?(Self.emojis[idx])
    }
}

enum ShiftState { case off, once, locked }

// C2, C3, C6: 微信输入法风格 26 键 / 数字符号 / 九宫格数字 / 全符号 / 表情 / 剪贴板 / 展开候选面板，
// 布局与交互逐项对齐安卓基准（design/mobile-keyboard.json）。所有按键的触摸由本视图统一处理：
// 点击、长按出副符号、退格连删、字母键与空格键左右滑动移光标、快速连打时前一键立即上屏。
final class KeyboardView: UIView {
    var onLetter: ((String) -> Void)?
    var onDirectText: ((String) -> Void)?
    var onBackspace: (() -> Void)?
    var onSpace: (() -> Void)?
    var onReturn: (() -> Void)?
    var onToggleLang: (() -> Void)?
    var onSelectCandidate: ((Int) -> Void)?
    var onRefreshClipboard: (() -> Void)?
    var onPasteClipboard: (() -> Void)?
    var onMoveCursor: ((Int) -> Void)?
    /// 地球键使用系统标准做法：透明按钮把所有触摸事件交给 handleInputModeList(from:with:)
    var globeTarget: (target: AnyObject, action: Selector)? { didSet { installGlobeButton() } }
    var onPageChange: ((KeyboardPage) -> Void)?
    var canSlideCursor: () -> Bool = { true }

    private(set) var currentPage: KeyboardPage = .qwerty
    private var previousPage: KeyboardPage = .qwerty
    private(set) var shiftState: ShiftState = .off
    private var lastShiftTap: CFTimeInterval = 0

    private var asciiMode = false
    private var schemeTitle = "小鹤双拼"
    private var returnLabel = "换行"
    private var showGlobe = false
    private var candidates: [QiCandidate] = []
    private var latestClip: String?
    private var hasFullAccess = true

    private let content = UIView()
    private var grids: [KeyboardPage: KeyGridView] = [:]
    private let panelBody = UIView()
    private let panelFooter = KeyGridView()
    private let emojiPanel = EmojiPanel()
    private let clipCard = UIView()
    private let clipLabel = UILabel()
    private let candScroll = UIScrollView()
    private var candButtons: [UIButton] = []

    private final class TouchState {
        var cell: KeyCell?
        let start: CGPoint
        var lastSlideX: CGFloat
        var sliding = false
        var consumed = false
        var longPressTimer: Timer?

        init(cell: KeyCell?, start: CGPoint) {
            self.cell = cell
            self.start = start
            lastSlideX = start.x
        }
    }

    private var touchStates: [ObjectIdentifier: TouchState] = [:]
    private var repeatTimer: Timer?
    private let haptic = UIImpactFeedbackGenerator(style: .light)
    private let slideHaptic = UISelectionFeedbackGenerator()

    static let contentInsets = UIEdgeInsets(top: 6, left: 2.5, bottom: 6, right: 2.5)
    static var preferredHeight: CGFloat {
        contentInsets.top + contentInsets.bottom + KeyboardTheme.keyHeight * 4 + KeyboardTheme.verticalGap * 3
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = KeyboardTheme.background
        isMultipleTouchEnabled = true
        content.isMultipleTouchEnabled = true
        addSubview(content)

        let h = heightAnchor.constraint(equalToConstant: Self.preferredHeight)
        h.priority = .init(999)
        h.isActive = true

        for page in [KeyboardPage.qwerty, .digits, .number, .symbols] {
            let g = KeyGridView()
            g.isMultipleTouchEnabled = true
            g.setRows(KeyboardLayout.rows(for: page, showGlobe: false))
            g.isHidden = page != .qwerty
            content.addSubview(g)
            grids[page] = g
        }

        panelBody.isHidden = true
        panelFooter.isHidden = true
        content.addSubview(panelBody)
        content.addSubview(panelFooter)

        emojiPanel.onPick = { [weak self] e in
            self?.haptic.impactOccurred()
            self?.onDirectText?(e)
        }
        panelBody.addSubview(emojiPanel)

        clipCard.backgroundColor = KeyboardTheme.pillBack
        clipCard.layer.cornerRadius = 12
        clipLabel.numberOfLines = 0
        clipLabel.font = .systemFont(ofSize: 15)
        clipLabel.lineBreakMode = .byTruncatingTail
        clipCard.addSubview(clipLabel)
        panelBody.addSubview(clipCard)

        candScroll.showsVerticalScrollIndicator = false
        KeyboardTheme.disableEdgeEffects(candScroll)
        panelBody.addSubview(candScroll)

        refreshDynamic()
    }

    required init?(coder: NSCoder) { fatalError() }

    // MARK: - 状态

    func setPage(_ p: KeyboardPage) {
        guard p != currentPage else { return }
        cancelAllTouches()
        if currentPage.isKeyGrid { previousPage = currentPage }
        currentPage = p
        for (page, g) in grids { g.isHidden = page != p }
        let isPanel = !p.isKeyGrid
        panelBody.isHidden = !isPanel
        panelFooter.isHidden = !isPanel
        emojiPanel.isHidden = p != .emoji
        clipCard.isHidden = p != .clipboard
        candScroll.isHidden = p != .candidates
        if isPanel {
            panelFooter.setRows([p == .clipboard ? KeyboardLayout.clipboardFooter : KeyboardLayout.panelFooter])
            if p == .clipboard { refreshClipboardPanel() }
            if p == .candidates { rebuildCandidates() }
            if p == .emoji { emojiPanel.setContentOffset(.zero, animated: false) }
        }
        refreshDynamic()
        setNeedsLayout()
        onPageChange?(p)
    }

    /// 回到进入面板前的按键页（表情 / 剪贴板 / 候选面板的「←」）。
    func closePanel() { setPage(previousPage) }

    func configure(asciiMode: Bool, schemeTitle: String, returnLabel: String, showGlobe: Bool,
                   candidates: [QiCandidate], latestClip: String?, hasFullAccess: Bool) {
        if self.showGlobe != showGlobe {
            self.showGlobe = showGlobe
            grids[.qwerty]?.setRows(KeyboardLayout.qwerty(showGlobe: showGlobe))
            installGlobeButton()
        }
        let candChanged = self.candidates != candidates
        let clipChanged = self.latestClip != latestClip || self.hasFullAccess != hasFullAccess
        self.asciiMode = asciiMode
        self.schemeTitle = schemeTitle
        self.returnLabel = returnLabel
        self.candidates = candidates
        self.latestClip = latestClip
        self.hasFullAccess = hasFullAccess
        if currentPage == .candidates && candChanged { rebuildCandidates() }
        if currentPage == .clipboard && clipChanged { refreshClipboardPanel() }
        refreshDynamic()
    }

    /// 只原地改标签 / 图标，避免 Shift、中英、方案切换时整页重建造成闪烁。
    private func refreshDynamic() {
        let visible = (grids[currentPage].map { [$0] } ?? []) + (currentPage.isKeyGrid ? [] : [panelFooter])
        for g in visible {
            for c in g.cells { refresh(c) }
        }
    }

    private func refresh(_ c: KeyCell) {
        let s = c.spec
        switch s.action {
        case .letter:
            c.setHint(s.hint)
        case .text:
            c.mainLabel.text = asciiMode ? (s.asciiLabel ?? s.label) : s.label
            c.setHint(asciiMode ? (s.asciiHint ?? s.hint) : s.hint)
        case .shift:
            c.setIcon(shiftState == .off ? .shift : (shiftState == .once ? .shiftOnce : .shiftLock))
        case .space:
            if s.label.isEmpty {
                // C2: 空格键中间以浅色小字显示当前输入方案
                c.mainLabel.text = asciiMode ? "英文" : schemeTitle
                c.mainLabel.font = .systemFont(ofSize: 13)
                c.mainLabel.textColor = KeyboardTheme.hint
            }
        case .toggleAscii:
            c.mainLabel.text = asciiMode ? "英" : "中"
        case .returnKey:
            c.mainLabel.text = returnLabel
        case .command("paste"):
            c.enabled = hasFullAccess && !(latestClip?.isEmpty ?? true)
        default:
            break
        }
    }

    private func installGlobeButton() {
        guard let cell = grids[.qwerty]?.cells.first(where: { $0.spec.action == .globe }),
              let globeTarget, cell.subviews.allSatisfy({ !($0 is UIButton) }) else { return }
        let b = UIButton(type: .custom)
        b.frame = cell.bounds
        b.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        b.accessibilityLabel = "切换输入法"
        b.addTarget(globeTarget.target, action: globeTarget.action, for: .allTouchEvents)
        b.addAction(UIAction { [weak cell] _ in cell?.pressed = true }, for: .touchDown)
        b.addAction(UIAction { [weak cell] _ in cell?.pressed = false }, for: [.touchUpInside, .touchUpOutside, .touchCancel])
        cell.isUserInteractionEnabled = true
        cell.addSubview(b)
    }

    // MARK: - 布局

    override func layoutSubviews() {
        super.layoutSubviews()
        content.frame = bounds.inset(by: Self.contentInsets)
        let b = content.bounds
        for g in grids.values { g.frame = b }
        let rowH = KeyboardTheme.keyHeight
        let footerH = min(rowH, (b.height - KeyboardTheme.verticalGap * 3) / 4)
        panelFooter.frame = CGRect(x: 0, y: b.height - footerH, width: b.width, height: footerH)
        panelBody.frame = CGRect(x: 0, y: 0, width: b.width, height: b.height - footerH - KeyboardTheme.verticalGap)
        let pb = panelBody.bounds
        emojiPanel.frame = pb
        candScroll.frame = pb
        clipCard.frame = pb.insetBy(dx: KeyboardTheme.horizontalGap / 2, dy: 0)
        let textArea = clipCard.bounds.insetBy(dx: 14, dy: 12)
        let fit = clipLabel.sizeThatFits(CGSize(width: textArea.width, height: .greatestFiniteMagnitude))
        clipLabel.frame = CGRect(x: textArea.minX, y: textArea.minY, width: textArea.width, height: min(fit.height, textArea.height))
        layoutCandidates()
    }

    // MARK: - 面板内容

    private func refreshClipboardPanel() {
        if !hasFullAccess {
            clipLabel.text = "请在系统设置 → 键盘 → 一炁输入法中开启「允许完全访问」，即可同步其他设备复制的文字。"
            clipLabel.textColor = KeyboardTheme.hint
        } else if let text = latestClip, !text.isEmpty {
            clipLabel.text = text
            clipLabel.textColor = KeyboardTheme.text
        } else {
            clipLabel.text = "暂无同步剪贴板内容。在其他设备复制文字后，这里会立即显示。"
            clipLabel.textColor = KeyboardTheme.hint
        }
        setNeedsLayout()
        refreshDynamic()
    }

    private func rebuildCandidates() {
        candButtons.forEach { $0.removeFromSuperview() }
        candButtons = candidates.enumerated().map { idx, c in
            let b = UIButton(type: .custom)
            b.setTitle(c.text, for: .normal)
            b.setTitleColor(idx == 0 ? KeyboardTheme.candidateHighlight : KeyboardTheme.text, for: .normal)
            b.titleLabel?.font = .systemFont(ofSize: 18, weight: idx == 0 ? .medium : .regular)
            b.titleLabel?.adjustsFontSizeToFitWidth = true
            b.titleLabel?.minimumScaleFactor = 0.6
            b.backgroundColor = KeyboardTheme.keyBack
            b.layer.cornerRadius = KeyboardTheme.keyCornerRadius
            b.addAction(UIAction { [weak self] _ in
                self?.haptic.impactOccurred()
                self?.onSelectCandidate?(idx)
            }, for: .touchUpInside)
            candScroll.addSubview(b)
            return b
        }
        candScroll.setContentOffset(.zero, animated: false)
        layoutCandidates()
    }

    private func layoutCandidates() {
        let cols = 4
        let gap = KeyboardTheme.horizontalGap
        let w = candScroll.bounds.width / CGFloat(cols)
        let h: CGFloat = 40
        for (i, b) in candButtons.enumerated() {
            b.frame = CGRect(x: CGFloat(i % cols) * w + gap / 2, y: CGFloat(i / cols) * (h + gap), width: w - gap, height: h)
        }
        let rowsCount = (candButtons.count + cols - 1) / cols
        candScroll.contentSize = CGSize(width: candScroll.bounds.width, height: CGFloat(rowsCount) * (h + gap))
    }

    // MARK: - 触摸

    private var activeGrid: KeyGridView? {
        currentPage.isKeyGrid ? grids[currentPage] : panelFooter
    }

    private func cell(at p: CGPoint) -> KeyCell? {
        guard let g = activeGrid else { return nil }
        if !currentPage.isKeyGrid && panelBody.frame.contains(content.convert(p, from: self)) { return nil }
        return g.cell(at: g.convert(p, from: self))
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        for t in touches {
            // 快速连打：新手指落下时，上一根还没抬起的手指对应的按键立即生效
            for st in touchStates.values where !st.consumed && !st.sliding {
                st.longPressTimer?.invalidate()
                st.consumed = true
                st.cell?.pressed = false
                if let c = st.cell { fire(c) }
            }
            let loc = t.location(in: self)
            let c = cell(at: loc)
            let st = TouchState(cell: c, start: loc)
            touchStates[ObjectIdentifier(t)] = st
            guard let c else { continue }
            c.pressed = true
            haptic.impactOccurred()
            switch c.spec.action {
            case .backspace:
                st.consumed = true
                startBackspaceRepeat()
            case .globe:
                st.consumed = true
            default:
                scheduleLongPress(st)
            }
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        for t in touches {
            guard let st = touchStates[ObjectIdentifier(t)] else { continue }
            let loc = t.location(in: self)
            if st.consumed && !st.sliding { continue }
            if !st.sliding, let c = st.cell, c.spec.slidesCursor, abs(loc.x - st.start.x) > 16, canSlideCursor() {
                // C3 体验：字母键 / 空格键左右滑动平滑移动光标
                st.sliding = true
                st.longPressTimer?.invalidate()
                st.lastSlideX = loc.x
                c.pressed = false
            }
            if st.sliding {
                let step: CGFloat = 9
                let delta = Int((loc.x - st.lastSlideX) / step)
                if delta != 0 {
                    onMoveCursor?(delta)
                    st.lastSlideX += CGFloat(delta) * step
                    slideHaptic.selectionChanged()
                }
                continue
            }
            let c = cell(at: loc)
            if c !== st.cell {
                st.cell?.pressed = false
                st.longPressTimer?.invalidate()
                st.cell = c
                c?.pressed = true
                if c != nil { scheduleLongPress(st) }
            }
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        finish(touches, event: event, fireKeys: true)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        finish(touches, event: event, fireKeys: false)
    }

    private func finish(_ touches: Set<UITouch>, event: UIEvent?, fireKeys: Bool) {
        for t in touches {
            guard let st = touchStates.removeValue(forKey: ObjectIdentifier(t)) else { continue }
            st.longPressTimer?.invalidate()
            st.cell?.pressed = false
            switch st.cell?.spec.action {
            case .backspace?:
                if !touchStates.values.contains(where: { $0.cell?.spec.action == .backspace }) { stopBackspaceRepeat() }
            default:
                if fireKeys && !st.consumed && !st.sliding, let c = st.cell { fire(c) }
            }
        }
    }

    private func cancelAllTouches() {
        for st in touchStates.values {
            st.longPressTimer?.invalidate()
            st.cell?.pressed = false
            st.consumed = true
        }
        stopBackspaceRepeat()
    }

    private func longPressText(_ c: KeyCell) -> String? {
        asciiMode ? (c.spec.asciiHint ?? c.spec.hint) : c.spec.hint
    }

    private func scheduleLongPress(_ st: TouchState) {
        guard let c = st.cell, let text = longPressText(c), !text.isEmpty else { return }
        st.longPressTimer = Timer.scheduledTimer(withTimeInterval: KeyboardTheme.longPress, repeats: false) { [weak self, weak st] _ in
            guard let self, let st, !st.consumed, !st.sliding else { return }
            st.consumed = true
            self.haptic.impactOccurred()
            self.onDirectText?(text)
        }
    }

    private func startBackspaceRepeat() {
        onBackspace?()
        repeatTimer?.invalidate()
        repeatTimer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: false) { [weak self] _ in
            self?.repeatTimer = Timer.scheduledTimer(withTimeInterval: 0.08, repeats: true) { [weak self] _ in
                self?.onBackspace?()
            }
        }
    }

    private func stopBackspaceRepeat() {
        repeatTimer?.invalidate()
        repeatTimer = nil
    }

    private func fire(_ c: KeyCell) {
        switch c.spec.action {
        case .letter(let ch):
            onLetter?(shiftState == .off ? ch : ch.uppercased())
            if shiftState == .once {
                shiftState = .off
                refreshDynamic()
            }
        case .text(let t):
            onDirectText?(asciiMode ? (c.spec.asciiText ?? t) : t)
        case .shift:
            // 三态 Shift：单击单次大写，400ms 内双击锁定大写，再点取消；不改变按键底色
            let now = CACurrentMediaTime()
            switch shiftState {
            case .off: shiftState = .once
            case .once: shiftState = now - lastShiftTap < 0.4 ? .locked : .off
            case .locked: shiftState = .off
            }
            lastShiftTap = now
            refreshDynamic()
        case .space: onSpace?()
        case .returnKey: onReturn?()
        case .toggleAscii: onToggleLang?()
        case .page(let p): setPage(p)
        case .previousPage: closePanel()
        case .command("sync"): onRefreshClipboard?()
        case .command("paste"): if c.enabled { onPasteClipboard?() }
        case .backspace, .globe, .command: break
        }
    }
}
