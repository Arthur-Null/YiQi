import UIKit

// C2, C3: 键盘顶部栏（42pt，对齐 design/mobile-keyboard.json topBar）：
// 空闲态左侧设置齿轮、中间跨设备同步来的剪贴板气泡（点一下全文上屏，× 关闭）、右侧 [表情, 剪贴板面板, 双/全徽标, 收起]；
// 打字态上方一行精简拼音，下方横向滑动候选（第一候选品牌绿高亮），右侧展开 / 收起更多候选。
final class KeyboardTopBar: UIView {
    var onOpenSettings: (() -> Void)?
    var onToggleScheme: (() -> Void)?
    var onSelectCandidate: ((Int) -> Void)?
    var onToggleExpandCandidates: (() -> Void)?
    var onTapClipboardSuggestion: ((String) -> Void)?
    var onCloseClipboardSuggestion: (() -> Void)?
    var onToggleEmoji: (() -> Void)?
    var onToggleClipboardPanel: (() -> Void)?
    var onDismissKeyboard: (() -> Void)?

    // 空闲态
    private let idleView = UIView()
    private let settingsButton = UIButton(type: .system)
    private let clipPill = UIView()
    private let clipIcon = UIImageView()
    private let clipLabel = UILabel()
    private let clipClose = UIButton(type: .system)
    private let rightTools = UIStackView()
    private let schemeButton = UIButton(type: .custom)
    private let composeSchemeButton = UIButton(type: .custom)

    // 打字态
    private let composeView = UIView()
    private let preeditLabel = UILabel()
    private let candScroll = UIScrollView()
    private let candStack = UIStackView()
    private let expandButton = UIButton(type: .system)

    private var suggestionText: String?
    private var shownCandidates: [QiCandidate] = []
    private var shownHighlight = -1

    override init(frame: CGRect) {
        super.init(frame: frame)
        setupUI()
    }

    required init?(coder: NSCoder) { fatalError() }

    private static func symbol(_ name: String, size: CGFloat = 16) -> UIImage? {
        UIImage(systemName: name, withConfiguration: UIImage.SymbolConfiguration(pointSize: size, weight: .regular))
    }

    private func setupUI() {
        backgroundColor = KeyboardTheme.background
        let h = heightAnchor.constraint(equalToConstant: KeyboardTheme.topBarHeight)
        h.priority = .init(999)
        h.isActive = true

        for v in [idleView, composeView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
            NSLayoutConstraint.activate([
                v.topAnchor.constraint(equalTo: topAnchor),
                v.bottomAnchor.constraint(equalTo: bottomAnchor),
                v.leadingAnchor.constraint(equalTo: leadingAnchor),
                v.trailingAnchor.constraint(equalTo: trailingAnchor),
            ])
        }
        setupIdle()
        setupCompose()
    }

    private func setupIdle() {
        settingsButton.setImage(Self.symbol("gearshape"), for: .normal)
        settingsButton.tintColor = KeyboardTheme.text
        settingsButton.accessibilityLabel = "一炁设置"
        settingsButton.addTarget(self, action: #selector(tapSettings), for: .touchUpInside)

        // C3: 微信风剪贴板气泡：圆角白底卡片 + 绿色剪贴板图标 + 单行预览 + 关闭 ×
        clipPill.backgroundColor = KeyboardTheme.pillBack
        clipPill.layer.cornerRadius = KeyboardTheme.clipboardPillRadius
        clipPill.isHidden = true
        clipPill.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapClipPill)))
        clipIcon.image = Self.symbol("doc.on.clipboard", size: 13)
        clipIcon.tintColor = KeyboardTheme.candidateHighlight
        clipIcon.contentMode = .center
        clipLabel.font = .systemFont(ofSize: 14)
        clipLabel.textColor = KeyboardTheme.text
        clipLabel.lineBreakMode = .byTruncatingTail
        clipClose.setImage(Self.symbol("xmark", size: 11), for: .normal)
        clipClose.tintColor = KeyboardTheme.hint
        clipClose.accessibilityLabel = "关闭剪贴板提示"
        clipClose.addTarget(self, action: #selector(tapClipClose), for: .touchUpInside)
        let pillStack = UIStackView(arrangedSubviews: [clipIcon, clipLabel, clipClose])
        pillStack.axis = .horizontal
        pillStack.alignment = .center
        pillStack.spacing = 6
        pillStack.translatesAutoresizingMaskIntoConstraints = false
        clipPill.addSubview(pillStack)
        NSLayoutConstraint.activate([
            pillStack.leadingAnchor.constraint(equalTo: clipPill.leadingAnchor, constant: 10),
            pillStack.trailingAnchor.constraint(equalTo: clipPill.trailingAnchor, constant: -2),
            pillStack.topAnchor.constraint(equalTo: clipPill.topAnchor),
            pillStack.bottomAnchor.constraint(equalTo: clipPill.bottomAnchor),
            clipIcon.widthAnchor.constraint(equalToConstant: 16),
            clipClose.widthAnchor.constraint(equalToConstant: 28),
            clipClose.heightAnchor.constraint(equalToConstant: 28),
        ])

        let badgeHolder = schemeBadge(schemeButton)

        rightTools.axis = .horizontal
        rightTools.alignment = .center
        rightTools.spacing = 2
        rightTools.addArrangedSubview(iconButton("face.smiling", label: "表情", action: #selector(tapEmoji)))
        rightTools.addArrangedSubview(iconButton("clipboard", label: "剪贴板", action: #selector(tapClipPanel)))
        rightTools.addArrangedSubview(badgeHolder)
        rightTools.addArrangedSubview(iconButton("chevron.down", label: "收起键盘", action: #selector(tapDismiss)))

        for v in [settingsButton, clipPill, rightTools] as [UIView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            idleView.addSubview(v)
        }
        NSLayoutConstraint.activate([
            settingsButton.leadingAnchor.constraint(equalTo: idleView.leadingAnchor, constant: 4),
            settingsButton.centerYAnchor.constraint(equalTo: idleView.centerYAnchor),
            settingsButton.widthAnchor.constraint(equalToConstant: 36),
            settingsButton.heightAnchor.constraint(equalToConstant: 36),

            rightTools.trailingAnchor.constraint(equalTo: idleView.trailingAnchor, constant: -4),
            rightTools.centerYAnchor.constraint(equalTo: idleView.centerYAnchor),

            clipPill.leadingAnchor.constraint(equalTo: settingsButton.trailingAnchor, constant: 4),
            clipPill.trailingAnchor.constraint(lessThanOrEqualTo: rightTools.leadingAnchor, constant: -6),
            clipPill.centerYAnchor.constraint(equalTo: idleView.centerYAnchor),
            clipPill.heightAnchor.constraint(equalToConstant: 32),
        ])
    }

    // C2: 「双 / 全」圆角线框徽标，与安卓 QiBadgeDrawable 一致；空闲态和打字态各一个
    private func schemeBadge(_ button: UIButton) -> UIView {
        button.setTitle("双", for: .normal)
        button.titleLabel?.font = .systemFont(ofSize: 11, weight: .bold)
        button.setTitleColor(KeyboardTheme.text, for: .normal)
        button.layer.cornerRadius = 4.5
        button.layer.borderWidth = 1.4
        button.accessibilityLabel = "切换小鹤双拼 / 全拼"
        button.addTarget(self, action: #selector(tapScheme), for: .touchUpInside)
        let holder = UIView()
        holder.addSubview(button)
        button.translatesAutoresizingMaskIntoConstraints = false
        holder.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            holder.widthAnchor.constraint(equalToConstant: 36),
            holder.heightAnchor.constraint(equalToConstant: 36),
            button.centerXAnchor.constraint(equalTo: holder.centerXAnchor),
            button.centerYAnchor.constraint(equalTo: holder.centerYAnchor),
            button.widthAnchor.constraint(equalToConstant: 20),
            button.heightAnchor.constraint(equalToConstant: 20),
        ])
        holder.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapScheme)))
        return holder
    }

    private func setupCompose() {
        composeView.isHidden = true

        preeditLabel.font = .systemFont(ofSize: 12)
        preeditLabel.textColor = KeyboardTheme.hint
        preeditLabel.translatesAutoresizingMaskIntoConstraints = false

        candScroll.showsHorizontalScrollIndicator = false
        KeyboardTheme.disableEdgeEffects(candScroll)
        candScroll.translatesAutoresizingMaskIntoConstraints = false
        candStack.axis = .horizontal
        candStack.alignment = .center
        candStack.spacing = 2
        candStack.translatesAutoresizingMaskIntoConstraints = false
        candScroll.addSubview(candStack)

        expandButton.setImage(Self.symbol("chevron.down", size: 14), for: .normal)
        expandButton.tintColor = KeyboardTheme.text
        expandButton.accessibilityLabel = "展开更多候选"
        expandButton.translatesAutoresizingMaskIntoConstraints = false
        expandButton.addTarget(self, action: #selector(tapExpand), for: .touchUpInside)

        // 打字途中也能点「双 / 全」：切换后正在输入的拼音按新方案重新出词
        let composeBadge = schemeBadge(composeSchemeButton)

        composeView.addSubview(preeditLabel)
        composeView.addSubview(candScroll)
        composeView.addSubview(composeBadge)
        composeView.addSubview(expandButton)
        NSLayoutConstraint.activate([
            preeditLabel.leadingAnchor.constraint(equalTo: composeView.leadingAnchor, constant: 12),
            preeditLabel.trailingAnchor.constraint(lessThanOrEqualTo: composeBadge.leadingAnchor, constant: -4),
            preeditLabel.topAnchor.constraint(equalTo: composeView.topAnchor, constant: 1),
            preeditLabel.heightAnchor.constraint(equalToConstant: 14),

            candScroll.leadingAnchor.constraint(equalTo: composeView.leadingAnchor, constant: 4),
            candScroll.topAnchor.constraint(equalTo: preeditLabel.bottomAnchor),
            candScroll.bottomAnchor.constraint(equalTo: composeView.bottomAnchor),
            candScroll.trailingAnchor.constraint(equalTo: composeBadge.leadingAnchor, constant: -2),

            composeBadge.trailingAnchor.constraint(equalTo: expandButton.leadingAnchor),
            composeBadge.centerYAnchor.constraint(equalTo: composeView.centerYAnchor),

            candStack.leadingAnchor.constraint(equalTo: candScroll.contentLayoutGuide.leadingAnchor),
            candStack.trailingAnchor.constraint(equalTo: candScroll.contentLayoutGuide.trailingAnchor),
            candStack.topAnchor.constraint(equalTo: candScroll.contentLayoutGuide.topAnchor),
            candStack.bottomAnchor.constraint(equalTo: candScroll.contentLayoutGuide.bottomAnchor),
            candStack.heightAnchor.constraint(equalTo: candScroll.frameLayoutGuide.heightAnchor),

            expandButton.trailingAnchor.constraint(equalTo: composeView.trailingAnchor, constant: -4),
            expandButton.centerYAnchor.constraint(equalTo: composeView.centerYAnchor),
            expandButton.widthAnchor.constraint(equalToConstant: 36),
            expandButton.heightAnchor.constraint(equalToConstant: 36),
        ])
    }

    private func iconButton(_ sfName: String, label: String, action: Selector) -> UIButton {
        let b = UIButton(type: .system)
        b.setImage(Self.symbol(sfName), for: .normal)
        b.tintColor = KeyboardTheme.text
        b.accessibilityLabel = label
        b.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            b.widthAnchor.constraint(equalToConstant: 36),
            b.heightAnchor.constraint(equalToConstant: 36),
        ])
        b.addTarget(self, action: action, for: .touchUpInside)
        return b
    }

    private func refreshBadgeBorders() {
        let c = KeyboardTheme.text.resolvedColor(with: traitCollection).cgColor
        schemeButton.layer.borderColor = c
        composeSchemeButton.layer.borderColor = c
    }

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
        super.traitCollectionDidChange(previous)
        refreshBadgeBorders()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        refreshBadgeBorders()
    }

    func update(snapshot: QiRimeSnapshot, clipSuggestion: String?, expanded: Bool) {
        let badge = snapshot.schema == .flypy ? "双" : "全"
        schemeButton.setTitle(badge, for: .normal)
        composeSchemeButton.setTitle(badge, for: .normal)

        suggestionText = clipSuggestion
        if let s = clipSuggestion, !s.isEmpty {
            let clean = s.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
            clipLabel.text = clean.count > 24 ? String(clean.prefix(24)) + "…" : clean
            clipPill.isHidden = false
        } else {
            clipPill.isHidden = true
        }

        let composing = snapshot.isComposing
        idleView.isHidden = composing
        composeView.isHidden = !composing
        preeditLabel.text = snapshot.preedit

        expandButton.setImage(Self.symbol(expanded ? "chevron.up" : "chevron.down", size: 14), for: .normal)
        expandButton.accessibilityLabel = expanded ? "收起候选" : "展开更多候选"

        guard snapshot.candidates != shownCandidates || snapshot.highlightedIndex != shownHighlight else { return }
        shownCandidates = snapshot.candidates
        shownHighlight = snapshot.highlightedIndex
        candStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for (idx, cand) in snapshot.candidates.enumerated() {
            let b = UIButton(type: .custom)
            let hl = idx == snapshot.highlightedIndex
            let title = NSMutableAttributedString(string: cand.text, attributes: [
                .font: UIFont.systemFont(ofSize: 18, weight: hl ? .medium : .regular),
                .foregroundColor: hl ? KeyboardTheme.candidateHighlight : KeyboardTheme.text,
            ])
            if !cand.comment.isEmpty {
                title.append(NSAttributedString(string: " " + cand.comment, attributes: [
                    .font: UIFont.systemFont(ofSize: 12),
                    .foregroundColor: KeyboardTheme.hint,
                ]))
            }
            b.setAttributedTitle(title, for: .normal)
            b.contentEdgeInsets = UIEdgeInsets(top: 2, left: 10, bottom: 2, right: 10)
            b.tag = idx
            b.addTarget(self, action: #selector(tapCand(_:)), for: .touchUpInside)
            candStack.addArrangedSubview(b)
        }
        candScroll.setContentOffset(.zero, animated: false)
    }

    @objc private func tapSettings() { onOpenSettings?() }
    @objc private func tapScheme() { onToggleScheme?() }
    @objc private func tapClipPill() {
        if let s = suggestionText { onTapClipboardSuggestion?(s) }
    }
    @objc private func tapClipClose() { onCloseClipboardSuggestion?() }
    @objc private func tapEmoji() { onToggleEmoji?() }
    @objc private func tapClipPanel() { onToggleClipboardPanel?() }
    @objc private func tapDismiss() { onDismissKeyboard?() }
    @objc private func tapExpand() { onToggleExpandCandidates?() }
    @objc private func tapCand(_ sender: UIButton) { onSelectCandidate?(sender.tag) }
}
