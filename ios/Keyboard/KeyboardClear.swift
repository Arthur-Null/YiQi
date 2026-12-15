import UIKit

extension UITextDocumentProxy {
    /// UIKit 头文件把 documentIdentifier 标成 nonnull，Swift 会桥接成非可选 UUID；
    /// 但切输入框 / 收起键盘时它实际返回 nil，直接读会在桥接处崩溃（SIGTRAP）。改走 ObjC selector 取原始对象，nil 安全。
    var safeDocumentIdentifier: UUID? {
        let selector = NSSelectorFromString("documentIdentifier")
        guard responds(to: selector),
              let value = perform(selector)?.takeUnretainedValue() as? NSUUID else { return nil }
        return value as UUID
    }

    /// 光标所在段落里光标之前的部分（最后一个换行符之后；绝不包含换行符）
    var paragraphBeforeInput: String { TextClearOperation.paragraphTail(documentContextBeforeInput) }

    /// 光标所在段落里光标之后的部分（第一个换行符之前；绝不包含换行符）
    var paragraphAfterInput: String { TextClearOperation.paragraphHead(documentContextAfterInput) }

    /// 光标所在段落为空且没有选区
    var isCurrentParagraphEmpty: Bool {
        paragraphBeforeInput.isEmpty && paragraphAfterInput.isEmpty && (selectedText ?? "").isEmpty
    }
}

/// 退格上滑「清空」的正文事务（design/mobile-keyboard.json behaviors.backspaceSwipeClear.ios，scope = current_paragraph）。
///
/// iOS 只清光标所在的当前段落，绝不越过换行符：单行输入框（聊天框、搜索框）等价于整框清空，
/// 多行正文只清当前段，其他段落一个字都不动。
///
/// 为什么不跨段：UITextDocumentProxy 的上下文按段落截断，光标一旦移进别的段落，proxy 本地缓存会回报上一段的旧内容，
/// 且与正确读数无法区分（iPhone 18 Pro / iOS 27.2 模拟器实测）。段内移动与读取则稳定可靠。
///
/// 事务：
/// 1. 取当前段切片：光标前（最后一个换行之后）+ 选区 + 光标后（第一个换行之前）作为快照；
///    选区跨段、快照超限（2048 UTF-16 / 512 字形）一律放弃，快照为空（空行）什么也不做；
/// 2. 有选区时 insertText(选中文本) 把选区折叠到其末尾（正文不变）；光标后还有本段内容时段内右移到段尾，
///    等宿主经 textDidChange 回传这次移动并安静约 24ms 后，核实光标前正好是快照、光标后为空才开始删除，
///    否则放弃（一个字都没删）；
/// 3. 按快照字形数分批 deleteBackward()（每批 ≤ 8 次，批间让出主线程 12ms）；某批之前读到本段已空就提前停手；
/// 4. 删完后只看当前段切片（不看 hasText：其他段落存在时它恒为 true）：光标前后与选区都为空、隔 40ms 复核仍为空才算成功；
///    光标前仍是快照的严格前缀（合成字形分多次删）且连续读数稳定时受控小批补删（每批 ≤ 8 次），
///    补删量不超过残留字形数，所以绝不会删到换行符；
/// 5. 限额：删除 ≤ 512 次、总耗时 ≤ 1s。中途失败或超时一律不猜测回填。
/// 每次异步续行与写入前都复核会话（documentIdentifier 未变）；切框 / 收键盘即取消，绝不写入新输入框。
/// 捕获的正文只交给调用方存在内存里，不写剪贴板、历史、同步或日志。
final class TextClearOperation {
    enum Outcome {
        /// 已清空当前段，附带按原顺序捕获的段落正文
        case cleared(String)
        /// 当前段本来就是空的（空输入框或空行）
        case empty
        /// 超限、跨段选区、会话失效或上下文不一致，未清空
        case aborted
    }

    static let maxSnapshotUtf16 = 2048
    static let maxGraphemes = 512
    static let maxDeleteSteps = 512
    static let batchSize = 8
    static let timeout: CFTimeInterval = 1.0
    private static let pollInterval: TimeInterval = 0.008
    private static let settleWait: CFTimeInterval = 0.15
    private static let verifyDelay: TimeInterval = 0.04
    private static let batchYield: TimeInterval = 0.012
    private static let maxRereads = 3
    /// 等宿主回传光标移动的时限，以及回传后要求的安静轮询次数
    private static let moveAckWait: CFTimeInterval = 0.3
    private static let ackQuietPolls = 3

    static func paragraphTail(_ s: String?) -> String {
        guard let s else { return "" }
        guard let i = s.lastIndex(where: \.isNewline) else { return s }
        return String(s[s.index(after: i)...])
    }

    static func paragraphHead(_ s: String?) -> String {
        guard let s else { return "" }
        guard let i = s.firstIndex(where: \.isNewline) else { return s }
        return String(s[..<i])
    }

    /// 当前段切片读数
    private struct Slice: Equatable {
        let before: String
        let after: String
        let selected: String
    }

    private let proxy: UITextDocumentProxy
    private let isSessionValid: () -> Bool
    private let completion: (Outcome) -> Void
    private var snapshot = ""
    private var deleteCalls = 0
    private var pendingDeletes = 0
    private var rereads = 0
    private var deadline: CFTimeInterval = 0
    private var finished = false
    /// 事务期间宿主 textDidChange 回传次数（由键盘控制器转发）
    private var hostUpdates = 0

    init(proxy: UITextDocumentProxy, isSessionValid: @escaping () -> Bool, completion: @escaping (Outcome) -> Void) {
        self.proxy = proxy
        self.isSessionValid = isSessionValid
        self.completion = completion
    }

    private var slice: Slice {
        Slice(before: proxy.paragraphBeforeInput, after: proxy.paragraphAfterInput, selected: proxy.selectedText ?? "")
    }

    /// 键盘控制器在每次 textDidChange 时调用：宿主已把最新上下文回传给 proxy
    func hostTextDidChange() {
        hostUpdates += 1
    }

    func start() {
        guard isSessionValid() else {
            finish(.aborted)
            return
        }
        deadline = CACurrentMediaTime() + Self.timeout
        let initial = slice
        // 跨段选区：放弃，正文不动
        if initial.selected.contains(where: \.isNewline) {
            finish(.aborted)
            return
        }
        snapshot = initial.before + initial.selected + initial.after
        if snapshot.isEmpty {
            // 空输入框或空行：什么也不做（不删换行符、不建空撤回）
            finish(.empty)
            return
        }
        if snapshot.utf16.count > Self.maxSnapshotUtf16 || snapshot.count > Self.maxGraphemes {
            finish(.aborted)
            return
        }
        if !initial.selected.isEmpty {
            // 用选中文本替换选区：正文不变，光标落到选区末尾
            proxy.insertText(initial.selected)
            let expected = Slice(before: initial.before + initial.selected, after: initial.after, selected: "")
            settle(until: { $0 == expected }) { $0.moveToParagraphEnd(expected) }
        } else {
            moveToParagraphEnd(initial)
        }
    }

    // MARK: - 续行调度（每次续行前复核会话与总时限）

    private func resume(after delay: TimeInterval, _ next: @escaping (TextClearOperation) -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [self] in
            guard !finished else { return }
            guard isSessionValid() else {
                // 切框 / 收键盘：立即取消，不再向任何输入框写入
                finish(.aborted)
                return
            }
            if CACurrentMediaTime() > deadline {
                finish(.aborted)
                return
            }
            next(self)
        }
    }

    /// 一次移光标 / 删字后要过几毫秒到十几毫秒上下文才生效，期间可能读到旧值或中间态。每 8ms 轮询一次，
    /// 直到读数达到本步预期且连续两次一致再继续；时限内没观察到预期交给 onTimeout（默认放弃）。
    private func settle(until done: @escaping (Slice) -> Bool, onTimeout: ((TextClearOperation) -> Void)? = nil,
                        _ next: @escaping (TextClearOperation) -> Void) {
        let limit = CACurrentMediaTime() + Self.settleWait
        var last: Slice?
        func poll() {
            resume(after: Self.pollInterval) { op in
                let now = op.slice
                if done(now) && now == last {
                    next(op)
                } else if CACurrentMediaTime() >= limit {
                    if let onTimeout { onTimeout(op) } else { op.finish(.aborted) }
                } else {
                    last = now
                    poll()
                }
            }
        }
        poll()
    }

    // MARK: - 段内定位（只移光标，不改正文）

    private func moveToParagraphEnd(_ current: Slice) {
        let target = snapshot
        let atEnd: (Slice) -> Bool = { $0.before == target && $0.after.isEmpty && $0.selected.isEmpty }
        guard !current.after.isEmpty else {
            // 已在段尾：不移光标，核实读数稳定即可开删
            settle(until: atEnd) { $0.beginDelete() }
            return
        }
        // 只在本段内右移：光标后切片在第一个换行符之前截断，所以移动量绝不越过换行
        let mark = hostUpdates
        proxy.adjustTextPosition(byCharacterOffset: current.after.utf16.count)
        awaitMoveAck(since: mark, limit: CACurrentMediaTime() + Self.moveAckWait, matches: atEnd)
    }

    /// 移光标后 proxy 会先在本地乐观更新上下文，宿主随后（实测 14–21ms）再经 textDidChange 回传这次移动。
    /// 若在回传之前就开删，迟到的回传会把本地缓存覆盖成「移动后、删除前」的旧正文，之后的删除再也不回传：
    /// 正文已删空，读数却一直停在整段快照，验证失败、不出撤回（冷启动首次清空偶发）。
    /// 所以必须等到宿主回传过这次移动（hostUpdates 增加）、且之后连续 3 次轮询（约 24ms）既无新回传、读数也不变，
    /// 并核实光标正好在段尾，才开始删除；时限内等不到就放弃（此时一个字都没删）。
    private func awaitMoveAck(since mark: Int, limit: CFTimeInterval, matches: @escaping (Slice) -> Bool) {
        var stable = 0
        var lastSlice: Slice?
        var lastUpdates = -1
        func poll() {
            resume(after: Self.pollInterval) { op in
                let now = op.slice
                if op.hostUpdates > mark, matches(now), now == lastSlice, op.hostUpdates == lastUpdates {
                    stable += 1
                } else {
                    stable = 0
                }
                lastSlice = now
                lastUpdates = op.hostUpdates
                if stable >= Self.ackQuietPolls {
                    op.beginDelete()
                } else if CACurrentMediaTime() >= limit {
                    op.finish(.aborted)
                } else {
                    poll()
                }
            }
        }
        poll()
    }

    // MARK: - 删除（光标在段尾，段落正文已知，分批进行）

    private func beginDelete() {
        guard snapshot.count <= Self.maxDeleteSteps else {
            finish(.aborted)
            return
        }
        pendingDeletes = snapshot.count
        deleteBatch()
    }

    private func deleteBatch() {
        let n = min(Self.batchSize, pendingDeletes, Self.maxDeleteSteps - deleteCalls)
        for _ in 0..<n { proxy.deleteBackward() }
        deleteCalls += n
        pendingDeletes -= n
        if pendingDeletes > 0 && deleteCalls < Self.maxDeleteSteps {
            resume(after: Self.batchYield) { op in
                // 读数滞后只会显示比实际更多的剩余内容；若已读到本段为空，说明删得比预算快（字形合并），提前停手
                if op.slice.before.isEmpty {
                    op.pendingDeletes = 0
                    op.awaitVerify()
                } else {
                    op.deleteBatch()
                }
            }
        } else {
            pendingDeletes = 0
            awaitVerify()
        }
    }

    private func awaitVerify() {
        // 全部批次发出后才开始判定，不因中途某一轮读到光标前为空提前宣告成功
        settle(until: { $0.before.isEmpty && $0.after.isEmpty }, onTimeout: { $0.verify() }) { $0.verify() }
    }

    private func verify() {
        let now = slice
        if now.before.isEmpty && now.after.isEmpty && now.selected.isEmpty {
            resume(after: Self.verifyDelay) { op in
                let again = op.slice
                if again.before.isEmpty && again.after.isEmpty && again.selected.isEmpty {
                    op.finish(.cleared(op.snapshot))
                } else {
                    op.verify()
                }
            }
            return
        }
        // 光标前仍是快照的严格前缀（合成字形分多次删）：读数稳定后受控小批补删，补删量不超过残留字形数
        if now.after.isEmpty, now.selected.isEmpty, !now.before.isEmpty, now.before != snapshot,
           snapshot.hasPrefix(now.before), deleteCalls < Self.maxDeleteSteps {
            let residue = now.before
            settle(until: { $0.before == residue && $0.after.isEmpty && $0.selected.isEmpty }, onTimeout: { $0.reread() }) { op in
                op.pendingDeletes = min(residue.count, Self.batchSize)
                op.rereads = 0
                op.deleteBatch()
            }
            return
        }
        reread()
    }

    /// 读数与预期不一致（或上下文回传未到）：有限复读，仍不一致就放弃，不猜测回填
    private func reread() {
        if rereads < Self.maxRereads {
            rereads += 1
            resume(after: Self.verifyDelay) { $0.verify() }
            return
        }
        finish(.aborted)
    }

    private func finish(_ outcome: Outcome) {
        guard !finished else { return }
        finished = true
        completion(outcome)
    }
}
