package com.osfans.trime.qi

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.os.IBinder
import android.os.SystemClock
import android.provider.DocumentsContract
import android.provider.MediaStore
import android.provider.OpenableColumns
import androidx.core.app.NotificationCompat
import androidx.core.app.ServiceCompat
import androidx.core.content.ContextCompat
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.launch
import java.io.File

/**
 * 隔空传送前台服务（foregroundServiceType="dataSync"）。只在用户发起上传或点「接收」时启动，
 * 显示进度通知与「取消」；所有传输结束立即 stopSelf()，绝不常驻空跑。
 * 收件：Android 10+ 写 MediaStore.Downloads 的 Download/YiQi/（IS_PENDING 写完再发布）；Android 7–9 写入用户经 SAF 选定的新文件。
 */
class QiAirdropService : Service() {
    companion object {
        private const val ACTION_SEND = "im.yiqi.airdrop.SEND"
        private const val ACTION_RECEIVE = "im.yiqi.airdrop.RECEIVE"
        private const val ACTION_CANCEL = "im.yiqi.airdrop.CANCEL"
        private const val CHANNEL = "qi_airdrop"
        private const val NOTIFY_ID = 0x5951
        const val SAVE_DIR = "Download/YiQi"

        /** uri 来自 ACTION_OPEN_DOCUMENT；读权限随 Intent 一并授予本服务。 */
        fun send(context: Context, to: String, uri: Uri, name: String, mime: String?, size: Long?) {
            val key = "out-" + randomId()
            QiAirdropHub.putJob(
                QiAirdropHub.Job(key, true, to, name, size ?: 0, System.currentTimeMillis(), total = size ?: 0,
                    uri = uri.toString(), mime = mime),
            )
            start(context, Intent(context, QiAirdropService::class.java).setAction(ACTION_SEND)
                .setDataAndType(uri, mime).addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                .putExtra("key", key).putExtra("to", to).putExtra("name", name).putExtra("size", size ?: -1L))
        }

        /** destination 仅 Android 7–9 使用：用户在 SAF 里新建的文件。 */
        fun receive(context: Context, transferId: String, destination: Uri? = null) {
            val t = QiAirdropHub.transfer(transferId) ?: return
            QiAirdropHub.putJob(
                QiAirdropHub.Job(transferId, false, t.fromDeviceId, t.fileName ?: "文件", t.plaintextSize ?: 0,
                    System.currentTimeMillis(), transferId, total = t.plaintextSize ?: 0),
            )
            val i = Intent(context, QiAirdropService::class.java).setAction(ACTION_RECEIVE).putExtra("key", transferId)
            if (destination != null) i.setData(destination).addFlags(Intent.FLAG_GRANT_WRITE_URI_PERMISSION or Intent.FLAG_GRANT_READ_URI_PERMISSION)
            start(context, i)
        }

        fun cancel(context: Context, key: String) {
            context.startService(Intent(context, QiAirdropService::class.java).setAction(ACTION_CANCEL).putExtra("key", key))
        }

        private fun start(context: Context, intent: Intent) = ContextCompat.startForegroundService(context, intent)
    }

    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private val running = java.util.concurrent.ConcurrentHashMap<String, Job>()
    private var lastStartId = 0
    private var lastNotify = 0L
    private val main = android.os.Handler(android.os.Looper.getMainLooper())

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        QiSync.init(this)
        QiAirdropHub.init(this)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val nm = getSystemService(NotificationManager::class.java)
            nm.createNotificationChannel(NotificationChannel(CHANNEL, "隔空传送", NotificationManager.IMPORTANCE_LOW))
        }
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        lastStartId = startId
        // 通过 startForegroundService 启动后必须尽快进入前台
        val type = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC else 0
        ServiceCompat.startForeground(this, NOTIFY_ID, notification(), type)
        val key = intent?.getStringExtra("key")
        when (intent?.action) {
            ACTION_SEND -> if (key != null && intent.data != null) launchJob(key) { send(key, intent) }
            ACTION_RECEIVE -> if (key != null) launchJob(key) { receive(key, intent.data) }
            ACTION_CANCEL -> if (key != null) cancelJob(key)
        }
        stopIfIdle()
        return START_NOT_STICKY
    }

    // Android 15+：dataSync 前台服务到时限时停止全部任务
    override fun onTimeout(startId: Int, fgsType: Int) {
        running.keys.toList().forEach(::cancelJob)
        stopIfIdle()
    }

    // 收尾中的取消（上传方要在服务端取消，最多 5 秒）在 NonCancellable 里跑，不随服务销毁打断
    override fun onDestroy() {
        running.keys.toList().forEach(::cancelJob)
        super.onDestroy()
    }

    /**
     * 用户取消（应用内或通知）：立刻把任务移出前台计数并更新页面，前台服务随即退出；
     * 协程自己在后台把服务端取消、清理待发布条目做完，不再占用前台服务。
     */
    private fun cancelJob(key: String) {
        running.remove(key)?.cancel()
        QiAirdropHub.cancelJob(key)
    }

    private fun launchJob(key: String, block: suspend () -> Unit) {
        if (running.containsKey(key)) return
        val job = scope.launch { block() }
        running[key] = job
        // 不能在已取消的协程里再 launch 收尾（会直接被取消、永不执行）；完成回调无条件投递到主线程
        job.invokeOnCompletion {
            main.post {
                if (running.remove(key, job)) stopIfIdle()
            }
        }
    }

    private fun stopIfIdle() {
        if (running.isNotEmpty()) {
            notifyProgress(force = true)
            return
        }
        ServiceCompat.stopForeground(this, ServiceCompat.STOP_FOREGROUND_REMOVE)
        stopSelf(lastStartId)
    }

    // ---------- 发送 ----------

    private suspend fun send(key: String, intent: Intent) {
        val uri = intent.data ?: return
        val to = intent.getStringExtra("to") ?: return
        val name = intent.getStringExtra("name") ?: "文件"
        val size = intent.getLongExtra("size", -1L).takeIf { it >= 0 }
        val client = QiSync.airdrop
        if (client == null) {
            QiAirdropHub.updateJob(key) { it.copy(error = "需要先加入同步组") }
            return
        }
        try {
            val id = client.sendStream(name, intent.type ?: contentResolver.getType(uri), size,
                { contentResolver.openInputStream(uri) ?: throw java.io.FileNotFoundException() }, to) { id, n, total ->
                QiAirdropHub.updateJob(key) { it.copy(transferId = id, bytes = n, total = total) }
                notifyProgress()
            }
            val job = QiAirdropHub.job(key)
            QiAirdropHub.remember(
                QiAirdropHub.Record(id, true, to, QiAirdropHub.peerName(to), name, job?.total ?: size ?: 0, job?.started ?: System.currentTimeMillis()),
            )
            QiAirdropHub.updateJob(key) { it.copy(transferId = id, done = true) }
        } catch (e: CancellationException) {
            QiAirdropHub.dropJob(key) // 取消上传：服务端随即取消，记录显示「已取消发送」
            throw e
        } catch (e: Exception) {
            QiAirdropHub.updateJob(key) { it.copy(error = QiAirdropHub.reason(e)) }
        } finally {
            QiAirdropHub.refresh()
        }
    }

    // ---------- 接收 ----------

    private suspend fun receive(id: String, safDestination: Uri?) {
        val client = QiSync.airdrop ?: return
        val t = QiAirdropHub.transfer(id) ?: return
        val name = t.fileName ?: "文件"
        val mime = t.mimeType ?: "application/octet-stream"
        val size = t.plaintextSize ?: 0
        // 先建好目标（MediaStore 待发布条目或 SAF 新文件），崩溃恢复时据此核对是否已发布
        val planned: Uri = safDestination ?: if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            contentResolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, ContentValues().apply {
                put(MediaStore.MediaColumns.DISPLAY_NAME, name)
                put(MediaStore.MediaColumns.MIME_TYPE, mime)
                put(MediaStore.MediaColumns.RELATIVE_PATH, Environment.DIRECTORY_DOWNLOADS + "/YiQi")
                put(MediaStore.MediaColumns.IS_PENDING, 1)
            }) ?: run {
                QiAirdropHub.updateJob(id) { it.copy(error = "无法在下载目录创建文件") }
                return
            }
        } else {
            QiAirdropHub.updateJob(id) { it.copy(error = "请选择保存位置") }
            return
        }
        var used = false
        try {
            val acked = client.receiveToStream(
                t,
                publishFile = { temp -> used = true; publish(temp, planned, size) },
                onProgress = { n, total ->
                    QiAirdropHub.updateJob(id) { it.copy(bytes = n, total = total) }
                    notifyProgress()
                },
                plannedDestination = planned.toString(),
                verifyPublished = { dest -> verify(Uri.parse(dest), size) },
            )
            val saved = if (used) planned.toString() else QiAirdropHub.record(id)?.uri ?: planned.toString()
            if (!used) cleanup(planned, safDestination != null)
            QiAirdropHub.remember(
                QiAirdropHub.Record(id, false, t.fromDeviceId, QiAirdropHub.peerName(t.fromDeviceId), name, size,
                    System.currentTimeMillis(), saved, mime, pendingAck = !acked),
            )
            QiAirdropHub.dropJob(id)
        } catch (e: CancellationException) {
            if (!used) cleanup(planned, safDestination != null)
            QiAirdropHub.dropJob(id) // 取消下载只停本地，仍可重新接收
            throw e
        } catch (e: Exception) {
            if (!used) cleanup(planned, safDestination != null)
            QiAirdropHub.updateJob(id) { it.copy(error = QiAirdropHub.reason(e)) }
        } finally {
            QiAirdropHub.refresh()
        }
    }

    /** 把已校验的私有临时文件复制到目标，核对大小后发布（清 IS_PENDING）；返回持久 URI。 */
    private fun publish(temp: File, target: Uri, size: Long): String {
        contentResolver.openOutputStream(target, "wt").use { out ->
            requireNotNull(out)
            temp.inputStream().use { it.copyTo(out, 65536) }
        }
        require(length(target) == size) { "文件校验失败" }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q && target.authority == MediaStore.AUTHORITY) {
            contentResolver.update(target, ContentValues().apply { put(MediaStore.MediaColumns.IS_PENDING, 0) }, null, null)
        }
        return target.toString()
    }

    private fun verify(uri: Uri, size: Long): Boolean = runCatching {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q && uri.authority == MediaStore.AUTHORITY) {
            contentResolver.query(uri, arrayOf(MediaStore.MediaColumns.IS_PENDING), null, null, null)?.use {
                it.moveToFirst() && it.getInt(0) == 0
            } == true && length(uri) == size
        } else {
            length(uri) == size
        }
    }.getOrDefault(false)

    private fun length(uri: Uri): Long =
        contentResolver.openFileDescriptor(uri, "r")?.use { it.statSize }
            ?: contentResolver.query(uri, arrayOf(OpenableColumns.SIZE), null, null, null)?.use { if (it.moveToFirst()) it.getLong(0) else -1L }
            ?: -1L

    /** 没用上的目标：MediaStore 待发布条目直接删；SAF 新建的空文件也删掉（用户取消授权或失败不留空壳）。 */
    private fun cleanup(uri: Uri, saf: Boolean) {
        runCatching {
            if (saf) DocumentsContract.deleteDocument(contentResolver, uri) else contentResolver.delete(uri, null, null)
        }
    }

    // ---------- 通知 ----------

    private fun notifyProgress(force: Boolean = false) {
        if (running.isEmpty()) return // 已退出前台：不再补发常驻通知
        val now = SystemClock.elapsedRealtime()
        if (!force && now - lastNotify < 500) return
        lastNotify = now
        val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        runCatching { nm.notify(NOTIFY_ID, notification()) }
    }

    private fun notification(): Notification {
        val keys = running.keys.toList()
        val jobs = keys.mapNotNull { QiAirdropHub.job(it) }.filter { it.error == null && !it.done }
        val open = PendingIntent.getActivity(this, 0, Intent(this, QiAirdropActivity::class.java)
            .addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP), PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
        val b = NotificationCompat.Builder(this, CHANNEL)
            .setSmallIcon(if (jobs.any { it.out }) android.R.drawable.stat_sys_upload else android.R.drawable.stat_sys_download)
            .setContentIntent(open)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setSilent(true)
            .setForegroundServiceBehavior(NotificationCompat.FOREGROUND_SERVICE_IMMEDIATE)
        val job = jobs.firstOrNull()
        if (job == null) {
            b.setContentTitle("隔空传送").setContentText("正在准备…").setProgress(0, 0, true)
        } else {
            val verb = if (job.out) "正在发送" else "正在接收"
            b.setContentTitle(if (jobs.size > 1) "$verb ${job.fileName} 等 ${jobs.size} 个文件" else "$verb ${job.fileName}")
            b.setContentText(if (job.out) "发给 ${QiAirdropHub.peerName(job.peerId)}" else "来自 ${QiAirdropHub.peerName(job.peerId)}")
            if (job.total > 0) {
                b.setProgress(1000, (job.bytes * 1000 / job.total).toInt().coerceIn(0, 1000), false)
            } else {
                b.setProgress(0, 0, true)
            }
            val cancel = PendingIntent.getService(this, job.key.hashCode(), Intent(this, QiAirdropService::class.java)
                .setAction(ACTION_CANCEL).putExtra("key", job.key), PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
            b.addAction(0, if (job.out) "取消发送" else "取消下载", cancel)
        }
        return b.build()
    }
}
