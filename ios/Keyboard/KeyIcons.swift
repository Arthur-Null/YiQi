import UIKit

// C6: 与安卓 QiIcons.kt 同一套 24×24 线框图标（Shift 三态 / 退格 / 表情 / 九宫格 / 返回），保证两端按键图形一致。
// 顶栏齿轮 / 剪贴板 / 收起箭头也用同一套线框（墨迹约 18、笔画 1.7），深浅色下轮廓一致，不随 SF Symbols 变体变实心。
enum KeyIcons {
    private static func arrow() -> UIBezierPath {
        let p = UIBezierPath()
        p.move(to: CGPoint(x: 12, y: 3.9))
        p.addLine(to: CGPoint(x: 4.3, y: 12.1))
        p.addLine(to: CGPoint(x: 8.9, y: 12.1))
        p.addLine(to: CGPoint(x: 8.9, y: 17.6))
        p.addLine(to: CGPoint(x: 15.1, y: 17.6))
        p.addLine(to: CGPoint(x: 15.1, y: 12.1))
        p.addLine(to: CGPoint(x: 19.7, y: 12.1))
        p.close()
        return p
    }

    private static func tag() -> UIBezierPath {
        let p = UIBezierPath()
        p.move(to: CGPoint(x: 9.2, y: 5.6))
        p.addLine(to: CGPoint(x: 19.4, y: 5.6))
        p.addArc(withCenter: CGPoint(x: 19.4, y: 7.6), radius: 2, startAngle: -.pi / 2, endAngle: 0, clockwise: true)
        p.addLine(to: CGPoint(x: 21.4, y: 16.4))
        p.addArc(withCenter: CGPoint(x: 19.4, y: 16.4), radius: 2, startAngle: 0, endAngle: .pi / 2, clockwise: true)
        p.addLine(to: CGPoint(x: 9.2, y: 18.4))
        p.addLine(to: CGPoint(x: 2.8, y: 12))
        p.close()
        return p
    }

    private static func line(_ pts: [(CGFloat, CGFloat)]) -> UIBezierPath {
        let p = UIBezierPath()
        p.move(to: CGPoint(x: pts[0].0, y: pts[0].1))
        for pt in pts.dropFirst() { p.addLine(to: CGPoint(x: pt.0, y: pt.1)) }
        return p
    }

    /// 8 齿齿轮外轮廓 + 中心圆，外径 9（墨迹 18）。
    private static func gear() -> [UIBezierPath] {
        let p = UIBezierPath()
        let c = CGPoint(x: 12, y: 12)
        func pt(_ r: CGFloat, _ deg: CGFloat) -> CGPoint {
            let a = deg * .pi / 180
            return CGPoint(x: c.x + r * cos(a), y: c.y + r * sin(a))
        }
        for k in 0..<8 {
            let a = CGFloat(k) * 45 - 90
            let pts = [pt(6.9, a - 16), pt(9, a - 9), pt(9, a + 9), pt(6.9, a + 16)]
            if k == 0 { p.move(to: pts[0]) } else { p.addLine(to: pts[0]) }
            pts.dropFirst().forEach { p.addLine(to: $0) }
        }
        p.close()
        return [p, UIBezierPath(ovalIn: CGRect(x: 9, y: 9, width: 6, height: 6))]
    }

    /// 返回 (路径, 是否填充) 列表，坐标系为 24×24。
    private static func shapes(_ icon: KeyIcon) -> [(UIBezierPath, Bool)] {
        switch icon {
        case .shift: return [(arrow(), false)]
        case .shiftOnce: return [(arrow(), true)]
        case .shiftLock: return [(arrow(), true), (line([(8.9, 21), (15.1, 21)]), false)]
        case .backspace:
            return [(tag(), false), (line([(11.8, 9.4), (16.6, 14.6)]), false), (line([(16.6, 9.4), (11.8, 14.6)]), false)]
        case .back:
            return [(line([(20, 12), (4.8, 12)]), false), (line([(11, 5.8), (4.8, 12), (11, 18.2)]), false)]
        case .emoji:
            let face = UIBezierPath(ovalIn: CGRect(x: 3.2, y: 3.2, width: 17.6, height: 17.6))
            let mouth = UIBezierPath()
            mouth.move(to: CGPoint(x: 8.2, y: 14))
            mouth.addQuadCurve(to: CGPoint(x: 15.8, y: 14), controlPoint: CGPoint(x: 12, y: 18.2))
            return [(face, false), (line([(9, 9.8), (9.01, 9.8)]), false), (line([(15, 9.8), (15.01, 9.8)]), false), (mouth, false)]
        case .settings:
            return gear().map { ($0, false) }
        case .clipboard:
            let body = UIBezierPath(roundedRect: CGRect(x: 5, y: 4.6, width: 14, height: 16.4), cornerRadius: 2.2)
            let clip = UIBezierPath(roundedRect: CGRect(x: 8.6, y: 3, width: 6.8, height: 3.4), cornerRadius: 1.2)
            return [(body, false), (clip, false), (line([(8.8, 11.4), (15.2, 11.4)]), false), (line([(8.8, 15.4), (13.2, 15.4)]), false)]
        case .chevronDown:
            return [(line([(6, 9.2), (12, 15.2), (18, 9.2)]), false)]
        case .chevronUp:
            return [(line([(6, 14.8), (12, 8.8), (18, 14.8)]), false)]
        case .space:
            return [(line([(4.5, 11.5), (4.5, 15.5), (19.5, 15.5), (19.5, 11.5)]), false)]
        case .pad, .globe:
            return []
        }
    }

    /// 模板图，由 UIImageView.tintColor 着色以自动跟随深浅色。
    static func image(_ icon: KeyIcon, size: CGFloat, lineWidth: CGFloat = 1.5) -> UIImage? {
        let color = UIColor.black
        if icon == .globe {
            return UIImage(systemName: "globe", withConfiguration: UIImage.SymbolConfiguration(pointSize: size * 0.72, weight: .regular))?
                .withRenderingMode(.alwaysTemplate)
        }
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: size, height: size))
        let img = renderer.image { ctx in
            let cg = ctx.cgContext
            if icon == .pad {
                let font = UIFont.systemFont(ofSize: size * 0.40, weight: .bold)
                let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
                for (i, s) in ["12", "34"].enumerated() {
                    let str = NSAttributedString(string: s, attributes: attrs)
                    let sz = str.size()
                    str.draw(at: CGPoint(x: (size - sz.width) / 2, y: size * (i == 0 ? 0.06 : 0.48)))
                }
                return
            }
            let scale = size / 24
            cg.scaleBy(x: scale, y: scale)
            color.setStroke()
            color.setFill()
            for (path, fill) in shapes(icon) {
                path.lineWidth = lineWidth
                path.lineJoinStyle = .round
                path.lineCapStyle = .round
                if fill { path.fill() }
                path.stroke()
            }
        }
        return img.withRenderingMode(.alwaysTemplate)
    }
}
