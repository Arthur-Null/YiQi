package com.osfans.trime.qi

import android.content.Context
import android.content.SharedPreferences
import android.content.res.Configuration
import android.os.Build
import android.provider.Settings
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.io.IOException
import java.security.MessageDigest

/**
 * 隔空传送 V1 移动端宿主状态（docs/SPEC_UX.md §4）。页面（QiAirdropActivity）与前台服务（QiAirdropService）共用：
 * 页面打开、回前台、重连或收到推送时对账；用户点「传文件」「接收」后由服务承载传输，进度写回这里。
 * 本地记录（发出的文件名、收到文件的保存位置）按同步组分文件保存，只在本机。
 */
object QiAirdropHub : CoroutineScope by CoroutineScope(SupervisorJob() + Dispatchers.IO) {
    enum class Phase { Unpaired, Checking, Ok, Upgrade, Auth, Network }

    data class Device(
        val id: String,
        val name: String,
        val formFactor: String,
        val online: Boolean,
        val lastSeenAt: Long,
        val valid: Boolean,
    )

    /** 正在进行或失败的本地任务。key 为本地任务号（发送）或传送 ID（接收）。 */
    data class Job(
        val key: String,
        val out: Boolean,
        val peerId: String,
        val fileName: String,
        val size: Long,
        val started: Long,
        val transferId: String? = null,
        val bytes: Long = 0,
        val total: Long = size,
        val error: String? = null,
        val done: Boolean = false,
        /** 发送的源文件（ACTION_OPEN_DOCUMENT 授权的 URI），只用于「重试」，不离开本机。 */
        val uri: String? = null,
        val mime: String? = null,
    )

    data class Record(
        val id: String,
        val out: Boolean,
        val peerId: String,
        val peer: String,
        val name: String,
        val size: Long,
        val time: Long,
        val uri: String? = null,
        val mime: String? = null,
        val pendingAck: Boolean = false,
    )

    enum class Kind {
        Sending, Waiting, Delivered, SendCancelled, SendRejected, SendExpired, SendFailed,
        Ready, Receiving, SavedPending, Saved, Cancelled, Rejected, Expired, ReceiveFailed,
    }

    /** 页面一行（待接收或传送记录）。 */
    data class Row(
        val id: String,
        val out: Boolean,
        val kind: Kind,
        val peer: String,
        val fileName: String,
        val size: Long,
        val time: Long,
        val expiresAt: Long,
        val bytes: Long = 0,
        val total: Long = 0,
        val error: String? = null,
        val uri: String? = null,
        val mime: String? = null,
    ) {
        val canCancel get() = kind == Kind.Sending || kind == Kind.Waiting || kind == Kind.Receiving
        val canReject get() = kind == Kind.Ready || kind == Kind.ReceiveFailed
        val canReceive get() = kind == Kind.Ready
        val canRetry get() = kind == Kind.SendFailed || kind == Kind.ReceiveFailed
        val canOpen get() = uri != null && (kind == Kind.Saved || kind == Kind.SavedPending)
    }

    data class State(
        val phase: Phase = Phase.Unpaired,
        val detail: String = "",
        val selfId: String = "",
        val selfName: String = "",
        val devices: List<Device> = emptyList(),
        val inbox: List<Row> = emptyList(),
        val records: List<Row> = emptyList(),
        val message: String = "",
        val renameError: String = "",
    )

    private lateinit var app: Context
    private lateinit var prefs: SharedPreferences
    private val _state = MutableStateFlow(State())
    val state: StateFlow<State> = _state

    private val lock = Any()
    private var group = ""
    private var peers: List<QiAirdropDevice> = emptyList()
    private var inboxRows: List<QiAirdropTransfer> = emptyList()
    private var sentRows: List<QiAirdropTransfer> = emptyList()
    private var records: List<Record> = emptyList()
    private val jobs = linkedMapOf<String, Job>()
    /** 本机已取消、服务端还没回执的上传：对账期间直接显示「已取消发送」。 */
    private val cancelledSends = mutableSetOf<String>()
    private var phase = Phase.Unpaired
    private var detail = ""
    private var message = ""
    private var renameError = ""

    /** 改名后变化，页面据此重启 observe，让后续重新注册使用新资料。 */
    val profile = MutableStateFlow<QiAirdropProfile?>(null)

    /** 「重新检查 / 重试」：页面据此重启 observe（重新探测能力、注册、对账）。 */
    val retrySignal = MutableStateFlow(0)

    @Synchronized
    fun init(context: Context) {
        if (::app.isInitialized) return
        app = context.applicationContext
        prefs = app.getSharedPreferences("qi_airdrop", Context.MODE_PRIVATE)
        profile.value = loadProfile()
    }

    // ---------- 本机资料 ----------

    private fun formFactor(): String =
        if (app.resources.configuration.smallestScreenWidthDp >= 600) "tablet" else "mobile"

    fun validName(input: String): String? {
        val n = input.trim()
        return n.takeIf { it.toByteArray().size in 1..128 && it.none(Char::isISOControl) }
    }

    private fun defaultName(): String {
        val user = runCatching { Settings.Global.getString(app.contentResolver, Settings.Global.DEVICE_NAME) }.getOrNull()
        for (candidate in listOf(user, Build.MODEL)) {
            var n = candidate?.trim()?.filterNot(Char::isISOControl) ?: continue
            while (n.toByteArray().size > 128) n = n.dropLast(1)
            validName(n)?.let { return it }
        }
        return if (formFactor() == "tablet") "Android 平板" else "Android 手机"
    }

    private fun loadProfile(): QiAirdropProfile {
        val name = prefs.getString("name", null)?.let(::validName) ?: defaultName()
        val at = prefs.getLong("name_at", 0L).coerceIn(0L, (1L shl 53) - 1)
        return QiAirdropProfile(name, "android", formFactor(), at)
    }

    fun rename(input: String, onDone: (Boolean) -> Unit) {
        val name = validName(input)
        if (name == null) {
            synchronized(lock) { renameError = "名称需为 1–128 个字节，且不能包含控制字符。" }
            publish()
            onDone(false)
            return
        }
        val next = QiAirdropProfile(name, "android", formFactor(), System.currentTimeMillis())
        val client = QiSync.airdrop
        launch {
            val ok = try {
                client?.registerDevice(next)
                true
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                synchronized(lock) { renameError = "保存失败：${reason(e)}，请重试" }
                false
            }
            if (ok) {
                prefs.edit().putString("name", name).putLong("name_at", next.updatedAt).apply()
                synchronized(lock) { renameError = "" }
                profile.value = next
            }
            publish()
            launch(Dispatchers.Main) { onDone(ok) }
        }
    }

    // ---------- 配对与对账 ----------

    private fun groupOf(): String {
        val key = QiSync.pairCode?.let { QiKey.parse(it) } ?: return ""
        return MessageDigest.getInstance("SHA-256").digest("${key.verifier}@${key.server}".toByteArray())
            .joinToString("") { "%02x".format(it) }.take(32)
    }

    /** 每次页面回前台调用：换组后本地记录、任务与列表全部隔离。 */
    fun bind() {
        val g = groupOf()
        synchronized(lock) {
            if (g != group) {
                group = g
                peers = emptyList()
                inboxRows = emptyList()
                sentRows = emptyList()
                jobs.clear()
                message = ""
                records = loadRecords()
            }
            if (g.isEmpty()) phase = Phase.Unpaired else if (phase == Phase.Unpaired) phase = Phase.Checking
        }
        publish()
    }

    fun onRefresh(devices: List<QiAirdropDevice>, transfers: QiAirdropTransfers) {
        synchronized(lock) {
            peers = devices
            inboxRows = transfers.inbox
            sentRows = transfers.sent
            phase = Phase.Ok
            detail = ""
            val ids = transfers.sent.map { it.transferId }.toSet()
            jobs.values.removeAll { it.out && it.done && it.transferId in ids }
            // 服务端已确认（received）的收件不再标「等待确认」
            val received = transfers.inbox.filter { it.state == "received" }.map { it.transferId }.toSet()
            var changed = false
            if (records.any { it.pendingAck && it.id in received }) {
                records = records.map { if (it.pendingAck && it.id in received) it.copy(pendingAck = false) else it }
                changed = true
            }
            cancelledSends.retainAll(transfers.sent.filter { it.state == "uploading" || it.state == "ready" }.map { it.transferId }.toSet())
            // 拒收 / 取消 / 过期后服务端删掉信封，文件名和大小随之消失：趁还看得到时记进本机记录，之后一直用它
            val known = records.map { it.id }.toSet()
            val meta = (transfers.inbox.map { it to false } + transfers.sent.map { it to true }).mapNotNull { (t, out) ->
                val name = t.fileName ?: return@mapNotNull null
                if (t.transferId in known) return@mapNotNull null
                val peerId = if (out) t.toDeviceId else t.fromDeviceId
                Record(t.transferId, out, peerId, peerNameLocked(peerId), name, t.plaintextSize ?: 0, t.createdAt, mime = t.mimeType)
            }
            if (meta.isNotEmpty()) {
                records = (records + meta).take(200)
                changed = true
            }
            if (changed) saveRecords()
        }
        publish()
    }

    fun onError(e: Exception) {
        // 兜底：任何路径上的列表类 404 都先复查能力，不支持就进升级引导，绝不翻成「文件已过期」
        if (e is QiAirdropHttpException && e.status == 404) {
            synchronized(lock) {
                phase = Phase.Network
                detail = "中转服务器暂时出错，请重试"
            }
            publish()
            val client = QiSync.airdrop ?: return
            launch {
                val supported = try {
                    client.probeCapabilities()
                } catch (c: CancellationException) {
                    throw c
                } catch (_: Exception) {
                    return@launch
                }
                if (!supported) onError(QiAirdropUpgradeRequired())
            }
            return
        }
        synchronized(lock) {
            when {
                e is QiAirdropUpgradeRequired -> phase = Phase.Upgrade
                e is QiAirdropHttpException && (e.status == 401 || e.status == 403) -> phase = Phase.Auth
                else -> {
                    phase = Phase.Network
                    detail = reason(e)
                }
            }
        }
        publish()
    }

    fun connectionLost() {
        synchronized(lock) {
            if (phase == Phase.Ok || phase == Phase.Checking) {
                phase = Phase.Network
                detail = "暂时连不上服务器，稍后自动重试"
            }
        }
        publish()
    }

    fun checking() {
        synchronized(lock) { if (phase != Phase.Ok) phase = Phase.Checking }
        publish()
    }

    /** 手动对账（传输结束、取消、拒收、移除之后）。能力未就绪时不发请求，交给 observe 重新探测。 */
    fun refresh() {
        if (synchronized(lock) { phase != Phase.Ok && phase != Phase.Network }) return
        val client = QiSync.airdrop ?: return
        launch {
            try {
                val devices = client.fetchDevices()
                onRefresh(devices, client.fetchTransfers())
            } catch (e: CancellationException) {
                throw e
            } catch (_: IllegalStateException) {
                // 客户端已关闭或能力未就绪：不改页面状态，等 observe 重新探测
            } catch (e: QiAirdropHttpException) {
                // 对账接口 404：中转多半热切换成了旧版，重新探测能力；旧版就显示升级引导，而不是「文件已过期」
                if (e.status == 404) {
                    val supported = try { client.probeCapabilities() } catch (c: CancellationException) { throw c } catch (_: Exception) { null }
                    onError(if (supported == false) QiAirdropUpgradeRequired() else QiAirdropHttpException(500))
                } else {
                    onError(e)
                }
            } catch (e: Exception) {
                onError(e)
            }
        }
    }

    fun note(text: String) {
        synchronized(lock) { message = text }
        publish()
    }

    // ---------- 任务（由 QiAirdropService 调用） ----------

    fun peerName(id: String): String = synchronized(lock) { peerNameLocked(id) }

    private fun peerNameLocked(id: String): String =
        peers.firstOrNull { it.deviceId == id }?.profile?.name
            ?: records.firstOrNull { it.peerId == id }?.peer
            ?: "未知设备"

    fun transfer(id: String): QiAirdropTransfer? = synchronized(lock) { inboxRows.firstOrNull { it.transferId == id } }

    fun isTarget(id: String): Boolean = synchronized(lock) {
        peers.any { it.deviceId == id && it.profile != null } && id != QiSync.airdrop?.deviceId
    }

    fun putJob(job: Job) {
        synchronized(lock) {
            jobs[job.key] = job
            message = ""
        }
        publish()
    }

    fun updateJob(key: String, change: (Job) -> Job) {
        synchronized(lock) { jobs[key]?.let { jobs[key] = change(it) } }
        publish()
    }

    fun dropJob(key: String) {
        synchronized(lock) { jobs.remove(key) }
        publish()
    }

    /** 用户取消：立即移除任务；上传已有传送 ID 的，保留文件名与大小并先显示「已取消发送」。 */
    fun cancelJob(key: String) {
        synchronized(lock) {
            val job = jobs.remove(key) ?: return@synchronized
            val id = job.transferId ?: return@synchronized
            if (!job.out) return@synchronized
            cancelledSends += id
            if (records.none { it.id == id }) {
                records = (listOf(Record(id, true, job.peerId, peerNameLocked(job.peerId), job.fileName, job.size, job.started, mime = job.mime)) + records).take(200)
                saveRecords()
            }
        }
        publish()
        refresh()
    }

    fun job(key: String): Job? = synchronized(lock) { jobs[key] }

    fun jobByTransfer(id: String): Job? = synchronized(lock) { jobs.values.firstOrNull { it.out && it.transferId == id } }

    fun remember(r: Record) {
        synchronized(lock) {
            records = (listOf(r) + records.filter { it.id != r.id }).take(200)
            saveRecords()
        }
        publish()
    }

    fun record(id: String): Record? = synchronized(lock) { records.firstOrNull { it.id == id } }

    // ---------- 展示 ----------

    private fun publish() {
        val s = synchronized(lock) { build() }
        _state.value = s
    }

    private fun build(): State {
        val self = QiSync.airdrop?.deviceId ?: ""
        val devices = peers.filter { it.deviceId != self }.map {
            Device(it.deviceId, it.profile?.name ?: "未知设备", it.profile?.formFactor ?: "mobile", it.online, it.lastSeenAt, it.profile != null)
        }.sortedWith(compareByDescending<Device> { it.online }.thenByDescending { it.lastSeenAt })

        val waiting = mutableListOf<Row>()
        val done = mutableListOf<Row>()
        for (t in inboxRows) {
            val r = records.firstOrNull { it.id == t.transferId }
            val name = t.fileName ?: r?.name ?: "文件"
            val size = t.plaintextSize ?: r?.size ?: 0
            val peer = peerNameLocked(t.fromDeviceId)
            val job = jobs[t.transferId]
            when (t.state) {
                "ready" -> waiting += when {
                    job != null && job.error == null && !job.done ->
                        Row(t.transferId, false, Kind.Receiving, peer, name, size, t.createdAt, t.expiresAt, job.bytes, job.total)
                    r?.uri != null ->
                        Row(t.transferId, false, Kind.SavedPending, peer, name, size, t.createdAt, t.expiresAt, uri = r.uri, mime = r.mime)
                    job?.error != null ->
                        Row(t.transferId, false, Kind.ReceiveFailed, peer, name, size, t.createdAt, t.expiresAt, error = job.error)
                    else -> Row(t.transferId, false, Kind.Ready, peer, name, size, t.createdAt, t.expiresAt)
                }
                "received", "cancelled", "rejected", "expired" -> {
                    val kind = when (t.state) {
                        "received" -> Kind.Saved
                        "cancelled" -> Kind.Cancelled
                        "rejected" -> Kind.Rejected
                        else -> Kind.Expired
                    }
                    done += Row(t.transferId, false, kind, peer, r?.name ?: name, r?.size ?: size, t.finishedAt ?: t.createdAt,
                        t.expiresAt, uri = r?.uri.takeIf { kind == Kind.Saved }, mime = r?.mime)
                }
            }
        }
        val listed = mutableSetOf<String>()
        for (t in sentRows) {
            listed += t.transferId
            val r = records.firstOrNull { it.id == t.transferId }
            val cancelledHere = t.transferId in cancelledSends
            val kind = when (t.state) {
                "uploading" -> if (cancelledHere) Kind.SendCancelled else Kind.Sending
                "ready" -> if (cancelledHere) Kind.SendCancelled else Kind.Waiting
                "received" -> Kind.Delivered
                "cancelled" -> Kind.SendCancelled
                "rejected" -> Kind.SendRejected
                "expired" -> Kind.SendExpired
                else -> continue
            }
            val job = jobs.values.firstOrNull { it.out && it.transferId == t.transferId && !it.done }
            val size = t.plaintextSize ?: r?.size ?: 0
            done += Row(t.transferId, true, kind, peerNameLocked(t.toDeviceId), t.fileName ?: r?.name ?: "文件", size,
                r?.time ?: t.createdAt, t.expiresAt, job?.bytes ?: 0, job?.total ?: size)
        }
        for (job in jobs.values) {
            if (!job.out || job.transferId in listed) continue
            val kind = when {
                job.error != null -> Kind.SendFailed
                job.done -> Kind.Waiting
                else -> Kind.Sending
            }
            done += Row(job.transferId ?: job.key, true, kind, peerNameLocked(job.peerId), job.fileName, job.size, job.started, 0,
                job.bytes, job.total, job.error)
        }
        return State(
            phase = if (group.isEmpty()) Phase.Unpaired else phase,
            detail = detail,
            selfId = self,
            selfName = profile.value?.name ?: "",
            devices = devices,
            inbox = waiting,
            records = done.sortedByDescending { it.time }.take(100),
            message = message,
            renameError = renameError,
        )
    }

    // ---------- 持久化 ----------

    private fun recordsFile() = File(app.noBackupFilesDir, "airdrop-records-$group.json")

    private fun loadRecords(): List<Record> {
        if (group.isEmpty()) return emptyList()
        return runCatching {
            val a = JSONArray(recordsFile().readText())
            (0 until a.length()).map { i ->
                val o = a.getJSONObject(i)
                Record(
                    o.getString("id"), o.getBoolean("out"), o.getString("peerId"), o.getString("peer"), o.getString("name"),
                    o.getLong("size"), o.getLong("time"), o.optString("uri").ifEmpty { null }, o.optString("mime").ifEmpty { null },
                    o.optBoolean("pendingAck"),
                )
            }
        }.getOrDefault(emptyList())
    }

    private fun saveRecords() {
        if (group.isEmpty()) return
        val a = JSONArray()
        for (r in records) {
            a.put(
                JSONObject().put("id", r.id).put("out", r.out).put("peerId", r.peerId).put("peer", r.peer).put("name", r.name)
                    .put("size", r.size).put("time", r.time).put("uri", r.uri ?: "").put("mime", r.mime ?: "").put("pendingAck", r.pendingAck),
            )
        }
        runCatching {
            val f = recordsFile()
            val tmp = File(f.parentFile, f.name + ".tmp")
            tmp.writeText(a.toString())
            tmp.renameTo(f)
        }
    }

    // ---------- 文案 ----------

    /** 给普通用户看的失败原因（网络、权限、空间、校验、过期）。 */
    fun reason(e: Throwable): String = when {
        e is QiAirdropTooLarge -> "文件超过 100 MiB，无法发送"
        e is QiAirdropHttpException -> when (e.status) {
            404, 410 -> "文件已过期，请对方重新发送"
            409 -> "传送状态已变化，请刷新后重试"
            413, 507 -> "中转服务器空间不足"
            429 -> "请求太频繁，请稍后重试"
            401, 403 -> "同步组认证已失效"
            else -> "中转服务器暂时出错，请重试"
        }
        e is SecurityException -> "没有权限读写这个文件"
        e.message?.contains("ENOSPC") == true || e.message?.contains("No space") == true -> "存储空间不足"
        e is java.net.SocketTimeoutException -> "网络超时，请重试"
        e is IOException -> "网络异常，请重试"
        e is IllegalArgumentException && e.message == "源文件已更改，请重新发送" -> "源文件已更改，请重新发送"
        e is IllegalArgumentException || e is IllegalStateException -> "文件校验失败"
        else -> "网络异常，请重试"
    }

    fun isDark(context: Context) =
        (context.resources.configuration.uiMode and Configuration.UI_MODE_NIGHT_MASK) == Configuration.UI_MODE_NIGHT_YES
}
