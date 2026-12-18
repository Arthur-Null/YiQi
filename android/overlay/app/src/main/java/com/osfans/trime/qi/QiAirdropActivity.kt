package com.osfans.trime.qi

import android.Manifest
import android.content.ActivityNotFoundException
import android.content.ClipData
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.ColorFilter
import android.graphics.Paint
import android.graphics.PixelFormat
import android.graphics.Typeface
import android.graphics.drawable.Drawable
import android.graphics.drawable.GradientDrawable
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.provider.MediaStore
import android.provider.OpenableColumns
import android.text.InputType
import android.text.TextUtils
import android.view.Gravity
import android.view.View
import android.view.ViewGroup
import android.widget.EditText
import android.widget.FrameLayout
import android.widget.LinearLayout
import android.widget.PopupMenu
import android.widget.ScrollView
import android.widget.TextView
import androidx.activity.result.contract.ActivityResultContracts
import androidx.appcompat.app.AlertDialog
import androidx.appcompat.app.AppCompatActivity
import androidx.core.content.ContextCompat
import androidx.core.graphics.PathParser
import androidx.core.view.ViewCompat
import androidx.core.view.WindowInsetsCompat
import androidx.core.view.updatePadding
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.lifecycleScope
import androidx.lifecycle.repeatOnLifecycle
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.launch
import java.util.Calendar

/**
 * 隔空传送页（Android 移动基准，iOS 对齐）。微信输入法式布局：‹ 返回 + 居中标题；「我的设备」圆角卡片，
 * 每台设备右侧品牌绿「传文件」；末行「关联我的其他设备 → 去关联」；「待接收文件」「传送记录」。
 * 色值取自 design/tokens.json（settingsApp / status），与 QiSyncActivity 一致。
 */
class QiAirdropActivity : AppCompatActivity() {
    private val dark get() = QiAirdropHub.isDark(this)
    private val cBg get() = if (dark) 0xFF121214.toInt() else 0xFFF2F3F7.toInt()
    private val cCard get() = if (dark) 0xFF1E1E21.toInt() else 0xFFFFFFFF.toInt()
    private val cField get() = if (dark) 0xFF2A2A2E.toInt() else 0xFFF5F6FA.toInt()
    private val cBorder get() = if (dark) 0xFF3A3A3F.toInt() else 0xFFE2E4EA.toInt()
    private val cText get() = if (dark) 0xFFF2F2F5.toInt() else 0xFF1F1F1F.toInt()
    private val cSub get() = if (dark) 0xFF9A9AA0.toInt() else 0xFF7A7D85.toInt()
    private val cAccent get() = if (dark) 0xFF2BAA66.toInt() else 0xFF2FB36D.toInt()
    private val cAccentSoft get() = if (dark) 0x292BAA66 else 0x1A2FB36D
    private val cConnected get() = if (dark) 0xFF3CC87D.toInt() else 0xFF2FB36D.toInt()
    private val cInactive = 0xFF8E8E93.toInt()
    private val cWarn = 0xFFE68A00.toInt()
    private val cDanger = 0xFFE05252.toInt()

    private lateinit var blocked: LinearLayout
    private lateinit var blockedText: TextView
    private lateinit var blockedButton: TextView
    private lateinit var message: TextView
    private lateinit var main: LinearLayout
    private lateinit var deviceList: LinearLayout
    private lateinit var deviceHint: TextView
    private lateinit var inboxList: LinearLayout
    private lateinit var recordList: LinearLayout

    private var pickTarget: String? = null
    private var saveTarget: String? = null
    /** 同一时刻只弹一个确认框：快速连点不叠加。 */
    private var dialog: AlertDialog? = null

    /** sticky：取消 / 拒收确认框点框外不消失，防止快速连点时第二下落在框外把它误关。 */
    private fun showOnce(builder: AlertDialog.Builder, sticky: Boolean = false) {
        if (dialog?.isShowing == true) return
        dialog = builder.setOnDismissListener { dialog = null }.create().apply {
            if (sticky) setCanceledOnTouchOutside(false)
            show()
        }
    }

    override fun onDestroy() {
        dialog?.dismiss()
        super.onDestroy()
    }
    private var askedNotifications = false

    private val pickFile = registerForActivityResult(ActivityResultContracts.OpenDocument()) { uri ->
        val to = pickTarget
        pickTarget = null
        if (uri != null && to != null) startSend(to, uri)
    }

    // Android 7–9：由用户经 SAF 选择新文件位置；取消选择不接收、不确认
    private val createDocument = registerForActivityResult(ActivityResultContracts.StartActivityForResult()) { r ->
        val id = saveTarget
        saveTarget = null
        val uri = r.data?.data
        if (r.resultCode == RESULT_OK && uri != null && id != null) QiAirdropService.receive(this, id, uri)
    }

    private val notifications = registerForActivityResult(ActivityResultContracts.RequestPermission()) {}

    private fun dp(v: Int) = (v * resources.displayMetrics.density).toInt()
    private fun dpf(v: Float) = v * resources.displayMetrics.density

    private fun round(fill: Int, radius: Float, stroke: Int = 0, strokeDp: Int = 0) = GradientDrawable().apply {
        setColor(fill)
        cornerRadius = dpf(radius)
        if (strokeDp > 0) setStroke(dp(strokeDp), stroke)
    }

    private fun vertical() = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
    private fun horizontal() = LinearLayout(this).apply {
        orientation = LinearLayout.HORIZONTAL
        gravity = Gravity.CENTER_VERTICAL
    }

    private fun matchWrap(top: Int = 0) = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT)
        .apply { topMargin = top }

    private fun label(s: String, size: Float = 15f, color: Int = cText, bold: Boolean = false) = TextView(this).apply {
        text = s
        textSize = size
        setTextColor(color)
        if (bold) setTypeface(typeface, Typeface.BOLD)
    }

    private fun <T : View> weighted(v: T): T = v.apply { layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f) }

    private fun pill(s: String, filled: Boolean = true, onClick: () -> Unit) = TextView(this).apply {
        text = s
        textSize = 13.5f
        gravity = Gravity.CENTER
        setTypeface(typeface, Typeface.BOLD)
        minWidth = dp(64)
        setPadding(dp(14), dp(6), dp(14), dp(6))
        setTextColor(if (filled) Color.WHITE else cAccent)
        background = round(if (filled) cAccent else cAccentSoft, 16f)
        setOnClickListener { onClick() }
    }

    private fun link(s: String, color: Int = cAccent, onClick: () -> Unit) = TextView(this).apply {
        text = s
        textSize = 13f
        setTextColor(color)
        setPadding(dp(8), dp(6), dp(8), dp(6))
        setOnClickListener { onClick() }
    }

    private fun card() = vertical().apply {
        background = round(cCard, 14f, cBorder, 1)
        clipToOutline = true
        layoutParams = matchWrap(dp(8))
    }

    private fun section(s: String) = label(s, 13.5f, cSub, true).apply {
        setPadding(dp(4), dp(18), dp(4), 0)
    }

    private fun divider(inset: Int) = View(this).apply {
        setBackgroundColor(cBorder)
        layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, 1).apply { marginStart = dp(inset) }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        QiSync.init(this)
        QiAirdropHub.init(this)
        pickTarget = savedInstanceState?.getString("pick")
        saveTarget = savedInstanceState?.getString("save")
        supportActionBar?.hide()

        val root = vertical().apply { setBackgroundColor(cBg) }
        root.addView(header())
        val col = vertical().apply { setPadding(dp(16), dp(4), dp(16), dp(28)) }

        blocked = horizontal().apply {
            background = round(cCard, 14f, cBorder, 1)
            setPadding(dp(16), dp(14), dp(14), dp(14))
            layoutParams = matchWrap(dp(12))
        }
        blockedText = weighted(label("", 14.5f))
        blockedButton = pill("", true) { onBlockedAction() }.apply {
            layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT)
                .apply { marginStart = dp(12) }
        }
        blocked.addView(blockedText)
        blocked.addView(blockedButton)
        col.addView(blocked)

        message = label("", 13.5f, cWarn).apply {
            setPadding(dp(4), dp(10), dp(4), 0)
            visibility = View.GONE
        }
        col.addView(message)

        main = vertical()
        main.addView(section("我的设备"))
        deviceList = card()
        main.addView(deviceList)
        deviceHint = label("", 12.5f, cSub).apply { setPadding(dp(4), dp(8), dp(4), 0) }
        main.addView(deviceHint)
        main.addView(section("待接收文件"))
        inboxList = card()
        main.addView(inboxList)
        main.addView(section("传送记录"))
        recordList = card()
        main.addView(recordList)
        main.addView(
            label(
                Build.VERSION.SDK_INT.let {
                    if (it >= Build.VERSION_CODES.Q) "点「接收」后文件保存到「下载」（Download）目录。" else "点「接收」后选择保存位置。"
                } + "文件经你的服务器加密中转，默认保留 24 小时。",
                12.5f,
                cSub,
            ).apply { setPadding(dp(4), dp(10), dp(4), 0) },
        )
        col.addView(main)

        val scroll = ScrollView(this).apply {
            isFillViewport = true
            addView(col)
            layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, 0, 1f)
        }
        root.addView(scroll)
        ViewCompat.setOnApplyWindowInsetsListener(root) { v, insets ->
            val bars = insets.getInsets(WindowInsetsCompat.Type.systemBars())
            v.updatePadding(top = bars.top, bottom = bars.bottom)
            insets
        }
        setContentView(root)

        // 打开页面 / 回前台 / 重连 / 收到推送时自动对账；改名后用新资料重新注册
        lifecycleScope.launch {
            repeatOnLifecycle(Lifecycle.State.STARTED) {
                launch { QiAirdropHub.state.collect { render(it) } }
                combine(QiSync.status, QiAirdropHub.profile, QiAirdropHub.retrySignal) { s, p, _ -> s to p }.collectLatest { (status, profile) ->
                    QiAirdropHub.bind()
                    val client = QiSync.airdrop ?: return@collectLatest
                    if (profile == null) return@collectLatest
                    when (status) {
                        QiSync.Status.Connected, QiSync.Status.Connecting -> QiAirdropHub.checking()
                        QiSync.Status.Offline -> QiAirdropHub.connectionLost()
                        else -> {}
                    }
                    try {
                        client.observe(profile, QiAirdropHub::onRefresh, QiAirdropHub::onError)
                    } catch (e: CancellationException) {
                        throw e
                    } catch (e: Exception) {
                        QiAirdropHub.onError(e)
                    }
                }
            }
        }
    }

    override fun onSaveInstanceState(outState: Bundle) {
        super.onSaveInstanceState(outState)
        outState.putString("pick", pickTarget)
        outState.putString("save", saveTarget)
    }

    private fun header() = FrameLayout(this).apply {
        layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, dp(52))
        addView(
            label("隔空传送", 17f, cText, true).apply {
                layoutParams = FrameLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT, Gravity.CENTER)
            },
        )
        addView(
            View(this@QiAirdropActivity).apply {
                background = IconDrawable("back", cText)
                contentDescription = "返回"
                isClickable = true
                isFocusable = true
                val pad = dp(10)
                setPadding(pad, pad, pad, pad)
                layoutParams = FrameLayout.LayoutParams(dp(44), dp(44), Gravity.CENTER_VERTICAL or Gravity.START).apply { marginStart = dp(6) }
                setOnClickListener { finish() }
            },
        )
    }

    // ---------- 渲染 ----------

    private fun render(s: QiAirdropHub.State) {
        val notice: Pair<String, String?>? = when (s.phase) {
            QiAirdropHub.Phase.Ok -> null
            QiAirdropHub.Phase.Unpaired -> "请先加入同步组，才能向其他设备传文件" to "去关联"
            QiAirdropHub.Phase.Checking -> "正在连接中转服务器…" to null
            QiAirdropHub.Phase.Upgrade -> "当前中转服务器暂不支持隔空传送，请升级中转服务后重试" to "重新检查"
            QiAirdropHub.Phase.Auth -> "同步组认证已失效，请检查配对：在设置页退出同步组后重新加入。" to "检查配对"
            QiAirdropHub.Phase.Network ->
                ("网络异常，暂时无法连接隔空传送" + (if (s.detail.isEmpty()) "" else "：" + s.detail)) to "重试"
        }
        blocked.visibility = if (notice == null) View.GONE else View.VISIBLE
        if (notice != null) {
            blockedText.text = notice.first
            blockedButton.text = notice.second ?: ""
            blockedButton.visibility = if (notice.second == null) View.GONE else View.VISIBLE
        }
        message.text = s.message
        message.visibility = if (s.message.isEmpty()) View.GONE else View.VISIBLE
        val show = (s.phase == QiAirdropHub.Phase.Ok || s.phase == QiAirdropHub.Phase.Network) && s.selfId.isNotEmpty()
        main.visibility = if (show) View.VISIBLE else View.GONE
        if (!show) return
        renderDevices(s)
        renderRows(inboxList, s.inbox, true, "暂无待接收文件")
        renderRows(recordList, s.records, false, "暂无传送记录")
    }

    private fun onBlockedAction() {
        when (QiAirdropHub.state.value.phase) {
            QiAirdropHub.Phase.Unpaired, QiAirdropHub.Phase.Auth -> openSettings(invite = false)
            else -> {
                QiAirdropHub.checking()
                if (QiSync.status.value != QiSync.Status.Connected) QiSync.reconnectNow()
                QiAirdropHub.retrySignal.value++
            }
        }
    }

    private fun icon(kind: String, tint: Int = cAccent, bg: Int = cAccentSoft) = View(this).apply {
        background = LayeredIcon(kind, tint, round(bg, 10f))
        layoutParams = LinearLayout.LayoutParams(dp(40), dp(40)).apply { marginEnd = dp(12) }
    }

    private fun deviceRow() = horizontal().apply {
        minimumHeight = dp(64)
        setPadding(dp(14), dp(10), dp(12), dp(10))
    }

    private fun renderDevices(s: QiAirdropHub.State) {
        deviceList.removeAllViews()
        // 本机：置顶，「本机」标识，可改名，不能发给自己
        val me = deviceRow()
        me.addView(icon(if (resources.configuration.smallestScreenWidthDp >= 600) "tablet" else "mobile"))
        val meText = weighted(vertical())
        val nameRow = horizontal()
        nameRow.addView(label(s.selfName, 15.5f).apply { maxLines = 1; ellipsize = TextUtils.TruncateAt.MIDDLE })
        nameRow.addView(
            label("本机", 11f, cAccent, true).apply {
                background = round(cAccentSoft, 8f)
                setPadding(dp(6), dp(1), dp(6), dp(1))
                layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT)
                    .apply { marginStart = dp(6) }
            },
        )
        meText.addView(nameRow)
        meText.addView(label("不能发给自己", 12.5f, cSub))
        me.addView(meText)
        me.addView(link("编辑名称") { renameDialog(s.selfName, "") })
        deviceList.addView(me)

        for (d in s.devices) {
            deviceList.addView(divider(66))
            val row = deviceRow()
            row.addView(icon(d.formFactor))
            val t = weighted(vertical())
            t.addView(label(if (d.valid) d.name else "未知设备", 15.5f).apply { maxLines = 1; ellipsize = TextUtils.TruncateAt.MIDDLE })
            val sub = horizontal()
            sub.addView(View(this).apply {
                background = round(if (d.online) cConnected else cInactive, 4f)
                layoutParams = LinearLayout.LayoutParams(dp(8), dp(8)).apply { marginEnd = dp(5) } // tokens statusDotSize
            })
            sub.addView(label(if (d.online) "在线" else lastSeen(d.lastSeenAt), 12.5f, cSub))
            t.addView(sub)
            row.addView(t)
            row.addView(
                View(this).apply {
                    background = IconDrawable("more", cSub)
                    contentDescription = "${d.name} 更多操作"
                    layoutParams = LinearLayout.LayoutParams(dp(36), dp(36)).apply { marginEnd = dp(4) }
                    setOnClickListener { v -> PopupMenu(this@QiAirdropActivity, v).apply {
                        menu.add("从列表移除").setOnMenuItemClickListener { confirmRemove(d); true }
                    }.show() }
                },
            )
            row.addView(
                pill("传文件") { pick(d) }.apply {
                    isEnabled = d.valid
                    alpha = if (d.valid) 1f else 0.4f
                    contentDescription = if (d.valid) "传文件给 ${d.name}" else "无法验证这台设备，暂时不能发送"
                },
            )
            deviceList.addView(row)
        }

        deviceList.addView(divider(66))
        val linkRow = deviceRow()
        linkRow.addView(icon("link", cSub, cField))
        linkRow.addView(weighted(label("关联我的其他设备", 15.5f)))
        linkRow.addView(pill("去关联") { openSettings(invite = QiSync.server != null) })
        deviceList.addView(linkRow)

        deviceHint.text = when {
            s.devices.isEmpty() -> "关联另一台设备后即可传文件。"
            s.devices.any { !it.online } -> "对方离线时也能发送：对方上线后可接收，文件默认保留 24 小时。"
            else -> "点设备右侧「传文件」，选一个文件发送。"
        }
    }

    private fun renderRows(list: LinearLayout, rows: List<QiAirdropHub.Row>, inbox: Boolean, empty: String) {
        list.removeAllViews()
        if (rows.isEmpty()) {
            list.addView(label(empty, 14f, cSub).apply {
                gravity = Gravity.CENTER
                setPadding(0, dp(20), 0, dp(20))
                layoutParams = matchWrap()
            })
            return
        }
        rows.forEachIndexed { i, r ->
            if (i > 0) list.addView(divider(52))
            list.addView(transferRow(r, inbox))
        }
    }

    private fun stateLabel(r: QiAirdropHub.Row): Pair<String, Int> = when (r.kind) {
        QiAirdropHub.Kind.Sending -> "发送中" to cSub
        QiAirdropHub.Kind.Waiting -> "等待对方接收" to cSub
        QiAirdropHub.Kind.Delivered -> "对方已接收" to cConnected
        QiAirdropHub.Kind.SendCancelled -> "已取消发送" to cSub
        QiAirdropHub.Kind.SendRejected -> "对方已拒绝" to cWarn
        QiAirdropHub.Kind.SendExpired -> "已过期" to cWarn
        QiAirdropHub.Kind.SendFailed -> "发送失败" to cDanger
        QiAirdropHub.Kind.Ready -> "待接收" to cSub
        QiAirdropHub.Kind.Receiving -> "接收中" to cSub
        QiAirdropHub.Kind.SavedPending -> "已保存，等待确认" to cSub
        QiAirdropHub.Kind.Saved -> "已保存" to cConnected
        QiAirdropHub.Kind.Cancelled -> "对方已取消发送" to cSub
        QiAirdropHub.Kind.Rejected -> "已拒绝" to cWarn
        QiAirdropHub.Kind.Expired -> "文件已过期，请对方重新发送" to cWarn
        QiAirdropHub.Kind.ReceiveFailed -> "接收失败" to cDanger
    }

    private fun transferRow(r: QiAirdropHub.Row, inbox: Boolean): View {
        val row = horizontal().apply {
            gravity = Gravity.TOP
            setPadding(dp(14), dp(12), dp(12), dp(12))
            if (inbox) setBackgroundColor(cAccentSoft)
        }
        row.addView(
            View(this).apply {
                background = LayeredIcon(if (r.out) "up" else "down", cAccent, round(cAccentSoft, 13f))
                layoutParams = LinearLayout.LayoutParams(dp(26), dp(26)).apply { marginEnd = dp(12); topMargin = dp(2) }
            },
        )
        val body = weighted(vertical())
        body.addView(label(r.fileName, 15f).apply { maxLines = 1; ellipsize = TextUtils.TruncateAt.MIDDLE })
        val meta = listOf(
            (if (r.out) "发给 " else "来自 ") + r.peer,
            fmtSize(r.size),
            if (inbox) timeLeft(r.expiresAt) else timeText(r.time),
        ).filter { it.isNotEmpty() }.joinToString(" · ")
        body.addView(label(meta, 12.5f, cSub).apply { setPadding(0, dp(2), 0, 0) })

        val moving = r.kind == QiAirdropHub.Kind.Sending || r.kind == QiAirdropHub.Kind.Receiving
        if (moving) {
            val pct = if (r.total > 0) (r.bytes * 1000 / r.total).toInt().coerceIn(0, 1000) else 0
            body.addView(horizontal().apply {
                background = round(cField, 2f)
                layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, dp(4)).apply { topMargin = dp(8) }
                weightSum = 1000f
                addView(View(this@QiAirdropActivity).apply {
                    background = round(cAccent, 2f)
                    layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.MATCH_PARENT, pct.toFloat())
                })
            })
        }
        val (text, tone) = stateLabel(r)
        var stateText = text
        if (moving && r.total > 0) stateText += " ${fmtSize(r.bytes)} / ${fmtSize(r.total)}"
        if (!r.error.isNullOrEmpty()) stateText += "：" + r.error
        if (r.kind == QiAirdropHub.Kind.Saved || r.kind == QiAirdropHub.Kind.SavedPending) {
            val where = if (r.uri?.let(Uri::parse)?.authority == MediaStore.AUTHORITY) "下载目录" else "所选位置"
            stateText += " · 已保存到「$where」"
        }
        val foot = horizontal().apply { setPadding(0, dp(4), 0, 0) }
        foot.addView(weighted(label(stateText, 12.5f, tone)))
        body.addView(foot)

        val actions = horizontal().apply { gravity = Gravity.END or Gravity.CENTER_VERTICAL }
        // 次按钮在左、品牌绿主胶囊「接收」在最右（与 iOS 一致）
        if (r.canReject) actions.addView(link("拒收", cDanger) { confirmReject(r) })
        if (r.canRetry) actions.addView(link("重试") { retry(r) })
        if (r.canCancel) actions.addView(link(if (r.out) "取消发送" else "取消下载") { confirmCancel(r) })
        if (r.canOpen) {
            actions.addView(link("打开") { open(r) })
            actions.addView(link("分享") { share(r) })
        }
        if (r.canReceive) actions.addView(pill("接收") { receive(r) })
        if (actions.childCount > 0) body.addView(actions.apply { layoutParams = matchWrap(dp(4)) })
        row.addView(body)
        return row
    }

    // ---------- 操作 ----------

    private fun askNotifications() {
        if (askedNotifications || Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) return
        askedNotifications = true
        if (ContextCompat.checkSelfPermission(this, Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED) {
            notifications.launch(Manifest.permission.POST_NOTIFICATIONS)
        }
    }

    private fun pick(d: QiAirdropHub.Device) {
        pickTarget = d.id
        try {
            pickFile.launch(arrayOf("*/*"))
        } catch (_: ActivityNotFoundException) {
            pickTarget = null
            QiAirdropHub.note("没有可用的文件选择器")
        }
    }

    private fun startSend(to: String, uri: Uri) {
        var name = "文件"
        var size: Long? = null
        runCatching {
            contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE), null, null, null)?.use { c ->
                if (c.moveToFirst()) {
                    c.getString(0)?.takeIf { it.isNotBlank() }?.let { name = it }
                    if (!c.isNull(1)) size = c.getLong(1)
                }
            }
        }
        if ((size ?: 0) > QiAirdropClient.MAX_FILE_BYTES) {
            QiAirdropHub.note("文件超过 100 MiB，无法发送")
            return
        }
        if (!QiAirdropHub.isTarget(to)) {
            QiAirdropHub.note("这台设备暂时不能接收文件")
            return
        }
        askNotifications()
        QiAirdropService.send(this, to, uri, name, contentResolver.getType(uri), size)
    }

    private fun receive(r: QiAirdropHub.Row) {
        askNotifications()
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            QiAirdropService.receive(this, r.id)
            return
        }
        saveTarget = r.id
        val t = QiAirdropHub.transfer(r.id)
        try {
            createDocument.launch(
                Intent(Intent.ACTION_CREATE_DOCUMENT).addCategory(Intent.CATEGORY_OPENABLE)
                    .setType(t?.mimeType ?: "application/octet-stream").putExtra(Intent.EXTRA_TITLE, r.fileName),
            )
        } catch (_: ActivityNotFoundException) {
            saveTarget = null
            QiAirdropHub.note("没有可用的文件管理器，无法选择保存位置")
        }
    }

    private fun retry(r: QiAirdropHub.Row) {
        if (r.out) {
            val job = QiAirdropHub.job(r.id) ?: QiAirdropHub.jobByTransfer(r.id)
            if (job?.uri == null) {
                QiAirdropHub.note("请重新选择文件发送")
                return
            }
            QiAirdropHub.dropJob(job.key)
            QiAirdropService.send(this, job.peerId, Uri.parse(job.uri), job.fileName, job.mime, job.size.takeIf { it > 0 })
        } else {
            receive(r)
        }
    }

    private fun confirmCancel(r: QiAirdropHub.Row) {
        if (!r.out) {
            QiAirdropService.cancel(this, r.id) // 只停本地下载，仍可重新接收
            return
        }
        showOnce(
            AlertDialog.Builder(this)
                .setTitle("取消发送？")
                .setMessage("「${r.fileName}」将不再发给 ${r.peer}。")
                .setPositiveButton("取消发送") { _, _ -> cancelSend(r) }
                .setNegativeButton("继续发送", null),
            sticky = true,
        )
    }

    private fun cancelSend(r: QiAirdropHub.Row) {
        val job = QiAirdropHub.job(r.id) ?: QiAirdropHub.jobByTransfer(r.id)
        if (job != null && !job.done && job.error == null) {
            QiAirdropService.cancel(this, job.key) // 上传中：停止并在服务端取消
            return
        }
        // 确认框弹出期间已经结束（对方已收、已取消）就不再请求
        if (QiAirdropHub.state.value.records.none { it.id == r.id && it.canCancel }) return
        val client = QiSync.airdrop ?: return
        if (!Regex("[0-9a-f]{32}").matches(r.id)) return
        lifecycleScope.launch {
            try {
                client.cancelTransfer(r.id)
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                QiAirdropHub.note(QiAirdropHub.reason(e))
            }
            QiAirdropHub.refresh()
        }
    }

    private fun confirmReject(r: QiAirdropHub.Row) {
        showOnce(
            AlertDialog.Builder(this)
                .setTitle("拒绝接收这个文件？")
                .setMessage("「${r.fileName}」会被拒收，中转服务器上的副本随即删除，对方需要重新发送。")
                .setPositiveButton("拒收") { _, _ ->
                    val client = QiSync.airdrop ?: return@setPositiveButton
                    lifecycleScope.launch {
                        try {
                            client.cancelTransfer(r.id)
                        } catch (e: CancellationException) {
                            throw e
                        } catch (e: Exception) {
                            QiAirdropHub.note(QiAirdropHub.reason(e))
                        }
                        QiAirdropHub.refresh()
                    }
                }
                .setNegativeButton("取消", null),
            sticky = true,
        )
    }

    private fun confirmRemove(d: QiAirdropHub.Device) {
        showOnce(
            AlertDialog.Builder(this)
                .setTitle("从列表移除「${if (d.valid) d.name else "未知设备"}」？")
                .setMessage("仅从设备列表移除。该设备重新上线后会再次出现，仍可同步和接收文件。")
                .setPositiveButton("从列表移除") { _, _ ->
                    val client = QiSync.airdrop ?: return@setPositiveButton
                    lifecycleScope.launch {
                        try {
                            client.removeDevice(d.id)
                        } catch (e: CancellationException) {
                            throw e
                        } catch (e: Exception) {
                            QiAirdropHub.note(QiAirdropHub.reason(e))
                        }
                        QiAirdropHub.refresh()
                    }
                }
                .setNegativeButton("取消", null)
        )
    }

    private fun renameDialog(current: String, error: String) {
        val input = EditText(this).apply {
            setText(current)
            setSelection(text.length)
            isSingleLine = true
            inputType = InputType.TYPE_CLASS_TEXT
            setTextColor(cText)
            background = round(cField, 10f, cBorder, 1)
            setPadding(dp(12), dp(10), dp(12), dp(10))
        }
        val box = vertical().apply {
            setPadding(dp(20), dp(8), dp(20), 0)
            addView(input)
            if (error.isNotEmpty()) addView(label(error, 12.5f, cDanger).apply { setPadding(0, dp(6), 0, 0) })
        }
        showOnce(
            AlertDialog.Builder(this)
                .setTitle("本机名称")
                .setView(box)
                .setPositiveButton("保存") { _, _ ->
                    val text = input.text.toString()
                    QiAirdropHub.rename(text) { ok ->
                        // 失败：保留输入，附原因再弹一次供重试
                        if (!ok) renameDialog(text, QiAirdropHub.state.value.renameError)
                    }
                }
                .setNegativeButton("取消", null)
        )
    }

    private fun open(r: QiAirdropHub.Row) {
        val uri = r.uri?.let(Uri::parse) ?: return
        val view = Intent(Intent.ACTION_VIEW).setDataAndType(uri, r.mime ?: "application/octet-stream")
            .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        try {
            startActivity(Intent.createChooser(view, "打开方式"))
        } catch (_: ActivityNotFoundException) {
            QiAirdropHub.note("没有可以打开这个文件的应用")
        }
    }

    private fun share(r: QiAirdropHub.Row) {
        val uri = r.uri?.let(Uri::parse) ?: return
        val send = Intent(Intent.ACTION_SEND).setType(r.mime ?: "application/octet-stream")
            .putExtra(Intent.EXTRA_STREAM, uri)
            .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        send.clipData = ClipData.newRawUri(r.fileName, uri)
        try {
            startActivity(Intent.createChooser(send, "分享"))
        } catch (_: ActivityNotFoundException) {
            QiAirdropHub.note("没有可以分享这个文件的应用")
        }
    }

    /** 「去关联」：已入组时回到设置页直接生成 6 位临时密码；未入组时回设置页填写服务器地址。 */
    private fun openSettings(invite: Boolean) {
        startActivity(
            Intent(this, QiSyncActivity::class.java)
                .addFlags(Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP)
                .putExtra(QiSyncActivity.EXTRA_INVITE, invite),
        )
        finish()
    }

    // ---------- 格式 ----------

    private fun two(n: Int) = if (n < 10) "0$n" else "$n"

    private fun fmtSize(n: Long): String = when {
        n < 1024 -> "$n B"
        n < 1024 * 1024 -> String.format(java.util.Locale.ROOT, "%.1f KB", n / 1024.0)
        else -> String.format(java.util.Locale.ROOT, "%.1f MB", n / 1048576.0)
    }

    private fun lastSeen(ms: Long): String {
        if (ms <= 0) return "最近活跃 · 未知"
        val c = Calendar.getInstance().apply { timeInMillis = ms }
        return "最近活跃 · ${c.get(Calendar.YEAR)}/${c.get(Calendar.MONTH) + 1}/${c.get(Calendar.DAY_OF_MONTH)} " +
            "${two(c.get(Calendar.HOUR_OF_DAY))}:${two(c.get(Calendar.MINUTE))}"
    }

    private fun timeText(ms: Long): String {
        if (ms <= 0) return ""
        val c = Calendar.getInstance().apply { timeInMillis = ms }
        val now = Calendar.getInstance()
        val hm = "${two(c.get(Calendar.HOUR_OF_DAY))}:${two(c.get(Calendar.MINUTE))}"
        return when {
            c.get(Calendar.YEAR) == now.get(Calendar.YEAR) && c.get(Calendar.DAY_OF_YEAR) == now.get(Calendar.DAY_OF_YEAR) -> "今天 $hm"
            c.get(Calendar.YEAR) == now.get(Calendar.YEAR) -> "${c.get(Calendar.MONTH) + 1}月${c.get(Calendar.DAY_OF_MONTH)}日 $hm"
            else -> "${c.get(Calendar.YEAR)}/${c.get(Calendar.MONTH) + 1}/${c.get(Calendar.DAY_OF_MONTH)} $hm"
        }
    }

    private fun timeLeft(ms: Long): String {
        val left = (ms - System.currentTimeMillis()) / 60000
        return when {
            ms <= 0 || left <= 0 -> "即将过期"
            left < 60 -> "剩余 $left 分钟"
            else -> "剩余 ${left / 60} 小时"
        }
    }

    // ---------- 图标（24×24 线框，与桌面页同一组形状） ----------

    private open class IconDrawable(val kind: String, val color: Int) : Drawable() {
        private val paint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            style = Paint.Style.STROKE
            strokeJoin = Paint.Join.ROUND
            strokeCap = Paint.Cap.ROUND
            strokeWidth = 1.7f
            this.color = this@IconDrawable.color
        }
        private val path = PathParser.createPathFromPathData(
            when (kind) {
                "desktop" -> "M3.5 5 H20.5 V15.5 H3.5 Z M9 19.5 H15 M12 15.5 V19.5"
                "tablet" -> "M5.5 3 H18.5 V21 H5.5 Z M11 18 H13"
                "link" -> "M10 14 L14 10 M8.5 11.5 L6.6 13.4 A3.2 3.2 0 0 0 11.1 17.9 L13 16 M15.5 12.5 L17.4 10.6 A3.2 3.2 0 0 0 12.9 6.1 L11 8"
                "up" -> "M12 18 V6 M7 11 L12 6 L17 11"
                "down" -> "M12 6 V18 M7 13 L12 18 L17 13"
                "back" -> "M15 5 L8 12 L15 19"
                "more" -> "M6 12 H6.01 M12 12 H12.01 M18 12 H18.01"
                else -> "M7.5 2.5 H16.5 V21.5 H7.5 Z M11 18.5 H13"
            },
        )
        open val scale = 0.6f

        override fun draw(canvas: Canvas) {
            val b = bounds
            val size = minOf(b.width(), b.height()) * scale
            if (kind == "more") paint.strokeWidth = 3f else paint.strokeWidth = 1.7f
            canvas.save()
            canvas.translate(b.exactCenterX() - size / 2, b.exactCenterY() - size / 2)
            canvas.scale(size / 24f, size / 24f)
            canvas.drawPath(path, paint)
            canvas.restore()
        }

        override fun setAlpha(alpha: Int) { paint.alpha = alpha }
        override fun setColorFilter(colorFilter: ColorFilter?) { paint.colorFilter = colorFilter }
        @Deprecated("Deprecated in Java")
        override fun getOpacity() = PixelFormat.TRANSLUCENT
    }

    /** 圆角底色 + 线框图标。 */
    private class LayeredIcon(kind: String, color: Int, val bg: Drawable) : IconDrawable(kind, color) {
        override val scale = 0.55f
        override fun draw(canvas: Canvas) {
            bg.bounds = bounds
            bg.draw(canvas)
            super.draw(canvas)
        }
    }
}
