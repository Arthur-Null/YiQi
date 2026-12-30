import CoreText
import UIKit

// 按键触感（F26 对标微信）：常驻 UIImpactFeedbackGenerator(.light) 温润饱满的短震，档位来自设置页（QiStore.haptic）。
// .light 同强度下比 .rigid 柔和，强度整体上调：按键 0.60 / 0.85、长按 0.72 / 0.95、
// 轻震（退格「清空」预览、候选 / 撤回 / 表情点选）0.50 / 0.75（轻柔 / 标准）。
// 长按气泡拖选与空格移光标的步进用 UISelectionFeedbackGenerator。
final class KeyHaptics {
    enum Kind { case key, light, longPress }

    static let shared = KeyHaptics()
    var level: QiHaptic = .light
    private let generator = UIImpactFeedbackGenerator(style: .light)
    private let selection = UISelectionFeedbackGenerator()

    /// 键盘出现时、进入滑选 / 移光标态时与每次震动后预热，消除首次震动延迟。
    func prepare() {
        guard level != .off else { return }
        generator.prepare()
        selection.prepare()
    }

    func prepareSelection() {
        if level != .off { selection.prepare() }
    }

    func fire(_ kind: Kind) {
        let intensity: CGFloat
        switch (level, kind) {
        case (.off, _): return
        case (.light, .key): intensity = 0.60
        case (.light, .light): intensity = 0.50
        case (.light, .longPress): intensity = 0.72
        case (.standard, .key): intensity = 0.85
        case (.standard, .light): intensity = 0.75
        case (.standard, .longPress): intensity = 0.95
        }
        generator.impactOccurred(intensity: intensity)
        generator.prepare()
    }

    /// 滑选 / 光标步进
    func selectionChanged() {
        guard level != .off else { return }
        selection.selectionChanged()
        selection.prepare()
    }
}

// C6: 单个按键：圆角 6pt、底部 1pt 阴影；按下只换底色，标签 / 图标原地刷新，不重建视图。
// 副符号显隐只由 setHint 决定（默认隐藏），没有副符号的键文字严格居中；单字标点按字形墨迹居中。
final class KeyCell: UIView {
    let spec: KeySpec
    let mainLabel = UILabel()
    let hintLabel = UILabel()
    private let iconView = UIImageView()
    /// 单字标点 / 符号的墨迹图：按实际字形边界居中，避免全角标点按字体基线下沉
    private let glyphView = UIImageView()
    private(set) var icon: KeyIcon?

    var pressed = false { didSet { if pressed != oldValue { updateBackground() } } }
    var enabled = true { didSet { alpha = enabled ? 1 : 0.45 } }
    /// F23：动态覆盖键帽样式（回车键在发送 / 搜索 / 前往态改用品牌绿强调色），nil 用布局里的样式
    var styleOverride: KeyStyle? {
        didSet {
            guard styleOverride != oldValue else { return }
            applyTextColor()
            updateBackground()
        }
    }
    private var style: KeyStyle { styleOverride ?? spec.style }

    init(spec: KeySpec) {
        self.spec = spec
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        layer.cornerRadius = KeyboardTheme.keyCornerRadius
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOffset = KeyboardTheme.keyShadowOffset
        layer.shadowRadius = 0
        applyChrome()

        mainLabel.textAlignment = .center
        mainLabel.adjustsFontSizeToFitWidth = true
        mainLabel.minimumScaleFactor = 0.6
        hintLabel.textAlignment = .center
        hintLabel.font = .systemFont(ofSize: KeyboardTheme.hintSize)
        hintLabel.textColor = KeyboardTheme.hint
        hintLabel.isHidden = true
        iconView.contentMode = .center
        glyphView.contentMode = .center
        glyphView.isHidden = true
        glyphView.isAccessibilityElement = true
        addSubview(mainLabel)
        addSubview(hintLabel)
        addSubview(iconView)
        addSubview(glyphView)

        applyTextColor()
        switch spec.action {
        case .letter:
            mainLabel.font = .systemFont(ofSize: KeyboardTheme.letterLowerSize)
        case .text where spec.label.count <= 1:
            mainLabel.font = .systemFont(ofSize: KeyboardTheme.digitsSize)
        default:
            let latin = spec.label.unicodeScalars.allSatisfy { $0.isASCII }
            mainLabel.font = .systemFont(ofSize: latin ? KeyboardTheme.functionLatinSize : KeyboardTheme.functionCJKSize,
                                         weight: .medium)
        }
        mainLabel.text = spec.label
        switch spec.action {
        case .letter, .text: setHint(spec.hint)
        default: setHint(nil)
        }
        setIcon(spec.icon)
        updateBackground()
    }

    required init?(coder: NSCoder) { fatalError() }

    /// F26：键帽底影与细轮廓随深浅色切换（浅色加深底影 + 0.5pt 低对比描边，深色保持克制、不描边）
    private func applyChrome() {
        let dark = traitCollection.userInterfaceStyle == .dark
        layer.shadowOpacity = dark ? KeyboardTheme.keyShadowOpacityDark : KeyboardTheme.keyShadowOpacityLight
        layer.borderWidth = dark ? 0 : KeyboardTheme.keyOutlineWidth
        layer.borderColor = dark ? nil : KeyboardTheme.keyOutlineLight.cgColor
    }

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
        super.traitCollectionDidChange(previous)
        if traitCollection.userInterfaceStyle != previous?.userInterfaceStyle { applyChrome() }
    }

    private func applyTextColor() {
        let textColor = style == .accent ? KeyboardTheme.accentText : KeyboardTheme.text
        mainLabel.textColor = textColor
        iconView.tintColor = textColor
        glyphView.tintColor = textColor
    }

    func setIcon(_ newIcon: KeyIcon?) {
        guard newIcon != icon || iconView.image == nil else { return }
        icon = newIcon
        iconView.image = newIcon.flatMap { KeyIcons.image($0, size: 24) }
        iconView.isHidden = newIcon == nil
        setNeedsLayout()
    }

    func setHint(_ text: String?) {
        let hidden = text?.isEmpty ?? true
        guard hintLabel.text != text || hintLabel.isHidden != hidden else { return }
        hintLabel.text = text
        hintLabel.isHidden = hidden
        setNeedsLayout()
    }

    func setText(_ text: String, font: UIFont? = nil, color: UIColor? = nil) {
        if let font, mainLabel.font != font { mainLabel.font = font; setNeedsLayout() }
        if let color { mainLabel.textColor = color }
        if mainLabel.text != text { mainLabel.text = text; setNeedsLayout() }
    }

    /// 分段着色的标签（符号页「中/英」：当前项实色，其余淡色）；与安卓 KeyView 的 qiSymLang 分支一致
    func setSegments(_ parts: [(text: String, active: Bool)]) {
        let font = mainLabel.font ?? .systemFont(ofSize: KeyboardTheme.functionCJKSize, weight: .medium)
        let base = style == .accent ? KeyboardTheme.accentText : KeyboardTheme.text
        let str = NSMutableAttributedString()
        for p in parts {
            str.append(NSAttributedString(string: p.text, attributes: [
                .font: font, .foregroundColor: p.active ? base : base.withAlphaComponent(0.4),
            ]))
        }
        guard mainLabel.attributedText != str else { return }
        mainLabel.attributedText = str
        setNeedsLayout()
    }

    private func updateBackground() {
        switch style {
        case .normal: backgroundColor = pressed ? KeyboardTheme.keyHighlight : KeyboardTheme.keyBack
        case .fn: backgroundColor = pressed ? KeyboardTheme.fnHighlight : KeyboardTheme.fnBack
        case .accent: backgroundColor = pressed ? KeyboardTheme.accentHighlight : KeyboardTheme.accentBack
        }
    }

    /// 单个非字母数字字符（，。、？！… 等）需要按墨迹光学居中。
    /// 下划线「_」除外：保留字体基线（贴近键帽下部），才能和居中的短横「-」一眼区分（同安卓 KeyView）。
    private var opticalText: String? {
        guard icon == nil, let t = mainLabel.text, t.count == 1, t != "_", let ch = t.first,
              !ch.isLetter, !ch.isNumber, !ch.isWhitespace else { return nil }
        return t
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        layer.shadowPath = UIBezierPath(roundedRect: bounds, cornerRadius: KeyboardTheme.keyCornerRadius).cgPath
        iconView.frame = bounds
        let hasHint = !hintLabel.isHidden
        if hasHint {
            hintLabel.frame = CGRect(x: 0, y: 2, width: bounds.width, height: 11)
            // F26：44pt 键高下主字比原先再下移 1pt，大写顶到副标墨迹、小写降部到底边两侧留白均衡（各约 5.7pt）
            mainLabel.frame = CGRect(x: 2, y: 8, width: bounds.width - 4, height: bounds.height - 10)
        } else {
            mainLabel.frame = bounds.insetBy(dx: 2, dy: 0)
        }
        if let t = opticalText, let font = mainLabel.font, let img = GlyphInk.image(t, font: font) {
            // 无副符号墨迹中心对齐键心；有副符号时整体下移 2.5pt 给顶部提示让位
            glyphView.image = img
            glyphView.accessibilityLabel = t
            let cy = bounds.midY + (hasHint ? 2.5 : 0)
            glyphView.frame = CGRect(x: bounds.midX - img.size.width / 2, y: cy - img.size.height / 2,
                                     width: img.size.width, height: img.size.height)
            glyphView.isHidden = false
            mainLabel.isHidden = true
        } else {
            glyphView.isHidden = true
            mainLabel.isHidden = false
        }
    }
}

/// 把单个字符按 CoreText 实际墨迹边界（CTLineGetImageBounds）裁成模板图，含回退字体（如 PingFang 的全角标点）。
enum GlyphInk {
    private static var cache: [String: UIImage] = [:]

    static func image(_ text: String, font: UIFont) -> UIImage? {
        let key = "\(text)|\(font.fontName)|\(font.pointSize)"
        if let img = cache[key] { return img }
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [
            .font: font, .foregroundColor: UIColor.black,
        ]))
        let ink = CTLineGetImageBounds(line, nil)
        guard !ink.isNull, ink.width > 0, ink.height > 0 else { return nil }
        let pad: CGFloat = 1
        let size = CGSize(width: ceil(ink.width + pad * 2), height: ceil(ink.height + pad * 2))
        let img = UIGraphicsImageRenderer(size: size).image { ctx in
            let cg = ctx.cgContext
            cg.translateBy(x: 0, y: size.height)
            cg.scaleBy(x: 1, y: -1)
            // 墨迹框放在图中央（四周各留约 1pt），图几何中心即墨迹中心
            cg.textPosition = CGPoint(x: (size.width - ink.width) / 2 - ink.minX,
                                      y: (size.height - ink.height) / 2 - ink.minY)
            CTLineDraw(line, cg)
        }.withRenderingMode(.alwaysTemplate)
        cache[key] = img
        return img
    }
}

// C6: 一页按键网格，按 mobile-keyboard.json 的百分比宽度逐行排布；行间空隙与按键间隙也归属最近按键，方便盲打。
final class KeyGridView: UIView {
    private(set) var cellRows: [[KeyCell]] = []
    private var rows: [[RowItem]] = []
    private var rowFrames: [CGRect] = []
    /// F23：纵向等分列（RowItem.stack）的按键，按出现顺序；hit 为整列命中区（含行首 / 顶边外扩）
    private var stacks: [[KeyCell]] = []
    private var stackHits: [(area: CGRect, cells: [KeyCell])] = []

    var cells: [KeyCell] { cellRows.flatMap { $0 } + stacks.flatMap { $0 } }

    func setRows(_ newRows: [[RowItem]]) {
        cells.forEach { $0.removeFromSuperview() }
        rows = newRows
        stacks = []
        func make(_ spec: KeySpec) -> KeyCell {
            let c = KeyCell(spec: spec)
            addSubview(c)
            return c
        }
        cellRows = newRows.map { row in
            row.compactMap { item -> KeyCell? in
                switch item {
                case .key(let spec): return make(spec)
                case .stack(let specs, _, _):
                    stacks.append(specs.map(make))
                    return nil
                case .spacer: return nil
                }
            }
        }
        setNeedsLayout()
    }

    /// 每行相邻两键之间的命中分界线（x）：rowSplits[ri][i] 分开第 i 与第 i+1 个键
    private var rowSplits: [[CGFloat]] = []

    override func layoutSubviews() {
        super.layoutSubviews()
        let n = CGFloat(max(rows.count, 1))
        let vGap = KeyboardTheme.verticalGap
        let hGap = KeyboardTheme.horizontalGap
        let rowH = (bounds.height - vGap * (n - 1)) / n
        // F26：键帽按物理像素齐平取整——同宽键宽度、各行键高完全一致（不再逐键 .integral 造成 ±1pt 参差），
        // 键帽在原分格内居中，误差 ≤ 0.5px；命中分界（rowSplits）仍由键帽 frame 推出，热区规则不变
        let scale = traitCollection.displayScale > 0 ? traitCollection.displayScale : 2
        func px(_ v: CGFloat) -> CGFloat { (v * scale).rounded() / scale }
        let keyH = px(rowH)
        func keyTop(_ ri: Int) -> CGFloat { px(CGFloat(ri) * (rowH + vGap) + rowH / 2 - keyH / 2) }
        rowFrames = []
        rowSplits = []
        stackHits = []
        var si = 0
        for (ri, row) in rows.enumerated() {
            let y = CGFloat(ri) * (rowH + vGap)
            rowFrames.append(CGRect(x: 0, y: y - vGap / 2, width: bounds.width, height: rowH + vGap))
            var x: CGFloat = 0
            var ci = 0
            for item in row {
                let w = bounds.width * item.width / 100
                switch item {
                case .key:
                    let keyW = px(w - hGap)
                    cellRows[ri][ci].frame = CGRect(x: px(x + w / 2 - keyW / 2), y: keyTop(ri), width: keyW, height: keyH)
                    ci += 1
                case .stack(_, let span, _):
                    // 跨 span 行的总高按键数等分，键间同样留 vGap，与相邻各行键帽上下对齐
                    let stackCells = stacks[si]
                    si += 1
                    let total = CGFloat(span) * rowH + CGFloat(span - 1) * vGap
                    // F23-fix：顶 / 底沿取首行 / 末行键帽取整后的边，与右侧各行像素级齐平；
                    // 按物理像素分配：键间空隙固定为 vGap（不取整到点，避免 9 / 10 / 9pt 不等），
                    // 除不尽的像素逐个加给键高（各键高差 ≤ 1px），不再堆进中间空隙
                    let top = keyTop(ri)
                    let bottom = keyTop(ri + span - 1) + keyH
                    let colW = px(w - hGap)
                    let colX = CGRect(x: px(x + w / 2 - colW / 2), y: 0, width: colW, height: 1)
                    let n = max(stackCells.count, 1)
                    let gapPx = (vGap * scale).rounded()
                    let keysPx = ((bottom - top) * scale).rounded() - gapPx * CGFloat(n - 1)
                    let basePx = floor(keysPx / CGFloat(n))
                    let extra = Int(keysPx - basePx * CGFloat(n))
                    var cursorPx = (top * scale).rounded()
                    for (k, c) in stackCells.enumerated() {
                        let hPx = basePx + (k >= n - extra ? 1 : 0)
                        c.frame = CGRect(x: colX.minX, y: cursorPx / scale, width: colX.width, height: hPx / scale)
                        cursorPx += hPx + gapPx
                    }
                    // 行首列 / 首行向外扩到可触边界（cell(at:) 已限定 bounds 外扩 4 / 12pt）；用有限值避免浮点吞掉宽高
                    let minX = x == 0 ? -100 : x
                    let minY = ri == 0 ? -100 : y - vGap / 2
                    stackHits.append((CGRect(x: minX, y: minY, width: x + w - minX, height: y + total + vGap / 2 - minY),
                                      stackCells))
                case .spacer:
                    break
                }
                x += w
            }
            rowSplits.append(Self.splits(cellRows[ri]))
        }
    }

    /// design/mobile-keyboard.json antiMistouch：键间空隙默认按中线平分；字母键 / 空格键与功能键相邻时，
    /// 整段空隙（含第 3 行 Shift↔Z、M↔退格之间的 spacer，底行逗号↔空格、空格↔中英之间的间隙）都归字母 / 空格，
    /// 偏到功能键一侧才算按到 Shift、退格、中英等危险键。
    private static func splits(_ cells: [KeyCell]) -> [CGFloat] {
        guard cells.count > 1 else { return [] }
        return (0..<cells.count - 1).map { i in
            let a = cells[i], b = cells[i + 1]
            switch (a.spec.prefersGapHits, b.spec.prefersGapHits) {
            case (true, false): return b.frame.minX
            case (false, true): return a.frame.maxX
            default: return (a.frame.maxX + b.frame.minX) / 2
            }
        }
    }

    func cell(at p: CGPoint) -> KeyCell? {
        guard !rowFrames.isEmpty, bounds.insetBy(dx: -4, dy: -12).contains(p) else { return nil }
        // 纵向等分列：键间空隙按中线平分给上下两键
        for hit in stackHits where hit.area.contains(p) {
            let vGap = KeyboardTheme.verticalGap
            let i = hit.cells.lastIndex { p.y >= $0.frame.minY - vGap / 2 } ?? 0
            return hit.cells[i]
        }
        var ri = rowFrames.firstIndex { p.y < $0.maxY } ?? rowFrames.count - 1
        ri = max(0, min(ri, cellRows.count - 1))
        let row = cellRows[ri]
        guard !row.isEmpty else { return nil }
        let splits = ri < rowSplits.count ? rowSplits[ri] : []
        // 行首 / 行尾空白（如第 2 行左右 5% 缩进）归最近的首尾键
        let i = splits.firstIndex { p.x < $0 } ?? splits.count
        return row[min(i, row.count - 1)]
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
    /// 展开候选面板滚到接近底部且还有候选时，请求续读下一批
    var onLoadMoreCandidates: (() -> Void)?
    var onRefreshClipboard: (() -> Void)?
    var onPasteClipboard: (() -> Void)?
    var onMoveCursor: ((Int) -> Void)?
    /// 退格上滑清空：松手时（armed 态）调用
    var onClearAll: (() -> Void)?
    /// 当前输入框允许上滑清空（非密码框）
    var canClearAll: () -> Bool = { false }
    /// 地球键使用系统标准做法：透明按钮把所有触摸事件交给 handleInputModeList(from:with:)
    var globeTarget: (target: AnyObject, action: Selector)? { didSet { installGlobeButton() } }
    var onPageChange: ((KeyboardPage) -> Void)?
    var canSlideCursor: () -> Bool = { true }
    /// 按键气泡的承载视图：由控制器设为整个键盘根视图，顶行键的长按气泡可以完整盖到候选栏上而不被裁掉
    weak var popupHost: UIView?

    private(set) var currentPage: KeyboardPage = .qwerty
    private var previousPage: KeyboardPage = .qwerty
    private(set) var shiftState: ShiftState = .off
    private var lastShiftTap: CFTimeInterval = 0

    private var asciiMode = false
    /// 全符号页当前显示英文符号集：进入符号页时跟随 asciiMode，页内「中/英」只改它，不改 asciiMode
    private var symbolsAscii = false
    private var schemeTitle = "小鹤双拼"
    private var returnLabel = "换行"
    /// F23：回车键处于发送 / 搜索 / 前往等主要提交动作态，键帽改用品牌绿底白字
    private var returnAccent = false
    private var showGlobe = false
    private var candidates: [QiCandidate] = []
    private var hasMoreCandidates = false
    private var moreRequestedAt = -1
    private var latestClip: String?
    private var hasFullAccess = true

    private let content = UIView()
    private var grids: [KeyboardPage: KeyGridView] = [:]
    private let panelBody = UIView()
    private let panelFooter = KeyGridView()
    /// 微信风分类表情面板（含底部分类导航）；它的四个主标签放在顶栏里，见 emojiTabBar
    let emojiBoard = EmojiBoard()
    var emojiTabBar: UIView { emojiBoard.tabBar }
    private let clipCard = UIView()
    private let clipLabel = UILabel()
    private let candScroll = DragScrollView()
    private var candButtons: [UIButton] = []

    private final class TouchState {
        var cell: KeyCell?
        /// 手指落下时的键：上滑副符号以它为准，不随手指漂到上一行而改变
        let origin: KeyCell?
        let start: CGPoint
        /// 长按计时的起点（换键后重置），位移超过 12pt 取消长按
        var pressAnchor: CGPoint
        var lastSlideX: CGFloat
        var sliding = false
        var consumed = false
        var longPressTimer: Timer?
        /// 上滑预览态：松手上屏 swipeText
        var swipeText: String?
        var preview: KeyPopupView?
        /// 长按多候选气泡已打开
        var popup: KeyPopupView?
        var popupCell: KeyCell?
        /// 横滑移光标已实际移动的步数；进入横滑态但一步未动就松手时按原键点击结算
        var slideSteps = 0
        /// 主键盘四页退格键的手势状态（见 BackspacePhase）；其他键为 nil
        var backspace: BackspacePhase?
        /// 本次触摸仍可转为「清空」：单指、原始触点在退格键上、非密码框
        var clearAllowed = false
        /// 上滑超过 6pt 时暂停连删计时，回落到热区内后重新计时
        var repeatPaused = false
        var backspaceTimer: Timer?
        var lastLocation: CGPoint

        init(cell: KeyCell?, start: CGPoint) {
            self.cell = cell
            origin = cell
            self.start = start
            pressAnchor = start
            lastSlideX = start.x
            lastLocation = start
        }

        /// 普通点击态：未上滑、未横滑移光标、未打开长按气泡
        var isPlainTap: Bool { !consumed && !sliding && swipeText == nil && popup == nil }
    }

    /// design/mobile-keyboard.json behaviors.backspaceSwipeClear 的退格状态机（仅 qwerty / digits / number / symbols 四页）：
    /// - pending：按下不删字，400ms 后转 repeating；松手删 1 字。上滑 > 6pt 且 up ≥ |dx|×0.75 立即暂停连删计时；
    ///   400ms 到期时再用最新触点复核：仍在退格热区且 up ≤ 6pt 才转 repeating，否则保持 pending、不锁死清空
    /// - repeating：立即删 1 字，之后每 80ms 删 1 字（手指移出退格热区暂停）；本次触摸不再能转为清空
    /// - armed：上滑 ≥ 20pt 且 up ≥ |dx|（覆盖 45° 拇指斜上弧线），弹出「清空」预览，松手清空
    /// - cancelled：armed 后回拖到 up < 8pt 或 up < |dx|×0.75 / 多指 / 切页 / 触摸取消，零删除
    /// 抬指时 pending / armed 先用抬指终点重判一次：快甩最后一帧没到阈值、终点到了也清空；终点已回拖则取消
    enum BackspacePhase { case pending, repeating, armed, cancelled }

    // design/mobile-keyboard.json behaviors：上滑 18pt 且纵向占优 1.25 倍出副符号，回到 -8pt 以内退出；
    // 横滑（字母键 24pt / 空格键 16pt）且横向占优才移光标；长按 420ms 内位移须小于 12pt
    private static let swipeUpTravel: CGFloat = 18
    private static let swipeUpExit: CGFloat = -8
    private static let dominance: CGFloat = 1.25
    private static let longPressSlop: CGFloat = 12
    // antiMistouch：普通按键滑动换键须越出当前键边界横向 5.5pt 或纵向 7pt
    private static let switchKeyHysteresisX: CGFloat = 5.5
    private static let switchKeyHysteresisY: CGFloat = 7
    // backspaceSwipeClear
    private static let clearTravel: CGFloat = 20
    private static let clearDominance: CGFloat = 1.0
    private static let clearPauseTravel: CGFloat = 6
    private static let clearPauseDominance: CGFloat = 0.75
    private static let clearCancelTravel: CGFloat = 8
    private static let clearCancelDominance: CGFloat = 0.75
    /// 抬指瞬间才进入清空的快甩：「清空」预览停留约 120ms 再淡出
    private static let clearPreviewLinger: TimeInterval = 0.12
    private static let backspaceDelay: TimeInterval = 0.4
    private static let backspaceInterval: TimeInterval = 0.08
    /// 连删时手指须留在退格键（四周各外扩 8pt）以内
    private static let backspaceHotZoneSlop: CGFloat = 8
    static let clearLabel = "清空"

    private var touchStates: [ObjectIdentifier: TouchState] = [:]
    private var repeatTimer: Timer?
    private let haptics = KeyHaptics.shared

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

        emojiBoard.isHidden = true
        emojiBoard.onPick = { [weak self] text in
            self?.haptics.fire(.light)
            self?.onDirectText?(text)
        }
        emojiBoard.onKeyDown = { [weak self] in self?.haptics.fire(.key) }
        emojiBoard.onBack = { [weak self] in self?.closePanel() }
        emojiBoard.onSpace = { [weak self] in self?.onSpace?() }
        emojiBoard.onBackspaceDown = { [weak self] in self?.startBackspaceRepeat() }
        emojiBoard.onBackspaceUp = { [weak self] in self?.stopBackspaceRepeat() }
        addSubview(emojiBoard)

        clipCard.backgroundColor = KeyboardTheme.pillBack
        clipCard.layer.cornerRadius = 12
        clipLabel.numberOfLines = 0
        clipLabel.font = .systemFont(ofSize: 15)
        clipLabel.lineBreakMode = .byTruncatingTail
        clipCard.addSubview(clipLabel)
        panelBody.addSubview(clipCard)

        candScroll.showsVerticalScrollIndicator = false
        candScroll.delegate = self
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
        if p == .symbols { setSymbolsAscii(asciiMode) }
        currentPage = p
        for (page, g) in grids { g.isHidden = page != p }
        // 表情面板占满整个键区（主体 4 整行 + 44pt 分类底栏），其余面板共用「← 空格 退格」底栏
        let isPanel = !p.isKeyGrid && p != .emoji
        panelBody.isHidden = !isPanel
        panelFooter.isHidden = !isPanel
        emojiBoard.isHidden = p != .emoji
        clipCard.isHidden = p != .clipboard
        candScroll.isHidden = p != .candidates
        if isPanel {
            panelFooter.setRows([p == .clipboard ? KeyboardLayout.clipboardFooter : KeyboardLayout.panelFooter])
            if p == .clipboard { refreshClipboardPanel() }
            if p == .candidates { rebuildCandidates() }
        }
        if p == .emoji { emojiBoard.prepareForShow() }
        refreshDynamic()
        setNeedsLayout()
        onPageChange?(p)
    }

    /// 切换全符号页的中文 / 英文符号集（重建该页按键；调用方先作废进行中的触摸）。
    private func setSymbolsAscii(_ ascii: Bool) {
        guard ascii != symbolsAscii else { return }
        symbolsAscii = ascii
        grids[.symbols]?.setRows(KeyboardLayout.symbols(ascii: ascii))
    }

    /// 回到进入面板前的按键页（表情 / 剪贴板 / 候选面板的「←」）。
    func closePanel() { setPage(previousPage) }

    func configure(asciiMode: Bool, schemeTitle: String, returnLabel: String, returnAccent: Bool = false, showGlobe: Bool,
                   candidates: [QiCandidate], hasMoreCandidates: Bool, latestClip: String?, hasFullAccess: Bool) {
        if self.showGlobe != showGlobe {
            self.showGlobe = showGlobe
            grids[.qwerty]?.setRows(KeyboardLayout.qwerty(showGlobe: showGlobe))
            installGlobeButton()
        }
        let candChanged = self.candidates != candidates
        let clipChanged = self.latestClip != latestClip || self.hasFullAccess != hasFullAccess
        // F26-fix：英文切回中文时清掉英文遗留的单次 Shift / 大写锁定。中文态键帽本来就显示大写，
        // 残留状态肉眼看不出，会把 vsgo 打成 VSGO / 「V僧哦」；中文态内主动点 Shift 不受影响（只在切入中文的这一刻清）。
        // 中英切换（含主键盘「中/英」、引擎随输入框自动切换）都经 refreshUI → configure，末尾 refreshDynamic 刷新 Shift 图标
        if self.asciiMode && !asciiMode && shiftState != .off {
            shiftState = .off
        }
        self.asciiMode = asciiMode
        self.schemeTitle = schemeTitle
        self.returnLabel = returnLabel
        self.returnAccent = returnAccent
        let previous = self.candidates
        self.candidates = candidates
        self.hasMoreCandidates = hasMoreCandidates
        self.latestClip = latestClip
        self.hasFullAccess = hasFullAccess
        if currentPage == .candidates && candChanged {
            // 续读只在末尾追加：保留已有按钮与滚动位置，避免翻页时跳回顶部
            if !previous.isEmpty, candidates.count > previous.count, Array(candidates.prefix(previous.count)) == previous {
                appendCandidates(from: previous.count)
            } else {
                rebuildCandidates()
            }
        }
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
        // 副符号显隐的唯一来源：没有副符号的键（123 / 中 / 空格 / 换行 / 返回…）一律隐藏，文字居中
        switch s.action {
        case .letter: c.setHint(s.hint)
        case .text: c.setHint(asciiMode ? (s.asciiHint ?? s.hint) : s.hint)
        default: c.setHint(nil)
        }
        switch s.action {
        case .letter(let ch):
            // 英文态：Shift 关显示小写 23.5pt，单次 / 锁定显示大写 22pt（tokens.json letterLower / letterUpper）；
            // F26：中文态键帽一律显示大写（同微信，仅视觉），点按仍按 shiftState 发小写编码给 Rime（见 fire）
            let upper = shiftState != .off || !asciiMode
            c.setText(upper ? ch.uppercased() : ch,
                      font: .systemFont(ofSize: upper ? KeyboardTheme.letterUpperSize : KeyboardTheme.letterLowerSize))
        case .text:
            c.setText(asciiMode ? (s.asciiLabel ?? s.label) : s.label)
        case .shift:
            c.setIcon(shiftState == .off ? .shift : (shiftState == .once ? .shiftOnce : .shiftLock))
        case .space:
            if s.label.isEmpty {
                // C2: 只有 QWERTY 空格键显示当前输入方案（15pt 次级色），其他页显示「空格」
                c.setText(asciiMode ? "英文" : schemeTitle,
                          font: .systemFont(ofSize: KeyboardTheme.schemeSize), color: KeyboardTheme.secondaryText)
            }
        case .toggleAscii:
            c.setText(asciiMode ? "英" : "中")
        case .toggleSymbolLang:
            c.setSegments([("中", !symbolsAscii), ("/", false), ("英", symbolsAscii)])
        case .returnKey:
            c.styleOverride = returnAccent ? .accent : nil
            c.setText(returnLabel)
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
        emojiBoard.frame = bounds
        let b = content.bounds
        for g in grids.values { g.frame = b }
        let rowH = KeyboardTheme.keyHeight
        let footerH = min(rowH, (b.height - KeyboardTheme.verticalGap * 3) / 4)
        panelFooter.frame = CGRect(x: 0, y: b.height - footerH, width: b.width, height: footerH)
        panelBody.frame = CGRect(x: 0, y: 0, width: b.width, height: b.height - footerH - KeyboardTheme.verticalGap)
        let pb = panelBody.bounds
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
        candButtons = []
        moreRequestedAt = -1
        appendCandidates(from: 0)
        candScroll.setContentOffset(.zero, animated: false)
    }

    private func appendCandidates(from start: Int) {
        for idx in start..<candidates.count {
            let b = UIButton(type: .custom)
            b.setTitle(candidates[idx].text, for: .normal)
            b.setTitleColor(idx == 0 ? KeyboardTheme.candidateHighlight : KeyboardTheme.text, for: .normal)
            b.titleLabel?.font = .systemFont(ofSize: KeyboardTheme.candidateSize, weight: idx == 0 ? .medium : .regular)
            b.titleLabel?.adjustsFontSizeToFitWidth = true
            b.titleLabel?.minimumScaleFactor = 0.6
            b.backgroundColor = KeyboardTheme.keyBack
            b.layer.cornerRadius = KeyboardTheme.keyCornerRadius
            // 索引是 Rime 全局候选索引，续读追加后仍然准确
            b.addAction(UIAction { [weak self] _ in
                self?.haptics.fire(.light)
                self?.onSelectCandidate?(idx)
            }, for: .touchUpInside)
            candScroll.addSubview(b)
            candButtons.append(b)
        }
        layoutCandidates()
    }

    /// 展开面板滚到距底部不足两屏时续读下一批候选（每个候选数只请求一次）。
    private func requestMoreCandidatesIfNeeded() {
        guard currentPage == .candidates, hasMoreCandidates, moreRequestedAt != candidates.count else { return }
        let remaining = candScroll.contentSize.height - (candScroll.contentOffset.y + candScroll.bounds.height)
        guard remaining < candScroll.bounds.height * 2 else { return }
        moreRequestedAt = candidates.count
        onLoadMoreCandidates?()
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
        requestMoreCandidatesIfNeeded()
    }

    // MARK: - 触摸

    private var activeGrid: KeyGridView? {
        currentPage.isKeyGrid ? grids[currentPage] : panelFooter
    }

    private func cell(at p: CGPoint) -> KeyCell? {
        guard currentPage != .emoji, let g = activeGrid else { return nil }
        if !currentPage.isKeyGrid && panelBody.frame.contains(content.convert(p, from: self)) { return nil }
        return g.cell(at: g.convert(p, from: self))
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        // 屏幕上只有这次新落下的手指时，残留的触摸状态（系统丢了 ended / cancelled）一律作废，
        // 免得 touchStates.count != 1 永久封死「清空」，或把残留点击当成快速连打补发
        if let all = event?.allTouches, all.count == touches.count, !touchStates.isEmpty {
            cancelAllTouches()
        }
        for t in touches {
            // 多指竞争：按着的退格不再能转为清空；已弹出「清空」预览的直接取消（零删除）
            for st in touchStates.values where st.backspace != nil {
                if st.backspace == .armed {
                    cancelBackspace(st)
                } else {
                    st.clearAllowed = false
                }
            }
            let loc = t.location(in: self)
            // F26：新手指命中有效键就先震，再同步提交上一键（提交顺序不变），
            // 触感不再被上一键的 Rime 计算与候选栏刷新拖后
            let hapticDone = cell(at: loc) != nil
            if hapticDone { haptics.fire(.key) }
            // 快速连打：新手指落下时，上一根还没抬起的普通点击立即生效；已在上滑预览的直接上屏副符号；
            // 横滑移光标与已打开的长按气泡不受影响
            for st in touchStates.values where !st.consumed && !st.sliding && st.popup == nil {
                st.longPressTimer?.invalidate()
                st.consumed = true
                st.cell?.pressed = false
                if let text = st.swipeText {
                    hidePreview(st)
                    onDirectText?(text)
                } else if let c = st.cell {
                    fire(c)
                }
            }
            // 上一键可能切了页（123 / 符号 / 返回），按提交后的页面重新命中
            let c = cell(at: loc)
            let st = TouchState(cell: c, start: loc)
            touchStates[ObjectIdentifier(t)] = st
            guard let c else { continue }
            c.pressed = true
            if !hapticDone { haptics.fire(.key) }
            switch c.spec.action {
            case .backspace:
                st.consumed = true
                if currentPage.isKeyGrid {
                    // 按下先不删字（误触可上滑反悔）；只有原始触点就在退格键上的单指手势能转为清空
                    st.backspace = .pending
                    st.clearAllowed = touchStates.count == 1
                    scheduleBackspaceRepeat(st)
                } else {
                    // 剪贴板 / 展开候选面板底栏：纯退格
                    startBackspaceRepeat()
                }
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
            st.lastLocation = loc
            if st.backspace != nil {
                moveBackspace(st, to: loc)
                continue
            }
            if st.popup != nil {
                updatePopup(st, at: loc)
                continue
            }
            if st.consumed && !st.sliding { continue }
            if st.sliding {
                let step: CGFloat = 9
                let delta = Int((loc.x - st.lastSlideX) / step)
                if delta != 0 {
                    onMoveCursor?(delta)
                    st.lastSlideX += CGFloat(delta) * step
                    st.slideSteps += abs(delta)
                    haptics.selectionChanged()
                }
                continue
            }
            let dx = loc.x - st.start.x
            let dy = loc.y - st.start.y
            // 上滑出副符号：以按下的键为准；回到原键附近退出，松手按普通点击
            if st.swipeText != nil {
                if dy > Self.swipeUpExit {
                    hidePreview(st)
                    st.swipeText = nil
                    st.pressAnchor = loc
                } else {
                    continue
                }
            } else if let o = st.origin, let text = swipeUpText(o),
                      dy <= -Self.swipeUpTravel, abs(dy) > abs(dx) * Self.dominance {
                st.longPressTimer?.invalidate()
                if st.cell !== o {
                    st.cell?.pressed = false
                    st.cell = o
                    o.pressed = true
                }
                st.swipeText = text
                showPreview(st, text: text, over: o)
                continue
            }
            // C3 体验：字母键 / 空格键左右滑动平滑移动光标（锁定后不再触发上滑）。资格按起始键判定：
            // 字母键 24pt、空格键 16pt 起滑；起滑后再走满一步（9pt）才真正移动光标并消费原键
            if let o = st.origin, o.spec.slidesCursor, abs(dx) >= o.spec.slideCursorTravel,
               abs(dx) > abs(dy) * Self.dominance, canSlideCursor() {
                st.sliding = true
                haptics.prepareSelection()
                st.longPressTimer?.invalidate()
                st.lastSlideX = loc.x
                st.cell?.pressed = false
                continue
            }
            if hypot(loc.x - st.pressAnchor.x, loc.y - st.pressAnchor.y) >= Self.longPressSlop {
                st.longPressTimer?.invalidate()
            }
            let c = cell(at: loc)
            // 换键滞回：手指须越出当前键边界横向 5.5pt 或纵向 7pt 才换到相邻键，压线 1pt 抖动不换键
            if let cur = st.cell, c !== cur,
               cur.convert(cur.bounds, to: self)
                   .insetBy(dx: -Self.switchKeyHysteresisX, dy: -Self.switchKeyHysteresisY).contains(loc) {
                continue
            }
            if c !== st.cell {
                st.cell?.pressed = false
                st.longPressTimer?.invalidate()
                st.cell = c
                st.pressAnchor = loc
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
            if let phase = st.backspace {
                var final = phase
                var linger = false
                if fireKeys, phase == .pending || phase == .armed {
                    // 抬指终点复核：快甩最后一帧 touchesMoved 可能还没到阈值，回拖也可能只发生在最后一段
                    let loc = t.location(in: self)
                    st.lastLocation = loc
                    moveBackspace(st, to: loc)
                    final = st.backspace ?? phase
                    linger = phase == .pending && final == .armed
                }
                endBackspace(st, phase: final, fire: fireKeys, lingerPreview: linger)
                continue
            }
            if let popup = st.popup {
                let picked = popup.selectedIndex.map { popup.items[$0] }
                hidePopup(st)
                if fireKeys, let picked { commitPopupPick(picked, from: st.popupCell) }
                continue
            }
            if let text = st.swipeText {
                hidePreview(st)
                if fireKeys && !st.consumed { onDirectText?(text) }
                continue
            }
            switch st.cell?.spec.action {
            case .backspace?:
                if !touchStates.values.contains(where: { $0.cell?.spec.action == .backspace }) { stopBackspaceRepeat() }
            default:
                if fireKeys && !st.consumed && !st.sliding, let c = st.cell {
                    fire(c)
                } else if fireKeys && !st.consumed && st.sliding && st.slideSteps == 0, let o = st.origin {
                    // 进入横滑预备态但光标一步没动：不吞键，按起始键普通点击
                    fire(o)
                }
            }
        }
    }

    /// 作废所有进行中的触摸：释放计时器与气泡并清空 touchStates（之后这些手指的 moved / ended 都会被忽略）。
    /// 切页与键盘消失（viewWillDisappear）时调用，防止残留状态让 touchStates.count != 1 永久封死「清空」。
    func cancelAllTouches() {
        for st in touchStates.values {
            if st.backspace != nil { cancelBackspace(st) }
            st.backspaceTimer?.invalidate()
            st.backspaceTimer = nil
            st.longPressTimer?.invalidate()
            st.cell?.pressed = false
            st.consumed = true
            hidePreview(st)
            hidePopup(st)
            st.swipeText = nil
        }
        touchStates.removeAll()
        stopBackspaceRepeat()
    }

    /// 键帽顶部副符号：上滑上屏；没有长按候选表的键长按也上屏它
    private func swipeUpText(_ c: KeyCell) -> String? {
        let text = asciiMode ? (c.spec.asciiHint ?? c.spec.hint) : c.spec.hint
        return text?.isEmpty == false ? text : nil
    }

    private func popupTable(_ c: KeyCell) -> (items: [String], defaultIndex: Int)? {
        guard currentPage == .qwerty else { return nil }
        return KeyboardLayout.longPressPopup(c.spec.popupID, asciiMode: asciiMode)
    }

    private func scheduleLongPress(_ st: TouchState) {
        guard let c = st.cell else { return }
        let table = popupTable(c)
        let hint = swipeUpText(c)
        guard table != nil || hint != nil else { return }
        st.longPressTimer = Timer.scheduledTimer(withTimeInterval: KeyboardTheme.longPress, repeats: false) { [weak self, weak st, weak c] _ in
            guard let self, let st, let c, st.isPlainTap, st.cell === c else { return }
            self.haptics.fire(.longPress)
            if let table {
                self.showPopup(st, table: table, over: c)
            } else if let hint {
                st.consumed = true
                self.onDirectText?(hint)
            }
        }
    }

    // MARK: - 按键气泡

    private var popupHostView: UIView { popupHost ?? self }

    private func showPreview(_ st: TouchState, text: String, over c: KeyCell) {
        hidePreview(st)
        let host = popupHostView
        // 单字副符号 46pt 宽；「清空」等双字预览加宽，不缩字也不裁切
        let wide = text.count > 1
        let v = KeyPopupView(items: [text], selectedIndex: nil,
                             cellWidth: wide ? KeyPopupView.wideItemWidth : KeyPopupView.previewWidth,
                             fontSize: wide ? 20 : 24)
        v.place(in: host, above: c.convert(c.bounds, to: host), anchorIndex: 0)
        st.preview = v
    }

    private func hidePreview(_ st: TouchState) {
        st.preview?.removeFromSuperview()
        st.preview = nil
    }

    private func showPopup(_ st: TouchState, table: (items: [String], defaultIndex: Int), over c: KeyCell) {
        let host = popupHostView
        let idx = max(0, min(table.defaultIndex, table.items.count - 1))
        let v = KeyPopupView(items: table.items, selectedIndex: idx)
        v.place(in: host, above: c.convert(c.bounds, to: host), anchorIndex: idx)
        haptics.prepareSelection()
        st.popup = v
        st.popupCell = c
    }

    private func hidePopup(_ st: TouchState) {
        st.popup?.removeFromSuperview()
        st.popup = nil
    }

    /// 长按气泡打开后左右拖选；手指明显下拖出键盘则取消高亮（松手不输入），拖回恢复
    private func updatePopup(_ st: TouchState, at loc: CGPoint) {
        guard let popup = st.popup, let c = st.popupCell else { return }
        let key = c.convert(c.bounds, to: self)
        let bottomRow = key.maxY >= bounds.height - Self.contentInsets.bottom - 2
        let cancelled = loc.y > bounds.height + 12
            || loc.y - key.maxY > 72
            || (!bottomRow && loc.y > bounds.height - 6)
        let idx: Int? = cancelled ? nil : popup.index(atX: popup.convert(loc, from: self).x)
        guard idx != popup.selectedIndex else { return }
        popup.select(idx)
        if idx != nil { haptics.selectionChanged() }
    }

    /// 长按选出的字符（大写 / 小写 / 带声调字母、标点）直接上屏，不经过拼音组合
    private func commitPopupPick(_ text: String, from c: KeyCell?) {
        // F23：逗号 / 句号气泡里的「换行」插入真正的换行符，绝不上屏汉字「换行」
        onDirectText?(text == KeyboardLayout.newlinePopupItem ? "\n" : text)
        if case .letter? = c?.spec.action, shiftState == .once {
            shiftState = .off
            refreshDynamic()
        }
    }

    // MARK: - 退格状态机（behaviors.backspaceSwipeClear）

    /// pending 满 400ms 进入连删：立即删 1 字，之后每 80ms 删 1 字；手指移出退格热区时跳过（回到热区继续）
    private func scheduleBackspaceRepeat(_ st: TouchState) {
        st.backspaceTimer?.invalidate()
        st.backspaceTimer = Timer.scheduledTimer(withTimeInterval: Self.backspaceDelay, repeats: false) { [weak self, weak st] _ in
            guard let self, let st, st.backspace == .pending, !st.repeatPaused else { return }
            // 到期复核最新触点：已向上拉超过 6pt 或滑出退格热区时不进入连删、不锁死清空，等回到热区再计时
            guard self.isInBackspaceHotZone(st), st.start.y - st.lastLocation.y <= Self.clearPauseTravel else {
                st.repeatPaused = true
                st.backspaceTimer = nil
                return
            }
            st.backspace = .repeating
            st.clearAllowed = false
            self.onBackspace?()
            st.backspaceTimer = Timer.scheduledTimer(withTimeInterval: Self.backspaceInterval, repeats: true) { [weak self, weak st] _ in
                guard let self, let st, st.backspace == .repeating, self.isInBackspaceHotZone(st) else { return }
                self.onBackspace?()
            }
        }
    }

    private func isInBackspaceHotZone(_ st: TouchState) -> Bool {
        guard let c = st.origin else { return false }
        return c.convert(c.bounds, to: self).insetBy(dx: -Self.backspaceHotZoneSlop, dy: -Self.backspaceHotZoneSlop)
            .contains(st.lastLocation)
    }

    private func moveBackspace(_ st: TouchState, to loc: CGPoint) {
        let dx = loc.x - st.start.x
        let up = st.start.y - loc.y
        switch st.backspace {
        case .pending?:
            if st.clearAllowed, up >= Self.clearTravel, up >= abs(dx) * Self.clearDominance, canClearAll() {
                st.backspace = .armed
                st.backspaceTimer?.invalidate()
                st.backspaceTimer = nil
                if let c = st.origin {
                    showPreview(st, text: Self.clearLabel, over: c)
                }
                haptics.fire(.light)
            } else if up > Self.clearPauseTravel && up >= abs(dx) * Self.clearPauseDominance {
                // 慢速上滑途中暂停连删计时，避免还没滑到清空阈值就开始连删
                if !st.repeatPaused {
                    st.repeatPaused = true
                    st.backspaceTimer?.invalidate()
                    st.backspaceTimer = nil
                }
            } else if st.repeatPaused && up <= Self.clearPauseTravel && isInBackspaceHotZone(st) {
                st.repeatPaused = false
                scheduleBackspaceRepeat(st)
            }
        case .armed?:
            // 回拖到 8pt 以内或横向位移明显反超纵向：取消，本次触摸零删除
            if up < Self.clearCancelTravel || up < abs(dx) * Self.clearCancelDominance { cancelBackspace(st) }
        default:
            break
        }
    }

    private func cancelBackspace(_ st: TouchState) {
        st.backspaceTimer?.invalidate()
        st.backspaceTimer = nil
        hidePreview(st)
        st.cell?.pressed = false
        if st.backspace != nil { st.backspace = .cancelled }
        st.clearAllowed = false
    }

    private func endBackspace(_ st: TouchState, phase: BackspacePhase, fire: Bool, lingerPreview: Bool = false) {
        st.backspaceTimer?.invalidate()
        st.backspaceTimer = nil
        if lingerPreview, fire, let v = st.preview {
            // 快甩抬指才进入清空：预览停留约 120ms 再淡出，清空与「撤回」胶囊照常立即执行
            st.preview = nil
            UIView.animate(withDuration: 0.12, delay: Self.clearPreviewLinger, options: [.beginFromCurrentState]) {
                v.alpha = 0
            } completion: { _ in
                v.removeFromSuperview()
            }
        }
        hidePreview(st)
        guard fire else { return }
        switch phase {
        case .pending: onBackspace?()
        case .armed: if canClearAll() { onClearAll?() }
        case .repeating, .cancelled: break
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
            // F23：123 / 全符号页的独立「换行」换行后自动回主键盘（中英状态不变，同安卓 qiInheritAscii）
            if t == "\n", currentPage == .digits || currentPage == .symbols { setPage(.qwerty) }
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
        case .toggleSymbolLang:
            cancelAllTouches()
            setSymbolsAscii(!symbolsAscii)
            refreshDynamic()
        case .page(let p): setPage(p)
        case .previousPage: closePanel()
        case .command("sync"): onRefreshClipboard?()
        case .command("paste"): if c.enabled { onPasteClipboard?() }
        case .backspace, .globe, .command: break
        }
    }
}

extension KeyboardView: UIScrollViewDelegate {
    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        if scrollView === candScroll { requestMoreCandidatesIfNeeded() }
    }
}
