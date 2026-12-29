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

    let items: [String]
    private let cellWidth: CGFloat
    private let labels: [UILabel]
    private let highlight = UIView()
    private(set) var selectedIndex: Int?

    init(items: [String], selectedIndex: Int?, cellWidth: CGFloat = KeyPopupView.itemWidth, fontSize: CGFloat = 22) {
        self.items = items
        self.cellWidth = cellWidth
        labels = items.map { text in
            let l = UILabel()
            l.text = text
            // F23：双字项（逗号气泡里的「换行」）用较小字号，单行完整显示不裁切
            l.font = .systemFont(ofSize: text.count > 1 && cellWidth < KeyPopupView.wideItemWidth ? min(fontSize, 15) : fontSize)
            l.textAlignment = .center
            l.adjustsFontSizeToFitWidth = true
            l.minimumScaleFactor = 0.6
            return l
        }
        super.init(frame: CGRect(origin: .zero, size: CGSize(
            width: Self.inset * 2 + cellWidth * CGFloat(items.count), height: Self.height)))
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
        for (i, l) in labels.enumerated() {
            l.frame = itemFrame(i)
            addSubview(l)
        }
        select(selectedIndex)
    }

    required init?(coder: NSCoder) { fatalError() }

    private func itemFrame(_ i: Int) -> CGRect {
        CGRect(x: Self.inset + cellWidth * CGFloat(i), y: Self.inset,
               width: cellWidth, height: Self.height - Self.inset * 2)
    }

    /// 选中项中心相对气泡左缘的 x，用于让默认项对准被按的键
    func centerX(of i: Int) -> CGFloat { itemFrame(i).midX }

    /// 手指在气泡坐标系的 x 对应的候选项（超出两端取最近一项）
    func index(atX x: CGFloat) -> Int {
        max(0, min(items.count - 1, Int(floor((x - Self.inset) / cellWidth))))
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
        var x = keyFrame.midX - centerX(of: anchorIndex)
        x = max(2, min(x, host.bounds.width - size.width - 2))
        let y = max(0, keyFrame.minY - size.height - 4)
        frame = CGRect(x: x, y: y, width: size.width, height: size.height)
        host.addSubview(self)
    }
}
