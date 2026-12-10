import UIKit

// C6: 微信风分类表情面板（design/tokens.json mobileKeyboard.emojiPanel，AUDIT 第 5 节）：
// 顶栏换成「最近 / Emoji / 颜文字 / 符号」四个主标签；主体竖向网格 4 个完整行（40pt 行高，上下共留白 11pt）；
// 底部 44pt 导航栏：← 返回 | 可横滑的子分类 | 空格 | 退格。键盘总高保持 257pt 不跳动。
// 所有颜色都是动态色，系统浅 / 深色切换时标签、网格、底栏实时刷新。

enum EmojiTab: Int, CaseIterable {
    case recent, emoji, kaomoji, symbol

    var title: String {
        switch self {
        case .recent: return "最近"
        case .emoji: return "Emoji"
        case .kaomoji: return "颜文字"
        case .symbol: return "符号"
        }
    }
}

struct EmojiSection {
    var title: String
    var icon: String?
    var items: [String]
}

enum EmojiCatalog {
    /// Emoji 八个子分类（与 EmojiData.raw 顺序一致）及底栏图标。
    private static let emojiMeta: [(String, String?)] = [
        ("笑脸人物", nil), ("动物自然", "leaf"), ("食物饮料", "fork.knife"), ("活动", "sportscourt"),
        ("旅行地点", "car"), ("物品", "lightbulb"), ("符号", "heart"), ("旗帜", "flag"),
    ]

    /// 只保留当前系统能显示的表情版本，避免新表情在旧系统上显示成方块。
    private static func supported(_ version: String) -> Bool {
        switch version {
        case "15.0": if #available(iOS 16.4, *) { return true } else { return false }
        case "15.1": if #available(iOS 17.4, *) { return true } else { return false }
        case "16.0": if #available(iOS 18.4, *) { return true } else { return false }
        default: return true
        }
    }

    static let emoji: [EmojiSection] = zip(emojiMeta, EmojiData.raw).map { meta, chunks in
        let items = chunks.filter { supported($0.0) }.flatMap { $0.1.split(separator: " ").map(String.init) }
        return EmojiSection(title: meta.0, icon: meta.1, items: items)
    }

    static let kaomoji: [EmojiSection] = [
        EmojiSection(title: "开心", items: [
            "(＾▽＾)", "(๑•̀ㅂ•́)و✧", "(≧∇≦)ﾉ", "ヾ(≧▽≦*)o", "(*^▽^*)", "(｡♥‿♥｡)", "(✿◠‿◠)", "o(*￣▽￣*)ブ",
            "(￣▽￣)~*", "٩(◕‿◕｡)۶", "(๑˃ᴗ˂)ﻭ", "(〃'▽'〃)", "(=^･ω･^=)", "(o゜▽゜)o☆", "\\(^o^)/", "(*≧ω≦)",
            "(ﾉ◕ヮ◕)ﾉ*:･ﾟ✧", "(●'◡'●)", "(｡･ω･｡)", "ε=ε=(ノ≧∇≦)ノ", "(￣︶￣)↗", "ヽ(✿ﾟ▽ﾟ)ノ", "(☆▽☆)", "(•‾⌣‾•)",
        ]),
        EmojiSection(title: "难过", items: [
            "(╥﹏╥)", "(T_T)", "(；´д｀)ゞ", "(ಥ_ಥ)", "(｡•́︿•̀｡)", "(っ˘̩╭╮˘̩)っ", "(´；ω；`)", "o(╥﹏╥)o",
            "(＞﹏＜)", "(ノへ￣、)", "(╯︵╰,)", "(´-ω-`)", "(｡ŏ﹏ŏ)", "(;﹏;)", "(ㄒoㄒ)", "(；へ：)",
            "_(:з」∠)_", "(￣_￣|||)", "(´°̥̥̥̥̥̥̥̥ω°̥̥̥̥̥̥̥̥｀)", "(-_-;)",
        ]),
        EmojiSection(title: "惊讶", items: [
            "(⊙_⊙)", "Σ(っ °Д °;)っ", "(°ロ°)!", "(⊙ˍ⊙)", "w(ﾟДﾟ)w", "(ﾟДﾟ*)ﾉ", "∑(O_O;)", "(・_・;)",
            "(°o°)", "(○´･д･)ﾉ", "(⊙o⊙)？", "Σ(ﾟдﾟ)", "(ﾟoﾟ;)", "(*ﾟーﾟ)", "(O_O)", "щ(ﾟДﾟщ)",
        ]),
        EmojiSection(title: "动作", items: [
            "(づ｡◕‿‿◕｡)づ", "(╯°□°）╯︵ ┻━┻", "┬─┬ノ( º _ ºノ)", "(ง •_•)ง", "¯\\_(ツ)_/¯", "(｀・ω・´)ゞ", "( ˘▽˘)っ♨", "(*・ω・)ﾉ",
            "ヾ(￣▽￣)Bye~Bye~", "(っ´▽`)っ", "(ﾉ´ヮ`)ﾉ*: ･ﾟ", "(^_^)/~~", "(⌐■_■)", "(∩^o^)⊃━☆", "(^人^)", "<(￣︶￣)>",
            "(ﾉ>ω<)ﾉ", "(～￣▽￣)～", "(￣ε(#￣)", "(ㆆ_ㆆ)",
        ]),
    ]

    static let symbols: [EmojiSection] = [
        EmojiSection(title: "中文", items: "，。、；：？！…—·「」『』“”‘’（）【】《》〈〉〔〕～￥".map(String.init)),
        EmojiSection(title: "英文", items: ",.;:?!'\"()[]{}<>@#$%^&*_-+=/\\|~`".map(String.init)),
        EmojiSection(title: "数学", items: "+−×÷=≠≈≤≥±∞√∑∏∫∂∆∇∈∉⊂⊃∪∩∧∨¬∀∃∠⊥∥°′″‰πθαβγλμσω".map(String.init)),
        EmojiSection(title: "单位", items: ["℃", "℉", "￥", "$", "€", "£", "¥", "₩", "₽", "₹", "%", "‰", "㎡", "㎥", "㎏", "㎎",
                                           "㎞", "㎝", "㎜", "㏄", "㎖", "㎗", "ℓ", "Ω", "μ", "Å", "°", "′", "″", "№"]),
        EmojiSection(title: "序号", items: "①②③④⑤⑥⑦⑧⑨⑩⑪⑫⑬⑭⑮⑯⑰⑱⑲⑳⑴⑵⑶⑷⑸⑹⑺⑻⑼⑽ⅠⅡⅢⅣⅤⅥⅦⅧⅨⅩⅪⅫ㈠㈡㈢㈣㈤㈥㈦㈧㈨㈩❶❷❸❹❺❻❼❽❾❿".map(String.init)),
        EmojiSection(title: "特殊", items: "★☆○●◎◇◆□■△▲▽▼※→←↑↓↖↗↘↙⇒⇔♀♂♪♫♩♬✓✔✗✘☑☐©®™§¶†‡•‣◉◈▪▫☀☁☂☃☎☏✈♠♥♣♦".map(String.init)),
    ]
}

/// 顶栏四个主标签：14pt，选中品牌绿 + 2pt 短下划线，未选中次级色。
final class EmojiTabBar: UIView {
    var onSelect: ((EmojiTab) -> Void)?
    private var buttons: [UIButton] = []
    private let underline = UIView()
    private(set) var selected: EmojiTab = .emoji

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = KeyboardTheme.background
        for tab in EmojiTab.allCases {
            let b = UIButton(type: .custom)
            b.setTitle(tab.title, for: .normal)
            b.tag = tab.rawValue
            b.accessibilityLabel = tab.title
            b.addTarget(self, action: #selector(tap(_:)), for: .touchUpInside)
            addSubview(b)
            buttons.append(b)
        }
        underline.backgroundColor = KeyboardTheme.candidateHighlight
        underline.layer.cornerRadius = 1
        addSubview(underline)
        select(.emoji)
    }

    required init?(coder: NSCoder) { fatalError() }

    func select(_ tab: EmojiTab) {
        selected = tab
        for b in buttons {
            let on = b.tag == tab.rawValue
            b.setTitleColor(on ? KeyboardTheme.candidateHighlight : KeyboardTheme.secondaryText, for: .normal)
            b.titleLabel?.font = .systemFont(ofSize: KeyboardTheme.panelTabSize, weight: on ? .semibold : .regular)
            b.accessibilityTraits = on ? [.button, .selected] : .button
        }
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        var x: CGFloat = 8
        for b in buttons {
            let w = ceil(b.intrinsicContentSize.width) + 24
            b.frame = CGRect(x: x, y: 0, width: w, height: bounds.height)
            x += w
        }
        if let b = buttons.first(where: { $0.tag == selected.rawValue }) {
            underline.frame = CGRect(x: b.frame.midX - 8, y: bounds.height - 7, width: 16, height: 2)
        }
    }

    @objc private func tap(_ b: UIButton) {
        guard let tab = EmojiTab(rawValue: b.tag) else { return }
        onSelect?(tab)
    }
}

/// 网格布局：按列宽打格子，颜文字可跨多列；所有行等高 40pt，行顶都在 40 的整数倍上，方便停靠成整行。
final class EmojiGridLayout: UICollectionViewLayout {
    var columns = 8
    var rowHeight: CGFloat = 40
    var sideInset: CGFloat = 4
    var span: (IndexPath, CGFloat) -> Int = { _, _ in 1 }
    private var attrs: [UICollectionViewLayoutAttributes] = []
    private(set) var sectionTops: [CGFloat] = []
    private var height: CGFloat = 0

    var columnWidth: CGFloat {
        guard let cv = collectionView else { return 44 }
        return (cv.bounds.width - sideInset * 2) / CGFloat(max(columns, 1))
    }

    override func prepare() {
        super.prepare()
        attrs = []
        sectionTops = []
        guard let cv = collectionView else { return }
        let colW = columnWidth
        var y: CGFloat = 0
        for s in 0..<cv.numberOfSections {
            sectionTops.append(y)
            var col = 0
            let n = cv.numberOfItems(inSection: s)
            for i in 0..<n {
                let ip = IndexPath(item: i, section: s)
                let sp = min(columns, max(1, span(ip, colW)))
                if col + sp > columns {
                    col = 0
                    y += rowHeight
                }
                let a = UICollectionViewLayoutAttributes(forCellWith: ip)
                a.frame = CGRect(x: sideInset + CGFloat(col) * colW, y: y, width: CGFloat(sp) * colW, height: rowHeight)
                attrs.append(a)
                col += sp
            }
            if n > 0 { y += rowHeight }
        }
        height = y
    }

    override var collectionViewContentSize: CGSize {
        CGSize(width: collectionView?.bounds.width ?? 0, height: height)
    }

    override func layoutAttributesForElements(in rect: CGRect) -> [UICollectionViewLayoutAttributes]? {
        attrs.filter { $0.frame.intersects(rect) }
    }

    override func layoutAttributesForItem(at indexPath: IndexPath) -> UICollectionViewLayoutAttributes? {
        attrs.first { $0.indexPath == indexPath }
    }

    override func shouldInvalidateLayout(forBoundsChange newBounds: CGRect) -> Bool {
        newBounds.width != collectionView?.bounds.width
    }
}

final class EmojiCell: UICollectionViewCell {
    let label = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        label.textAlignment = .center
        label.textColor = KeyboardTheme.text
        label.adjustsFontSizeToFitWidth = true
        label.minimumScaleFactor = 0.5
        contentView.addSubview(label)
        contentView.layer.cornerRadius = KeyboardTheme.keyCornerRadius
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        label.frame = contentView.bounds.insetBy(dx: 2, dy: 0)
    }

    override var isHighlighted: Bool {
        didSet { contentView.backgroundColor = isHighlighted ? KeyboardTheme.keyHighlight : .clear }
    }
}

/// 底栏上的扁平按键：图标或小字，按下显示浅色圆角底。
final class FlatKey: UIControl {
    let iconView = UIImageView()
    let label = UILabel()

    init(icon: KeyIcon? = nil, symbol: String? = nil, text: String? = nil) {
        super.init(frame: .zero)
        iconView.contentMode = .center
        iconView.tintColor = KeyboardTheme.text
        if let icon {
            iconView.image = KeyIcons.image(icon, size: 24, lineWidth: 1.6)
        } else if let symbol {
            iconView.image = UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .regular))
        }
        label.textAlignment = .center
        label.font = .systemFont(ofSize: 13)
        label.textColor = KeyboardTheme.secondaryText
        label.adjustsFontSizeToFitWidth = true
        label.minimumScaleFactor = 0.7
        // SF Symbols 在旧系统缺图时退回文字
        label.text = iconView.image == nil ? text : nil
        iconView.isUserInteractionEnabled = false
        label.isUserInteractionEnabled = false
        addSubview(iconView)
        addSubview(label)
        layer.cornerRadius = KeyboardTheme.keyCornerRadius
        accessibilityLabel = text
        isAccessibilityElement = true
        accessibilityTraits = .button
    }

    required init?(coder: NSCoder) { fatalError() }

    var tint: UIColor = KeyboardTheme.text {
        didSet {
            iconView.tintColor = tint
            label.textColor = tint
        }
    }

    override var isHighlighted: Bool {
        didSet { backgroundColor = isHighlighted ? KeyboardTheme.fnBack : .clear }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        iconView.frame = bounds
        label.frame = bounds.insetBy(dx: 2, dy: 0)
    }
}

final class EmojiBoard: UIView, UICollectionViewDataSource, UICollectionViewDelegate {
    var onPick: ((String) -> Void)?
    var onKeyDown: (() -> Void)?
    var onBack: (() -> Void)?
    var onSpace: (() -> Void)?
    var onBackspaceDown: (() -> Void)?
    var onBackspaceUp: (() -> Void)?

    let tabBar = EmojiTabBar()
    private let layout = EmojiGridLayout()
    private lazy var grid = UICollectionView(frame: .zero, collectionViewLayout: layout)
    private let emptyLabel = UILabel()
    private let footer = UIView()
    private let backKey = FlatKey(icon: .back, text: "返回")
    private let spaceKey = FlatKey(icon: .space, text: "空格")
    private let deleteKey = FlatKey(icon: .backspace, text: "退格")
    private let categoryScroll = DragScrollView()
    private var categoryKeys: [FlatKey] = []

    private var tab: EmojiTab = .emoji
    private var sections: [EmojiSection] = []
    /// 「最近」的显示快照：连点期间不原地重排，打开面板或切换标签时才刷新
    private var recentSnapshot: [String] = []
    private var activeCategory = -1
    private var lastWidth: CGFloat = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = KeyboardTheme.background

        layout.rowHeight = KeyboardTheme.emojiRowHeight
        layout.span = { [weak self] ip, colW in self?.span(at: ip, columnWidth: colW) ?? 1 }
        grid.backgroundColor = .clear
        grid.dataSource = self
        grid.delegate = self
        grid.showsVerticalScrollIndicator = false
        grid.alwaysBounceVertical = true
        grid.delaysContentTouches = false
        grid.contentInset = UIEdgeInsets(top: KeyboardTheme.emojiBodyPadding / 2, left: 0,
                                         bottom: KeyboardTheme.emojiBodyPadding / 2, right: 0)
        grid.register(EmojiCell.self, forCellWithReuseIdentifier: "e")
        KeyboardTheme.disableEdgeEffects(grid)
        addSubview(grid)

        emptyLabel.text = "还没有最近使用的表情"
        emptyLabel.font = .systemFont(ofSize: 14)
        emptyLabel.textColor = KeyboardTheme.secondaryText
        emptyLabel.textAlignment = .center
        emptyLabel.isHidden = true
        addSubview(emptyLabel)

        categoryScroll.showsHorizontalScrollIndicator = false
        KeyboardTheme.disableEdgeEffects(categoryScroll)
        footer.addSubview(categoryScroll)
        for k in [backKey, spaceKey, deleteKey] { footer.addSubview(k) }
        addSubview(footer)

        backKey.addTarget(self, action: #selector(keyDown), for: .touchDown)
        backKey.addTarget(self, action: #selector(tapBack), for: .touchUpInside)
        spaceKey.addTarget(self, action: #selector(keyDown), for: .touchDown)
        spaceKey.addTarget(self, action: #selector(tapSpace), for: .touchUpInside)
        // 退格：按下立即删一个并开始连删，抬起 / 移出 / 取消即停
        deleteKey.addTarget(self, action: #selector(deleteDown), for: .touchDown)
        deleteKey.addTarget(self, action: #selector(deleteUp), for: [.touchUpInside, .touchUpOutside, .touchCancel])

        tabBar.onSelect = { [weak self] t in self?.show(t) }
    }

    required init?(coder: NSCoder) { fatalError() }

    /// 打开面板：有最近记录默认「最近」，否则 Emoji 笑脸类。
    func prepareForShow() {
        recentSnapshot = QiStore.recentEmojis
        show(recentSnapshot.isEmpty ? .emoji : .recent)
    }

    private func show(_ t: EmojiTab) {
        if t == .recent { recentSnapshot = QiStore.recentEmojis }
        tab = t
        tabBar.select(t)
        switch t {
        case .recent: sections = [EmojiSection(title: "最近", items: recentSnapshot)]
        case .emoji: sections = EmojiCatalog.emoji
        case .kaomoji: sections = EmojiCatalog.kaomoji
        case .symbol: sections = EmojiCatalog.symbols
        }
        emptyLabel.isHidden = !(t == .recent && recentSnapshot.isEmpty)
        rebuildCategories()
        grid.reloadData()
        layout.invalidateLayout()
        grid.layoutIfNeeded()
        grid.setContentOffset(CGPoint(x: 0, y: -grid.contentInset.top), animated: false)
        highlightCategory(0)
    }

    // MARK: 布局

    private var columns: Int {
        let w = bounds.width
        if w < 360 { return 7 }
        if w <= 430 { return 8 }
        return max(8, Int((w - 8) / 44))
    }

    private func span(at ip: IndexPath, columnWidth: CGFloat) -> Int {
        guard tab == .kaomoji, ip.section < sections.count, ip.item < sections[ip.section].items.count else { return 1 }
        let text = sections[ip.section].items[ip.item] as NSString
        let w = text.size(withAttributes: [.font: UIFont.systemFont(ofSize: 15)]).width + 16
        return Int(ceil(w / columnWidth))
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let footerH = KeyboardTheme.emojiFooterHeight
        let bodyH = bounds.height - footerH
        grid.frame = CGRect(x: 0, y: 0, width: bounds.width, height: bodyH)
        emptyLabel.frame = grid.frame
        footer.frame = CGRect(x: 0, y: bodyH, width: bounds.width, height: footerH)
        let kw = KeyboardTheme.emojiFooterKeyWidth
        backKey.frame = CGRect(x: 2, y: 0, width: kw, height: footerH)
        deleteKey.frame = CGRect(x: bounds.width - kw - 2, y: 0, width: kw, height: footerH)
        spaceKey.frame = CGRect(x: deleteKey.frame.minX - kw, y: 0, width: kw, height: footerH)
        categoryScroll.frame = CGRect(x: backKey.frame.maxX + 4, y: 0,
                                      width: spaceKey.frame.minX - backKey.frame.maxX - 8, height: footerH)
        layoutCategories()
        if bounds.width != lastWidth {
            lastWidth = bounds.width
            layout.columns = columns
            layout.invalidateLayout()
        }
    }

    // MARK: 底栏子分类

    private func rebuildCategories() {
        categoryKeys.forEach { $0.removeFromSuperview() }
        categoryKeys = []
        if tab == .recent {
            // 「最近」没有子分类，中间放清空入口
            guard !recentSnapshot.isEmpty else { return }
            let k = FlatKey(text: "清空")
            k.tint = KeyboardTheme.secondaryText
            k.addTarget(self, action: #selector(keyDown), for: .touchDown)
            k.addTarget(self, action: #selector(clearRecents), for: .touchUpInside)
            categoryScroll.addSubview(k)
            categoryKeys.append(k)
        } else {
            for (i, s) in sections.enumerated() {
                let k: FlatKey
                if tab == .emoji && i == 0 {
                    k = FlatKey(icon: .emoji, text: s.title)
                } else if let icon = s.icon {
                    k = FlatKey(symbol: icon, text: s.title)
                } else {
                    k = FlatKey(text: s.title)
                }
                k.tag = i
                k.addTarget(self, action: #selector(keyDown), for: .touchDown)
                k.addTarget(self, action: #selector(tapCategory(_:)), for: .touchUpInside)
                categoryScroll.addSubview(k)
                categoryKeys.append(k)
            }
        }
        activeCategory = -1
        layoutCategories()
    }

    private func layoutCategories() {
        let cw = KeyboardTheme.emojiCategoryWidth
        let h = categoryScroll.bounds.height
        if tab == .recent, let k = categoryKeys.first {
            k.frame = CGRect(x: (categoryScroll.bounds.width - 52) / 2, y: 0, width: 52, height: h)
            categoryScroll.contentSize = categoryScroll.bounds.size
            return
        }
        let total = cw * CGFloat(categoryKeys.count)
        // 子分类少、放得下时居中，否则可横滑
        let x0 = max(0, (categoryScroll.bounds.width - total) / 2)
        for (i, k) in categoryKeys.enumerated() {
            k.frame = CGRect(x: x0 + CGFloat(i) * cw, y: 0, width: cw, height: h)
        }
        categoryScroll.contentSize = CGSize(width: max(total, categoryScroll.bounds.width), height: h)
    }

    private func highlightCategory(_ i: Int) {
        guard tab != .recent, i != activeCategory else { return }
        activeCategory = i
        for k in categoryKeys {
            k.tint = k.tag == i ? KeyboardTheme.candidateHighlight : KeyboardTheme.secondaryText
            k.accessibilityTraits = k.tag == i ? [.button, .selected] : .button
        }
        if i < categoryKeys.count {
            categoryScroll.scrollRectToVisible(categoryKeys[i].frame.insetBy(dx: -18, dy: 0), animated: true)
        }
    }

    @objc private func tapCategory(_ k: FlatKey) {
        guard k.tag < layout.sectionTops.count else { return }
        let maxY = max(-grid.contentInset.top, grid.contentSize.height + grid.contentInset.bottom - grid.bounds.height)
        grid.setContentOffset(CGPoint(x: 0, y: min(layout.sectionTops[k.tag] - grid.contentInset.top, maxY)), animated: false)
        highlightCategory(k.tag)
    }

    @objc private func clearRecents() {
        QiStore.clearRecentEmojis()
        show(.recent)
    }

    @objc private func keyDown() { onKeyDown?() }
    @objc private func tapBack() { onBack?() }
    @objc private func tapSpace() { onSpace?() }
    @objc private func deleteDown() {
        onKeyDown?()
        onBackspaceDown?()
    }
    @objc private func deleteUp() { onBackspaceUp?() }

    // MARK: 网格

    func numberOfSections(in collectionView: UICollectionView) -> Int { sections.count }

    func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
        sections[section].items.count
    }

    func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
        let cell = collectionView.dequeueReusableCell(withReuseIdentifier: "e", for: indexPath) as! EmojiCell
        let text = sections[indexPath.section].items[indexPath.item]
        cell.label.text = text
        cell.accessibilityLabel = text
        switch tab {
        case .recent, .emoji: cell.label.font = .systemFont(ofSize: KeyboardTheme.emojiSize)
        case .kaomoji: cell.label.font = .systemFont(ofSize: 15)
        case .symbol: cell.label.font = .systemFont(ofSize: KeyboardTheme.digitsSize)
        }
        return cell
    }

    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        collectionView.deselectItem(at: indexPath, animated: false)
        let text = sections[indexPath.section].items[indexPath.item]
        // 只有真正上屏的 emoji 记入「最近」；颜文字和符号不混进来
        if tab == .recent || tab == .emoji { QiStore.recordEmoji(text) }
        onPick?(text)
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard scrollView === grid, tab != .recent, !layout.sectionTops.isEmpty else { return }
        let y = scrollView.contentOffset.y + scrollView.contentInset.top + 1
        let idx = layout.sectionTops.lastIndex { $0 <= y } ?? 0
        highlightCategory(idx)
    }

    /// 停下时对齐到整行，保证 4 行都完整显示，不会有半行被底栏切掉。
    func scrollViewWillEndDragging(_ scrollView: UIScrollView, withVelocity velocity: CGPoint,
                                   targetContentOffset: UnsafeMutablePointer<CGPoint>) {
        guard scrollView === grid else { return }
        let top = scrollView.contentInset.top
        let rowH = layout.rowHeight
        let maxY = scrollView.contentSize.height + scrollView.contentInset.bottom - scrollView.bounds.height
        let y = targetContentOffset.pointee.y + top
        let snapped = (y / rowH).rounded() * rowH - top
        targetContentOffset.pointee.y = max(-top, min(snapped, max(-top, maxY)))
    }
}
