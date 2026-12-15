package com.osfans.trime.qi

import android.graphics.Canvas
import android.graphics.ColorFilter
import android.graphics.Paint
import android.graphics.PixelFormat
import android.graphics.drawable.Drawable
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.text.InputType
import android.view.inputmethod.EditorInfo
import android.view.inputmethod.ExtractedTextRequest
import android.view.inputmethod.InputConnection
import androidx.core.graphics.PathParser
import com.osfans.trime.ime.core.TrimeInputMethodService

/**
 * 退格上滑「清空」与 5 秒「撤回」（design/mobile-keyboard.json behaviors.backspaceSwipeClear）。
 *
 * 清空事务（主线程串行执行，绑定当前 InputConnection 与递增的 generation）：
 * 1. 撤掉 Rime 组合态（clearComposition）并清掉内联预编辑的 composing span，拼音既不上屏也不留残字；
 * 2. 有界读取全文（≤ 16,384 UTF-16，请求上限 + 1 以检出超限）：优先 getExtractedText（startOffset == 0、非 partial），
 *    并与光标前 / 选区 / 光标后三段逐字复核；拿不到或对不上时退回 selectAll + getSelectedText 并复核首尾边界；
 * 3. 只在完整拿到快照且未超限时清空（setSelection(0, len) + commitText("", 1)），空输入框什么也不做、不覆盖已有撤回；
 * 4. 自身清空引发的 onUpdateSelection 用事务标记识别，不会把刚弹出的撤回气泡秒杀。
 *
 * 撤回快照只存在内存里（不写剪贴板、历史、同步或日志），5 秒（单调时钟）后或任何新输入、切框、收键盘、
 * 外部文本变化时销毁。密码框（文本 / 可见 / Web / 数字密码）与 TYPE_NULL 一律禁用，绝不读取正文。
 */
object QiClear {
    const val MAX_SNAPSHOT_UTF16 = 16_384
    const val PREVIEW_LABEL = "清空"
    private const val UNDO_TIMEOUT_MS = 5_000L
    /** 自身清空事务最多等这么久的 onUpdateSelection 回声 */
    private const val TXN_ECHO_MS = 1_000L

    private val handler = Handler(Looper.getMainLooper())
    private val expire = Runnable { discard() }

    private var generation = 0
    private var undoText: String? = null
    private var undoConnection: InputConnection? = null
    private var txnActive = false
    private var txnStartedAt = 0L

    /** 最近一次 onUpdateSelection 报告的选区与组合区，用于中止时恢复选区 */
    private var selStart = -1
    private var selEnd = -1

    /** 撤回状态变化（出现 / 消失）时通知候选栏重新决定显示内容 */
    var onChange: (() -> Unit)? = null

    val undoActive: Boolean get() = undoText != null

    fun isSecure(info: EditorInfo?): Boolean {
        if (info == null) return true
        val type = info.inputType
        val cls = type and InputType.TYPE_MASK_CLASS
        val variation = type and InputType.TYPE_MASK_VARIATION
        return when (cls) {
            InputType.TYPE_NULL -> true
            InputType.TYPE_CLASS_TEXT -> variation == InputType.TYPE_TEXT_VARIATION_PASSWORD ||
                variation == InputType.TYPE_TEXT_VARIATION_VISIBLE_PASSWORD ||
                variation == InputType.TYPE_TEXT_VARIATION_WEB_PASSWORD
            InputType.TYPE_CLASS_NUMBER -> variation == InputType.TYPE_NUMBER_VARIATION_PASSWORD
            else -> false
        }
    }

    fun canClear(service: TrimeInputMethodService): Boolean =
        service.currentInputConnection != null && !isSecure(service.currentInputEditorInfo)

    /** 执行清空；成功清掉非空正文时弹出撤回气泡并返回 true。 */
    fun clear(service: TrimeInputMethodService): Boolean {
        if (isSecure(service.currentInputEditorInfo)) return false
        val ic = service.currentInputConnection ?: return false
        generation++
        service.postRimeJob { clearComposition() }
        service.updateComposingText("")
        val text = readAll(ic) ?: return false
        if (text.isEmpty()) return false
        txnActive = true
        txnStartedAt = SystemClock.uptimeMillis()
        ic.beginBatchEdit()
        ic.setSelection(0, text.length)
        ic.commitText("", 1)
        ic.endBatchEdit()
        showUndo(text, ic)
        return true
    }

    private fun readAll(ic: InputConnection): String? {
        val limit = MAX_SNAPSHOT_UTF16 + 1
        val before = ic.getTextBeforeCursor(limit, 0)?.toString() ?: return null
        val selected = ic.getSelectedText(0)?.toString() ?: ""
        val after = ic.getTextAfterCursor(limit, 0)?.toString() ?: return null
        if (before.length + selected.length + after.length > MAX_SNAPSHOT_UTF16) return null
        val joined = before + selected + after
        val extracted = ic.getExtractedText(
            ExtractedTextRequest().apply {
                hintMaxChars = limit
                hintMaxLines = Int.MAX_VALUE
            },
            0,
        )
        val et = extracted?.text
        if (extracted != null && et != null && extracted.startOffset == 0 && extracted.partialStartOffset < 0) {
            if (et.length > MAX_SNAPSHOT_UTF16) return null
            if (et.toString() == joined) return joined
        }
        // 编辑器不支持 getExtractedText 或只给了部分正文：全选后复核首尾边界，失败则恢复原选区
        val originStart = if (selStart >= 0) selStart else before.length
        val originEnd = if (selEnd >= 0) selEnd else before.length + selected.length
        ic.performContextMenuAction(android.R.id.selectAll)
        val all = ic.getSelectedText(0)?.toString()
        val headClear = ic.getTextBeforeCursor(1, 0)?.isEmpty() == true
        val tailClear = ic.getTextAfterCursor(1, 0)?.isEmpty() == true
        if (all != null && all.length <= MAX_SNAPSHOT_UTF16 && headClear && tailClear && all.endsWith(after) &&
            all.startsWith(before)
        ) {
            return all
        }
        ic.setSelection(originStart, originEnd)
        return null
    }

    private fun showUndo(text: String, ic: InputConnection) {
        handler.removeCallbacks(expire)
        undoText = text
        undoConnection = ic
        // postDelayed 基于 SystemClock.uptimeMillis（单调时钟）
        handler.postDelayed(expire, UNDO_TIMEOUT_MS)
        onChange?.invoke()
    }

    /** 点「撤回」：把快照原样插回当前输入框（仍是同一会话才插），随即销毁快照。 */
    fun undo(service: TrimeInputMethodService) {
        val text = undoText ?: return
        val ic = service.currentInputConnection
        val session = undoConnection
        discard()
        if (ic == null || ic !== session) return
        service.postRimeJob { clearComposition() }
        service.updateComposingText("")
        ic.commitText(text, 1)
    }

    /** 新打字 / 退格 / 选词 / 粘贴 / 切框 / 收键盘 / 外部文本变化 / 超时：销毁撤回快照。 */
    fun discard() {
        handler.removeCallbacks(expire)
        txnActive = false
        val had = undoText != null
        undoText = null
        undoConnection = null
        if (had) onChange?.invoke()
    }

    fun onUpdateSelection(newSelStart: Int, newSelEnd: Int, candidatesStart: Int, candidatesEnd: Int) {
        selStart = newSelStart
        selEnd = newSelEnd
        if (undoText == null) return
        if (txnActive) {
            // 自身清空的回声：中间态（如全选）一律忽略，落到 (0, 0) 或超时即事务结束
            if (newSelStart == 0 && newSelEnd == 0) {
                txnActive = false
            } else if (SystemClock.uptimeMillis() - txnStartedAt > TXN_ECHO_MS) {
                txnActive = false
                discard()
            }
            return
        }
        val composing = candidatesStart >= 0 && candidatesEnd > candidatesStart
        if (newSelStart != 0 || newSelEnd != 0 || composing) discard()
    }

    /** 候选栏「撤回」图标：品牌绿描边的回转箭头（24 格栅），与 iOS arrow.uturn.backward 对应 */
    class UndoDrawable(private val color: Int) : Drawable() {
        private val path = PathParser.createPathFromPathData("M9 14 L4 9 L9 4 M4 9 H14.5 A5.5 5.5 0 0 1 14.5 20 H11")
        private val paint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            style = Paint.Style.STROKE
            strokeWidth = 2f
            strokeCap = Paint.Cap.ROUND
            strokeJoin = Paint.Join.ROUND
            this.color = this@UndoDrawable.color
        }

        override fun draw(canvas: Canvas) {
            val b = bounds
            canvas.save()
            canvas.translate(b.left.toFloat(), b.top.toFloat())
            canvas.scale(b.width() / 24f, b.height() / 24f)
            canvas.drawPath(path, paint)
            canvas.restore()
        }

        override fun setAlpha(alpha: Int) {
            paint.alpha = alpha
        }

        override fun setColorFilter(colorFilter: ColorFilter?) {
            paint.colorFilter = colorFilter
        }

        @Deprecated("Deprecated in Java")
        override fun getOpacity(): Int = PixelFormat.TRANSLUCENT
    }
}
