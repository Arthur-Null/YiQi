import UIKit

// 微信输入法风格按键气泡（design/mobile-keyboard.json behaviors.swipeUpHint / longPressPopup）：
// - 上滑副符号预览：单字气泡，松手上屏该副符号；
// - 长按多候选：单行圆角气泡，默认项品牌绿实底白字，手指不抬起左右拖选，松手上屏，下拖出键盘取消。
// 白底 / 深色 #2E2E30（pillBack）、圆角 10pt、淡阴影，深浅色随系统动态切换。
final class KeyPopupView: UIView {
    static let height: CGFloat = 44
    static let itemWidth: CGFloat = 38
    static let previewWidth: CGFloat = 46
    /// 双字预览（退格上滑「清空」）
    static let wideItemWidth: CGFloat = 64
    static let inset: CGFloat = 3
    static let cornerRadius: CGFloat = 10
    /// F25：多候选气泡里含汉字的多字功能项（「换行」）加宽到单格的 1.65 倍，并用分隔线与相邻单字标点隔开（对标微信）
    static let wideItemScale: CGFloat = 1.65
    static let wideItemFontSize: CGFloat = 16
    /// 加宽项与相邻格之间的间隙，竖线画在间隙中线
    static let dividerGap: CGFloat = 6
    static let dividerWidth: CGFloat = 1
    static let dividerHeightRatio: CGFloat = 0.54
    static let dividerColor = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0x45 / 255.0, green: 0x45 / 255.0, blue: 0x4A / 255.0, alpha: 1)
            : UIColor(red: 0xE0 / 255.0, green: 0xE3 / 255.0, blue: 0xE8 / 255.0, alpha: 1)
    }

    static func isWideLabel(_ text: String) -> Bool {
        text.count > 1 && text.unicodeScalars.contains { $0.properties.isIdeographic }
    }

    let items: [String]
    /// 每格真实的左缘与宽度（相对气泡左缘，含 inset 与分隔间隙），绘制、锚点与命中都按它算
    private let itemXs: [CGFloat]
    private let itemWidths: [CGFloat]
    private let labels: [UILabel]
    private let highlight = UIView()
    private(set) var selectedIndex: Int?
    /// 被左右夹回屏内时气泡相对理想位置的平移量（右移为正）。命中时补回，让按下点始终对应默认项
    /// （F25：加宽后左侧多出约 31pt，带地球键的布局里逗号键更靠左，夹边位移可达 40pt）
    private var anchorShift: CGFloat = 0

    init(items: [String], selectedIndex: Int?, cellWidth: CGFloat = KeyPopupView.itemWidth, fontSize: CGFloat = 22) {
        self.items = items
        // 单项预览（上滑副符号、退格「清空」）不参与加宽
        let wide = items.map { items.count > 1 && KeyPopupView.isWideLabel($0) }
        let widths = wide.map { $0 ? (cellWidth * Self.wideItemScale).rounded() : cellWidth }
        // 加宽项与任一邻格之间插入分隔间隙（gapBefore[i]：第 i 格左侧有间隙）
        let gapBefore = items.indices.map { $0 > 0 && (wide[$0] || wide[$0 - 1]) }
        var xs: [CGFloat] = []
        var acc = Self.inset
        for i in items.indices {
            if gapBefore[i] { acc += Self.dividerGap }
            xs.append(acc)
            acc += widths[i]
        }
        itemXs = xs
        itemWidths = widths
        labels = items.enumerated().map { i, text in
            let l = UILabel()
            l.text = text
            // F25：加宽的「换行」格用 16pt 常规字重，单行居中、四周留白
            l.font = .systemFont(ofSize: wide[i] ? min(fontSize, Self.wideItemFontSize) : fontSize)
            l.textAlignment = .center
            l.adjustsFontSizeToFitWidth = true
            l.minimumScaleFactor = 0.6
            return l
        }
        super.init(frame: CGRect(origin: .zero, size: CGSize(
            width: acc + Self.inset, height: Self.height)))
        isUserInteractionEnabled = false
        backgroundColor = KeyboardTheme.pillBack
        layer.cornerRadius = Self.cornerRadius
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.18
        layer.shadowRadius = 6
        layer.shadowOffset = CGSize(width: 0, height: 2)

        highlight.backgroundColor = KeyboardTheme.accentBack
        highlight.layer.cornerRadius = 7
        highlight.isHidden = true
        addSubview(highlight)
        let lineH = ((Self.height - Self.inset * 2) * Self.dividerHeightRatio).rounded()
        for i in items.indices where gapBefore[i] {
            let line = UIView()
            line.backgroundColor = Self.dividerColor
            line.frame = CGRect(x: xs[i] - Self.dividerGap / 2 - Self.dividerWidth / 2,
                                y: (Self.height - lineH) / 2, width: Self.dividerWidth, height: lineH)
            addSubview(line)
        }
        for (i, l) in labels.enumerated() {
            l.frame = itemFrame(i)
            addSubview(l)
        }
        select(selectedIndex)
    }

    required init?(coder: NSCoder) { fatalError() }

    private func itemFrame(_ i: Int) -> CGRect {
        CGRect(x: itemXs[i], y: Self.inset,
               width: itemWidths[i], height: Self.height - Self.inset * 2)
    }

    /// 选中项中心相对气泡左缘的 x，用于让默认项对准被按的键
    func centerX(of i: Int) -> CGFloat { itemFrame(i).midX }

    /// 手指在气泡坐标系的 x 对应的候选项（超出两端取最近一项）。
    /// F25：按每格真实区间 [xStart, xEnd] 判定（格宽不等），相邻两格之间（含分隔间隙）以中线为界
    func index(atX rawX: CGFloat) -> Int {
        let x = rawX + anchorShift
        for i in 0..<max(items.count - 1, 0) {
            let boundary = (itemXs[i] + itemWidths[i] + itemXs[i + 1]) / 2
            if x < boundary { return i }
        }
        return max(items.count - 1, 0)
    }

    func select(_ i: Int?) {
        selectedIndex = i
        if let i {
            highlight.frame = itemFrame(i).insetBy(dx: 1, dy: 1)
            highlight.isHidden = false
        } else {
            highlight.isHidden = true
        }
        for (j, l) in labels.enumerated() {
            l.textColor = j == i ? KeyboardTheme.accentText : KeyboardTheme.text
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        layer.shadowPath = UIBezierPath(roundedRect: bounds, cornerRadius: Self.cornerRadius).cgPath
    }

    /// 放到 host 上：让第 anchorIndex 项的中心对准 keyFrame（host 坐标）正上方，左右夹在 host 内不出屏；
    /// 顶行键的气泡可以盖到候选栏上，但不超出 host 顶部。
    func place(in host: UIView, above keyFrame: CGRect, anchorIndex: Int) {
        let size = bounds.size
        let ideal = keyFrame.midX - centerX(of: anchorIndex)
        let x = max(2, min(ideal, host.bounds.width - size.width - 2))
        anchorShift = x - ideal
        let y = max(0, keyFrame.minY - size.height - 4)
        frame = CGRect(x: x, y: y, width: size.width, height: size.height)
        host.addSubview(self)
    }
}
