import UIKit

// C6: 与安卓版一炁键盘（微信输入法风格）一致的浅色 / 深色配色与尺寸，取自 design/tokens.json 的 mobileKeyboard，自动跟随系统深浅色切换。
enum KeyboardTheme {
    private static func dynamic(light: UInt32, dark: UInt32) -> UIColor {
        UIColor { traits in
            color(traits.userInterfaceStyle == .dark ? dark : light)
        }
    }

    static func color(_ hex: UInt32, alpha: CGFloat = 1.0) -> UIColor {
        UIColor(
            red: CGFloat((hex >> 16) & 0xFF) / 255.0,
            green: CGFloat((hex >> 8) & 0xFF) / 255.0,
            blue: CGFloat(hex & 0xFF) / 255.0,
            alpha: alpha
        )
    }

    static let background = dynamic(light: 0xE4E6EB, dark: 0x1E1E20)
    static let keyBack = dynamic(light: 0xFFFFFF, dark: 0x4A4A4D)
    static let keyHighlight = dynamic(light: 0xC8CDD6, dark: 0x343437)
    static let fnBack = dynamic(light: 0xC8CDD6, dark: 0x343437)
    static let fnHighlight = dynamic(light: 0xB8BEC8, dark: 0x2A2A2D)
    static let accentBack = dynamic(light: 0x2FB36D, dark: 0x2BAA66)
    static let accentHighlight = dynamic(light: 0x27975C, dark: 0x228F55)
    static let accentText = UIColor.white
    static let text = dynamic(light: 0x1F1F1F, dark: 0xF5F5F7)
    static let hint = dynamic(light: 0x8E929B, dark: 0xA6A6AC)
    /// 空格键方案名、表情面板未选中标签等次级文字（tokens.json secondaryText）
    static let secondaryText = dynamic(light: 0x6B6F78, dark: 0xB8BAC1)
    static let candidateHighlight = dynamic(light: 0x2FB36D, dark: 0x3CC87D)
    static let pillBack = dynamic(light: 0xFFFFFF, dark: 0x2E2E30)

    static let keyCornerRadius: CGFloat = 6
    // F26 键帽轮廓（tokens.json mobileKeyboard.keyChrome）：浅色底影加深到 0.22、偏移 (0, 1)，并加 0.5pt 黑 6% 细描边，
    // 让浅灰底上的白键边界清晰；深色维持原 0.13 底影、不描边，避免脏边
    static let keyShadowOffset = CGSize(width: 0, height: 1)
    static let keyShadowOpacityLight: Float = 0.22
    static let keyShadowOpacityDark: Float = 0.13
    static let keyOutlineWidth: CGFloat = 0.5
    static let keyOutlineLight = UIColor.black.withAlphaComponent(0.06)
    static let clipboardPillRadius: CGFloat = 16
    static let topBarHeight: CGFloat = 42
    // design/mobile-keyboard.json antiMistouch：对标微信输入法的纵向键距（行距 10pt，减少跨行误触）；
    // F26：键高 48 → 44pt，393pt 屏上键帽宽高比约 0.77（对齐 iOS 微信 / 系统键盘的方正比例），按键区总高 218pt
    static let keyHeight: CGFloat = 44
    static let horizontalGap: CGFloat = 5
    static let verticalGap: CGFloat = 10
    static let longPress: TimeInterval = 0.42
    static let clipboardSuggestionTimeout: Int64 = 100_000

    // 字号角色，取自 design/tokens.json mobileKeyboard.typography（iOS 列）
    // F26：字母整体饱满一档（小写 22 → 23.5、大写 20.5 → 22；中文态键帽显示大写，用 letterUpper）
    static let letterLowerSize: CGFloat = 23.5
    static let letterUpperSize: CGFloat = 22
    static let hintSize: CGFloat = 9
    static let digitsSize: CGFloat = 20
    static let functionLatinSize: CGFloat = 15
    static let functionCJKSize: CGFloat = 15
    static let schemeSize: CGFloat = 15
    static let candidateSize: CGFloat = 19
    static let preeditSize: CGFloat = 13
    static let panelTabSize: CGFloat = 14
    static let emojiSize: CGFloat = 27

    // 表情面板，取自 design/tokens.json mobileKeyboard.emojiPanel
    static let emojiRowHeight: CGFloat = 40
    static let emojiVisibleRows = 4
    static let emojiBodyPadding: CGFloat = 11
    static let emojiFooterHeight: CGFloat = 44
    static let emojiFooterKeyWidth: CGFloat = 44
    static let emojiCategoryWidth: CGFloat = 36

    /// iOS 26 起滚动视图默认在边缘加模糊渐隐；候选栏只有一行高，上下两条模糊带会把整行候选糊掉，键盘里一律关闭。
    /// CI 的 Xcode 16（iOS 18 SDK）编译期没有这组 API：新编译器直接调用，旧编译器走 ObjC 运行时，
    /// 这样旧 SDK 编出的包装到 iOS 26 及以后的设备上也照样生效。
    static func disableEdgeEffects(_ scroll: UIScrollView) {
        guard #available(iOS 26.0, *) else { return }
        #if compiler(>=6.2)
        scroll.topEdgeEffect.isHidden = true
        scroll.bottomEdgeEffect.isHidden = true
        scroll.leftEdgeEffect.isHidden = true
        scroll.rightEdgeEffect.isHidden = true
        #else
        hideEdgeEffectsAtRuntime(scroll)
        #endif
    }

    /// 通过属性名在运行时取出 UIScrollEdgeEffect 并设 hidden；系统没有这些属性时什么也不做。
    static func hideEdgeEffectsAtRuntime(_ scroll: UIScrollView) {
        for key in ["topEdgeEffect", "bottomEdgeEffect", "leftEdgeEffect", "rightEdgeEffect"] {
            guard scroll.responds(to: NSSelectorFromString(key)),
                  let effect = scroll.value(forKey: key) as? NSObject,
                  effect.responds(to: NSSelectorFromString("setHidden:")) else { continue }
            effect.setValue(true, forKey: "hidden")
        }
    }
}
