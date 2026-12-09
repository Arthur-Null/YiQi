import UIKit

// C6: 与安卓 QiIcons.kt 同一套 24×24 线框图标（Shift 三态 / 退格 / 表情 / 九宫格 / 返回），保证两端按键图形一致。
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
        case .pad, .globe:
            return []
        }
    }

    /// 模板图，由 UIImageView.tintColor 着色以自动跟随深浅色。
    static func image(_ icon: KeyIcon, size: CGFloat) -> UIImage? {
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
                path.lineWidth = 1.5
                path.lineJoinStyle = .round
                path.lineCapStyle = .round
                if fill { path.fill() }
                path.stroke()
            }
        }
        return img.withRenderingMode(.alwaysTemplate)
    }
}
