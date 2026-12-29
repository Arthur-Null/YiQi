import CoreGraphics

enum KeyboardPage: Equatable {
    case qwerty, digits, number, symbols, emoji, clipboard, candidates

    var isKeyGrid: Bool { [.qwerty, .digits, .number, .symbols].contains(self) }
}

enum KeyStyle { case normal, fn, accent }

enum KeyIcon { case shift, shiftOnce, shiftLock, backspace, emoji, pad, globe, back, settings, clipboard, chevronDown, chevronUp, space }

enum KeyAction: Equatable {
    case letter(String)
    case text(String)
    case shift, backspace, space, returnKey, toggleAscii, globe
    /// 全符号页底行「中/英」：只在中文 / 英文两套符号之间互切，不改主键盘的中英状态
    case toggleSymbolLang
    case page(KeyboardPage)
    case previousPage
    case command(String)
}

struct KeySpec {
    var action: KeyAction
    var label: String = ""
    var asciiLabel: String?
    var hint: String?
    var asciiHint: String?
    var asciiText: String?
    /// 长按多候选气泡的表名（字母本身或 "comma"），见 KeyboardLayout.longPressPopup
    var popupID: String?
    var icon: KeyIcon?
    var width: CGFloat
    var style: KeyStyle = .normal

    var slidesCursor: Bool {
        switch action {
        case .letter, .space: return true
        default: return false
        }
    }

    /// 与功能键相邻时独占中间空隙的键（字母键、空格键），见 KeyGridView.splits
    var prefersGapHits: Bool { slidesCursor }

    /// 横滑移光标的起滑距离：空格键 16pt，字母键 24pt（design/mobile-keyboard.json antiMistouch）
    var slideCursorTravel: CGFloat { action == .space ? 16 : 24 }
}

enum RowItem {
    case key(KeySpec)
    case spacer(CGFloat)
    /// F23：纵向等分的一列独立按键（九宫格左栏 @ % - +），从所在行起跨 rowSpan 行；被跨的后续行在同位置放等宽 spacer
    case stack([KeySpec], rowSpan: Int, width: CGFloat)

    var width: CGFloat {
        switch self {
        case .key(let k): return k.width
        case .spacer(let w): return w
        case .stack(_, _, let w): return w
        }
    }
}

// C2, C3, C6: iOS 键盘布局逐项对齐 design/mobile-keyboard.json（安卓冻结 V1），宽度为整行百分比。
enum KeyboardLayout {
    private static func letters(_ pairs: [(String, String)]) -> [RowItem] {
        // 字母键标签随 Shift 在小写 / 大写之间切换（KeyboardView.refresh），这里存小写
        pairs.map { .key(KeySpec(action: .letter($0.0), label: $0.0, hint: $0.1, popupID: $0.0, width: 10)) }
    }

    private static func texts(_ list: [String], width: CGFloat) -> [RowItem] {
        list.map { .key(KeySpec(action: .text($0), label: $0, width: width)) }
    }

    private static let backspace = KeySpec(action: .backspace, icon: .backspace, width: 13.5, style: .fn)
    private static func returnKey(_ w: CGFloat) -> RowItem { .key(KeySpec(action: .returnKey, width: w, style: .fn)) }
    // 与安卓一致：返回键用箭头图标而不是「返回」二字
    private static func back(_ w: CGFloat) -> RowItem { .key(KeySpec(action: .page(.qwerty), icon: .back, width: w, style: .accent)) }

    static func rows(for page: KeyboardPage, showGlobe: Bool, symbolsAscii: Bool = false) -> [[RowItem]] {
        switch page {
        case .qwerty: return qwerty(showGlobe: showGlobe)
        case .digits: return digits
        case .number: return number
        case .symbols: return symbols(ascii: symbolsAscii)
        case .emoji, .clipboard, .candidates: return []
        }
    }

    static func qwerty(showGlobe: Bool) -> [[RowItem]] {
        var bottom: [RowItem] = []
        if showGlobe {
            bottom.append(.key(KeySpec(action: .page(.digits), label: "123", width: 11, style: .fn)))
            bottom.append(.key(KeySpec(action: .globe, icon: .globe, width: 8, style: .fn)))
        } else {
            bottom.append(.key(KeySpec(action: .page(.digits), label: "123", width: 19, style: .fn)))
        }
        bottom += [
            // F23：英文态（含单次 Shift / 大写锁定）键帽「.」、副标「,」，单击上屏 .、上滑上屏 ,（同微信英文）
            .key(KeySpec(action: .text("，"), label: "，", asciiLabel: ".", hint: "。", asciiHint: ",", asciiText: ".",
                         popupID: "comma", width: 10)),
            .key(KeySpec(action: .space, width: 38)),
            .key(KeySpec(action: .toggleAscii, width: 11, style: .fn)),
            returnKey(22),
        ]
        return [
            letters([("q", "1"), ("w", "2"), ("e", "3"), ("r", "4"), ("t", "5"),
                     ("y", "6"), ("u", "7"), ("i", "8"), ("o", "9"), ("p", "0")]),
            [.spacer(5)] + letters([("a", "-"), ("s", "/"), ("d", ":"), ("f", ";"), ("g", "("),
                                    ("h", ")"), ("j", "~"), ("k", "“"), ("l", "”")]) + [.spacer(5)],
            [.key(KeySpec(action: .shift, icon: .shift, width: 13.5, style: .fn)), .spacer(1.5)]
                + letters([("z", "@"), ("x", "."), ("c", "#"), ("v", "、"), ("b", "?"), ("n", "!"), ("m", "…")])
                + [.spacer(1.5), .key(backspace)],
            bottom,
        ]
    }

    static let digits: [[RowItem]] = [
        texts(["1", "2", "3", "4", "5", "6", "7", "8", "9", "0"], width: 10),
        // F23：英文态换成微信英文 123 排布 `- / : _ ( ) # & @ "`，逐键半角直接上屏（下划线保留字体基线）
        [
            .key(KeySpec(action: .text("-"), label: "-", width: 10)),
            .key(KeySpec(action: .text("/"), label: "/", width: 10)),
            .key(KeySpec(action: .text(":"), label: ":", width: 10)),
            .key(KeySpec(action: .text("～"), label: "～", asciiLabel: "_", asciiText: "_", width: 10)),
            .key(KeySpec(action: .text("("), label: "(", width: 10)),
            .key(KeySpec(action: .text(")"), label: ")", width: 10)),
            .key(KeySpec(action: .text("…"), label: "…", asciiLabel: "#", asciiText: "#", width: 10)),
            .key(KeySpec(action: .text("@"), label: "@", asciiLabel: "&", asciiText: "&", width: 10)),
            .key(KeySpec(action: .text("“"), label: "“", asciiLabel: "@", asciiText: "@", width: 10)),
            .key(KeySpec(action: .text("”"), label: "”", asciiLabel: "\"", asciiText: "\"", width: 10)),
        ],
        // F23：英文态第 3 行 `. , ? ! … '`（与中文 `。 ， 、 ? ! .` 同格），不再有重复的点号和顿号
        [
            .key(KeySpec(action: .page(.symbols), label: "符号", width: 13, style: .fn)),
            .spacer(2.5),
            .key(KeySpec(action: .text("。"), label: "。", asciiLabel: ".", asciiText: ".", width: 11.5)),
            .key(KeySpec(action: .text("，"), label: "，", asciiLabel: ",", asciiText: ",", width: 11.5)),
            .key(KeySpec(action: .text("、"), label: "、", asciiLabel: "?", asciiText: "?", width: 11.5)),
            .key(KeySpec(action: .text("？"), label: "?", asciiLabel: "!", asciiText: "!", width: 11.5)),
            .key(KeySpec(action: .text("！"), label: "!", asciiLabel: "…", asciiText: "…", width: 11.5)),
            .key(KeySpec(action: .text("."), label: ".", asciiLabel: "'", asciiText: "'", width: 11.5)),
            .spacer(2.5),
            .key(KeySpec(action: .backspace, icon: .backspace, width: 13, style: .fn)),
        ],
        [
            back(14),
            .key(KeySpec(action: .page(.emoji), icon: .emoji, width: 9.5, style: .fn)),
            .key(KeySpec(action: .page(.number), icon: .pad, width: 9.5, style: .fn)),
            // F22：对标微信输入法，空格右侧（主键盘「中/英」所在 67%–78% 热区）直接是独立「换行」键；
            // F23：换行后自动回主键盘（KeyboardView.fire），中英不变
            .key(KeySpec(action: .space, label: "空格", width: 33)),
            .key(KeySpec(action: .text("\n"), label: "换行", width: 12, style: .fn)),
            returnKey(22),
        ],
    ]

    // F23：左栏对标微信九宫格，上三行总高四等分为 @ % - + 四个独立键（+ 可直接点，- 上滑出 + 保留）
    static let number: [[RowItem]] = [
        [
            .stack([
                KeySpec(action: .text("@"), label: "@", width: 18, style: .fn),
                KeySpec(action: .text("%"), label: "%", width: 18, style: .fn),
                KeySpec(action: .text("-"), label: "-", hint: "+", width: 18, style: .fn),
                KeySpec(action: .text("+"), label: "+", width: 18, style: .fn),
            ], rowSpan: 3, width: 18),
        ] + texts(["1", "2", "3"], width: 21) + [
            .key(KeySpec(action: .backspace, icon: .backspace, width: 19, style: .fn)),
        ],
        [
            .spacer(18),
        ] + texts(["4", "5", "6"], width: 21) + [
            .key(KeySpec(action: .space, label: "空格", width: 19)),
        ],
        [
            .spacer(18),
        ] + texts(["7", "8", "9"], width: 21) + [
            .key(KeySpec(action: .page(.emoji), icon: .emoji, width: 19)),
        ],
        [
            back(18),
            .key(KeySpec(action: .page(.symbols), label: "符号", width: 21)),
            .key(KeySpec(action: .text("0"), label: "0", width: 21)),
            .key(KeySpec(action: .text("."), label: ".", width: 21)),
            returnKey(19),
        ],
    ]

    // F20：全符号页分中文 / 英文两套，同键位一一对应（design/mobile-keyboard.json pages.symbols / symbolsEn）。
    // 每个键上屏的就是键帽上的字，与主键盘中英状态无关；进入时跟随主键盘中英，底行「中/英」只切本页符号集。
    private static let symbolsZh: [[String]] = [
        ["_", "—", ";", "|", "%", "+", "-", "×", "÷", "="],
        ["【", "】", "{", "}", "《", "》", "#", "$", "&", "·"],
        ["「", "」", "<", ">", "^", "*"],
    ]
    private static let symbolsEn: [[String]] = [
        ["_", "~", ";", "|", "%", "+", "-", "*", "/", "="],
        ["[", "]", "{", "}", "<", ">", "#", "$", "&", "\\"],
        ["'", "\"", "`", ":", "!", "?"],
    ]

    static func symbols(ascii: Bool) -> [[RowItem]] {
        let t = ascii ? symbolsEn : symbolsZh
        return [
            texts(t[0], width: 10),
            texts(t[1], width: 10),
            [.key(KeySpec(action: .page(.digits), label: "123", width: 13.5, style: .fn)), .spacer(1.5)]
                + texts(t[2], width: 11.6)
                + [.spacer(1.5), .key(backspace)],
            [
                back(14),
                .key(KeySpec(action: .toggleSymbolLang, label: "中/英", width: 14, style: .fn)),
                .key(KeySpec(action: .space, label: "空格", width: 32)),
                // 独立「换行」：直接插入换行符，不走回车键的发送 / 搜索动作；F23：换行后自动回主键盘
                .key(KeySpec(action: .text("\n"), label: "换行", width: 18, style: .fn)),
                returnKey(22),
            ],
        ]
    }

    // 剪贴板 / 展开候选面板底栏：← | 空格 | 退格（表情面板有自己的分类导航底栏，见 EmojiBoard）
    static let panelFooter: [RowItem] = [
        .key(KeySpec(action: .previousPage, icon: .back, width: 20, style: .fn)),
        .key(KeySpec(action: .space, label: "空格", width: 60)),
        .key(KeySpec(action: .backspace, icon: .backspace, width: 20, style: .fn)),
    ]

    // 剪贴板面板底栏：← | 同步 | 粘贴全文
    static let clipboardFooter: [RowItem] = [
        .key(KeySpec(action: .previousPage, icon: .back, width: 20, style: .fn)),
        .key(KeySpec(action: .command("sync"), label: "同步", width: 24, style: .fn)),
        .key(KeySpec(action: .command("paste"), label: "粘贴全文", width: 56, style: .accent)),
    ]

    // 长按微信风单行多候选气泡：逐项取自 design/mobile-keyboard.json behaviors.longPressPopup（微信输入法 4.0.2 实测）。
    // 默认项（defaultIndex）对准被按的键；右半屏键的默认项在右端，贴近原键。
    private static let letterPopups: [String: (items: [String], defaultIndex: Int)] = [
        "a": (["A", "a", "ā", "á", "ǎ", "à"], 0),
        "e": (["E", "e", "ē", "é", "ě", "è"], 0),
        "i": (["ī", "í", "ǐ", "ì", "I", "i"], 4),
        "o": (["ō", "ó", "ǒ", "ò", "o", "O"], 5),
        "u": (["ū", "ú", "ǔ", "ù", "U", "u"], 4),
        "v": (["V", "v", "ü", "ǖ", "ǘ", "ǚ", "ǜ"], 0),
        "q": (["Q", "q"], 0),
        "w": (["W", "w"], 0),
        "r": (["R", "r"], 0),
        "t": (["T", "t"], 0),
        "y": (["y", "Y"], 1),
        "p": (["p", "P"], 1),
        "s": (["S", "s"], 0),
        "d": (["D", "d"], 0),
        "f": (["F", "f"], 0),
        "g": (["G", "g"], 0),
        "h": (["h", "H"], 1),
        "j": (["j", "J"], 1),
        "k": (["k", "K"], 1),
        "l": (["l", "L"], 1),
        "z": (["Z", "z"], 0),
        "x": (["X", "x"], 0),
        "c": (["C", "c"], 0),
        "b": (["B", "b"], 0),
        "n": (["N", "n"], 0),
        "m": (["m", "M"], 1),
    ]
    // F23：最左加「换行」（选中插入换行符 U+000A，不上屏汉字），默认项仍是第 2 项（中文「。」/ 英文「,」）
    static let newlinePopupItem = "换行"
    private static let commaZhPopup = ([newlinePopupItem, "。", "？", "！", "、", "@", "…"], 1)
    private static let commaEnPopup = ([newlinePopupItem, ",", "?", "!", "@", ";", ":"], 1)

    static func longPressPopup(_ id: String?, asciiMode: Bool) -> (items: [String], defaultIndex: Int)? {
        guard let id else { return nil }
        if id == "comma" { return asciiMode ? commaEnPopup : commaZhPopup }
        return letterPopups[id]
    }

    static let enterLabels: [String: String] = [
        "go": "前往", "done": "完成", "next": "下一步", "pre": "上一步",
        "search": "搜索", "send": "发送", "default": "换行",
    ]
}
