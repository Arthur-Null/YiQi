package com.osfans.trime.qi

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.async
import kotlinx.coroutines.supervisorScope
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.asSharedFlow
import kotlinx.coroutines.flow.onSubscription
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import okhttp3.Call
import okhttp3.HttpUrl.Companion.toHttpUrl
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody
import okhttp3.RequestBody.Companion.toRequestBody
import okhttp3.Response
import okio.BufferedSink
import okio.ByteString.Companion.toByteString
import java.io.File
import java.io.IOException
import java.io.InputStream
import java.io.RandomAccessFile
import java.net.URI
import java.security.MessageDigest
import java.util.concurrent.TimeUnit

class QiAirdropHttpException(val status: Int) : IOException("HTTP $status")
class QiAirdropUpgradeRequired : IOException("请升级中转服务后重试")
class QiAirdropTooLarge : IOException("文件超过 100 MiB")
class QiAirdropEvent(val type: String, val transferId: String? = null)

private const val ROOT = "/v1/transfers"
private const val PROBE = "/v1/capabilities"
private const val BINARY = "application/octet-stream"

internal fun httpBase(server: String): String {
    val uri = URI(server)
    require(uri.rawUserInfo == null && !uri.host.isNullOrEmpty() && uri.port != 0 && uri.port <= 65535)
    val tls = uri.scheme == "wss"
    require(tls || uri.scheme == "ws")
    val url = ((if (tls) "https://" else "http://") + uri.rawAuthority).toHttpUrl()
    if (!tls) {
        val host = url.host
        require(host == "localhost" || host == "::1" ||
            (host.matches(Regex("""127(\.[0-9]{1,3}){3}""")) && host.split('.').all { it.toInt() <= 255 })) {
            "请配置 HTTPS 中转服务器"
        }
    }
    return url.toString().removeSuffix("/")
}

/** One instance per pairing. Use QiSync.airdrop after init. All blocking work and callbacks run off main. */
class QiAirdropClient(
    key: QiKey,
    val deviceId: String,
    private val privateDir: File,
) {
    companion object {
        const val MAX_FILE_BYTES = 104857600L
        private val http = OkHttpClient.Builder()
            .followRedirects(false).followSslRedirects(false).retryOnConnectionFailure(false)
            .readTimeout(90, TimeUnit.SECONDS).writeTimeout(90, TimeUnit.SECONDS).build()
    }

    private val base = httpBase(key.server)
    private val group = key.verifier + "@" + base
    private val token = key.authToken
    private val crypto = QiAirdropCrypto(key.raw)
    private val journal = File(privateDir, "airdrop-" + MessageDigest.getInstance("SHA-256")
        .digest((group + "/" + validDevice(deviceId)).toByteArray()).toByteString().hex())
    private val registration = Mutex()
    private val receiving = Mutex()
    private var registered: Pair<QiAirdropProfile, String>? = null
    private val notifications = MutableSharedFlow<QiAirdropEvent>(extraBufferCapacity = 32)
    val events = notifications.asSharedFlow()
    @Volatile private var enabled = false
    @Volatile private var closed = false
    private val calls = mutableSetOf<Call>()
    @Volatile internal var onEnabled: (() -> Unit)? = null

    internal fun close() {
        closed = true
        synchronized(calls) { calls.toList() }.forEach { it.cancel() }
        onEnabled = null
    }

    internal fun receiveEvent(frame: String) {
        val event = readWire(frame.byteInputStream())
        val type = event.string("t")
        when (type) {
            "devices-changed" -> {
                event.exact("t")
                notify(QiAirdropEvent(type))
            }
            "file-ready", "file-received", "file-cancelled" -> {
                event.exact("t", "transferId")
                notify(QiAirdropEvent(type, validTransfer(event.string("transferId"))))
            }
        }
    }

    internal fun notify(event: QiAirdropEvent) {
        if (!closed && enabled) notifications.tryEmit(event)
    }

    private suspend fun <T> request(
        method: String,
        path: String,
        body: RequestBody? = null,
        consume: (Response) -> T,
    ): T = supervisorScope {
        check(!closed && (enabled || path == PROBE))
        val req = Request.Builder().url(base + path)
            .header("Authorization", "Bearer $token")
            .header("X-YiQi-Device-ID", deviceId)
            .header("User-Agent", "YiQi")
            .header("Accept-Encoding", "identity")
            .method(method, body ?: if (method == "POST") ByteArray(0).toRequestBody() else null)
            .build()
        val call = http.newCall(req)
        // Wait for the worker to close its streams before a cancelled operation deletes its snapshot.
        synchronized(calls) {
            check(!closed)
            calls.add(call)
        }
        val worker = async(Dispatchers.IO) {
            call.execute().use { response ->
                if (!response.isSuccessful) throw QiAirdropHttpException(response.code)
                check(!closed)
                consume(response)
            }
        }
        try {
            worker.await()
        } catch (e: Exception) {
            // A cancelled socket may throw IOException before the IO worker notices cancellation.
            currentCoroutineContext().ensureActive()
            throw e
        } finally {
            synchronized(calls) { calls.remove(call) }
            if (!worker.isCompleted) call.cancel()
        }
    }

    private suspend fun record(method: String, path: String, json: String? = null): Wire {
        val body = json?.toByteArray()?.also { require(it.size <= 16384) }
            ?.toRequestBody("application/json".toMediaType())
        return request(method, path, body) {
            require(it.code == 200 || (path == ROOT && method == "POST" && it.code == 201))
            readWire(it.body!!.byteStream())
        }
    }

    /** False only for an old/disabled relay. HTTP 401 means re-pair. Other failures are retryable configuration errors. */
    suspend fun probeCapabilities(): Boolean {
        val supported = try {
            request("GET", PROBE) {
                require(it.code == 200)
                capabilities(it.body!!.byteStream())
            }
        } catch (e: QiAirdropHttpException) {
            enabled = false
            if (e.status != 404 && e.status != 405) throw e
            false
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            enabled = false
            throw e
        }
        enabled = supported
        if (supported) onEnabled?.invoke()
        return supported
    }

    suspend fun registerDevice(profile: QiAirdropProfile): QiAirdropDevice = registration.withLock {
        val cipher = registered?.takeIf { it.first == profile }?.second ?: crypto.sealProfile(deviceId, profile)
        registered = profile to cipher
        val row = record("PUT", "/v1/devices/me", json("profileCipher" to cipher))
        require(row.string("profileCipher") == cipher)
        row.device(crypto).also { require(it.deviceId == deviceId && it.profile == profile) }
    }

    suspend fun fetchDevices(): List<QiAirdropDevice> = request("GET", "/v1/devices") { response ->
        require(response.code == 200)
        buildList {
            readLists(response.body!!.byteStream(), setOf("devices"), 256) { _, row -> add(row.device(crypto)) }
        }
    }

    suspend fun removeDevice(id: String) {
        require(validDevice(id) != deviceId)
        request("DELETE", "/v1/devices/$id") { require(it.code == 204) }
    }

    suspend fun fetchTransfers(): QiAirdropTransfers = request("GET", ROOT) { response ->
        require(response.code == 200)
        val inbox = mutableListOf<QiAirdropTransfer>()
        val sent = mutableListOf<QiAirdropTransfer>()
        readLists(response.body!!.byteStream(), setOf("inbox", "sent"), 4096) { list, row ->
            val incoming = list == "inbox"
            (if (incoming) inbox else sent).add(row.transfer(deviceId, incoming, crypto, group))
        }
        QiAirdropTransfers(inbox, sent)
    }

    suspend fun cancelTransfer(id: String) {
        request("DELETE", "$ROOT/${validTransfer(id)}") { require(it.code == 204) }
    }

    /** Progress reports transfer ID, confirmed plaintext bytes and total. Null size means unknown SAF length. */
    suspend fun sendStream(
        fileName: String,
        mimeType: String?,
        expectedSize: Long?,
        openInputStream: () -> InputStream,
        toDeviceId: String,
        onProgress: (String, Long, Long) -> Unit = { _, _, _ -> },
    ): String = withContext(Dispatchers.IO) {
        if (expectedSize != null && expectedSize > MAX_FILE_BYTES) throw QiAirdropTooLarge()
        require(expectedSize == null || expectedSize >= 0)
        val route = Route(randomId(), deviceId, toDeviceId)
        require(fetchDevices().any { it.deviceId == toDeviceId && it.profile != null })
        val file = File.createTempFile("qi-send-", ".tmp", privateDir)
        val snapshot = try {
            RandomAccessFile(file, "rw")
        } finally {
            // Unlink immediately: no other path can modify the snapshot or retain it after process death.
            file.delete()
        }
        snapshot.use { out ->
            check(!file.exists())
            val digest = MessageDigest.getInstance("SHA-256")
            var size = 0L
            openInputStream().use { source ->
                val buffer = ByteArray(65536)
                while (true) {
                    ensureActive()
                    check(!closed)
                    val n = source.read(buffer, 0, minOf(buffer.size.toLong(), MAX_FILE_BYTES + 1 - size).toInt())
                    if (n == -1) break
                    require(n > 0)
                    size += n
                    if (size > MAX_FILE_BYTES) throw QiAirdropTooLarge()
                    digest.update(buffer, 0, n)
                    out.write(buffer, 0, n)
                }
            }
            require(expectedSize == null || expectedSize == size) { "源文件已更改，请重新发送" }
            val envelope = Envelope(sanitizeFileName(fileName, route.id), mimeType?.takeIf(::validMime) ?: BINARY,
                size, digest.digest().toByteString().hex())
            onProgress(route.id, 0, size)
            try {
                upload(route, envelope, out) { onProgress(route.id, it, size) }
            } catch (e: CancellationException) {
                withContext(NonCancellable) { withTimeoutOrNull(5000) { runCatching { cancelTransfer(route.id) } } }
                throw e
            }
            route.id
        }
    }

    private suspend fun upload(route: Route, envelope: Envelope, file: RandomAccessFile, progress: (Long) -> Unit) {
        val blocks = Blocks(route, envelope)
        val cipher = crypto.sealEnvelope(route, envelope)
        val create = json("transferId" to route.id, "fromDeviceId" to deviceId, "toDeviceId" to route.to,
            "plaintextSize" to envelope.size, "chunkCount" to blocks.count,
            "ciphertextSize" to envelope.size + TAG * blocks.count, "envelopeCipher" to cipher)
        val path = "$ROOT/${route.id}"
        var cursor: Int? = null
        var attempts = 0
        while (true) {
            try {
                val start = cursor
                if (start == null || start == blocks.count) {
                    val row = if (start == null) record("POST", ROOT, create) else record("POST", "$path/commit")
                    require(row.string("envelopeCipher") == cipher)
                    val result = row.transfer(deviceId, false, crypto, group)
                    require(result.route == route)
                    if (result.state == "ready") return
                    require(start == null)
                    cursor = requireNotNull(result.nextChunk)
                } else {
                    val end = blocks.batchEnd(start)
                    val body = Batch(file, blocks, start, end)
                    request("PUT", "$path/chunks?startChunk=$start", body) {
                        require(it.code == 200)
                        val row = readWire(it.body!!.byteStream())
                        row.exact("nextChunk")
                        require(row.number("nextChunk") == end.toLong())
                    }
                    cursor = end
                    progress(minOf(envelope.size, end.toLong() * CHUNK))
                }
                attempts = 0
            } catch (e: IOException) {
                if (attempts >= 3 || (e is QiAirdropHttpException && e.status < 500 && e.status !in setOf(409, 429))) throw e
                delay(1000L shl attempts++)
                val row = fetchTransfers().sent.singleOrNull { it.transferId == route.id }
                if (row == null && cursor != null) throw e
                if (row != null) {
                    require(row.route == route)
                    if (row.state == "received") return
                    require(row.envelope?.json() == envelope.json())
                    if (row.state == "ready") return
                    cursor = requireNotNull(row.nextChunk)
                }
            }
        }
    }

    private class Batch(
        val src: RandomAccessFile, val blocks: Blocks, val start: Int, val end: Int,
    ) : RequestBody() {
        override fun contentType() = BINARY.toMediaType()
        override fun contentLength() = (start until end).sumOf { blocks.length(it).toLong() + TAG }
        override fun writeTo(sink: BufferedSink) {
            src.seek(start.toLong() * CHUNK)
            for (index in start until end) {
                val plain = ByteArray(blocks.length(index)).also { src.readFully(it) }
                sink.write(blocks.encrypt(index, plain))
            }
        }
    }

    /**
     * openTempFile must create a fresh, exclusive app-private file. publishFile copies the
     * verified file to a new SAF/MediaStore destination, closes it and clears IS_PENDING.
     * Return the durable URI only on success, otherwise throw. The host can supply a planned
     * destination and a recovery check for a crash between publication and the journal update.
     * Returns false if saved but still awaiting ACK. Cancelling download never rejects a file.
     */
    suspend fun receiveToStream(
        transfer: QiAirdropTransfer,
        openTempFile: () -> File = { File.createTempFile("qi-receive-", ".tmp", privateDir) },
        publishFile: (File) -> String,
        onProgress: (Long, Long) -> Unit = { _, _ -> },
        plannedDestination: String? = null,
        verifyPublished: ((String) -> Boolean)? = null,
    ): Boolean = withContext(Dispatchers.IO) {
        receiving.withLock {
            require(transfer.group == group && transfer.toDeviceId == deviceId && transfer.state == "ready")
            val envelope = requireNotNull(transfer.envelope)
            val id = transfer.transferId
            val saved = File(journal, id)
            val pending = File(journal, "$id.pending")
            if (saved.exists()) {
                require(saved.bufferedReader().use { it.readLine() } == envelope.sha256)
                return@withLock retryAck(transfer)
            }
            if (pending.exists()) {
                val destination = pending.bufferedReader().use {
                    require(it.readLine() == envelope.sha256)
                    it.readText()
                }
                if (requireNotNull(verifyPublished)(destination)) {
                    check(pending.renameTo(saved))
                    return@withLock retryAck(transfer)
                }
                check(pending.delete())
            }
            val context = currentCoroutineContext()
            val temp = openTempFile()
            require(temp.isFile && temp.length() == 0L && temp.canonicalFile == temp.absoluteFile)
            try {
                request("GET", "$ROOT/$id/content") { response ->
                    val body = requireNotNull(response.body)
                    require(response.code == 200 && response.header("Content-Encoding") == null)
                    require(body.contentType()?.toString() == BINARY)
                    require(body.contentLength() == envelope.size + TAG * chunks(envelope.size))
                    temp.outputStream().use { out ->
                        Blocks(transfer.route, envelope).decrypt(body.byteStream(), out) {
                            context.ensureActive()
                            check(!closed)
                            onProgress(it, envelope.size)
                        }
                        out.fd.sync()
                    }
                }
                context.ensureActive()
                check(!closed)
                check(journal.isDirectory || journal.mkdirs())
                if (plannedDestination != null) {
                    require(verifyPublished != null && plannedDestination.isNotBlank())
                    persist(pending, envelope.sha256, plannedDestination)
                }
                val destination = publishFile(temp)
                require(destination.isNotBlank())
                persist(saved, envelope.sha256, destination)
                pending.delete()
                try {
                    ack(id)
                    true
                } catch (_: IOException) {
                    delay(1000)
                    retryAck(transfer)
                }
            } finally {
                temp.delete()
            }
        }
    }

    private fun persist(target: File, hash: String, destination: String) {
        val tmp = File.createTempFile("save-", ".tmp", journal)
        try {
            tmp.outputStream().use {
                it.write("$hash\n$destination".toByteArray())
                it.fd.sync()
            }
            check(tmp.renameTo(target))
        } finally {
            tmp.delete()
        }
    }

    private suspend fun ack(id: String) {
        request("POST", "$ROOT/$id/ack") { require(it.code == 204) }
    }

    private suspend fun retryAck(transfer: QiAirdropTransfer): Boolean = try {
        val current = fetchTransfers().inbox.singleOrNull { it.transferId == transfer.transferId }
        if (current?.state == "ready" && current.sha256 == transfer.sha256) {
            ack(transfer.transferId)
            true
        } else current?.state == "received"
    } catch (_: IOException) {
        false
    }

    /** Collect from the host foreground/service scope. Events are hints, never evidence of receipt. */
    suspend fun observe(
        profile: QiAirdropProfile,
        onRefresh: (List<QiAirdropDevice>, QiAirdropTransfers) -> Unit,
        onError: (Exception) -> Unit,
    ): Nothing = withContext(Dispatchers.IO) {
        suspend fun refresh(register: Boolean) {
            try {
                if (register) {
                    // 订阅 / 重连时一律重新探测：中转可能刚热切换成旧版，enabled 还是上一条连接留下的 true
                    if (!probeCapabilities()) throw QiAirdropUpgradeRequired()
                    registerDevice(profile)
                }
                val devices = fetchDevices()
                var rows = fetchTransfers()
                var changed = false
                for (row in rows.inbox) {
                    val saved = File(journal, row.transferId)
                    if (!saved.isFile) continue
                    if (row.state == "ready" && saved.bufferedReader().use { it.readLine() } == row.sha256) {
                        ack(row.transferId)
                        changed = true
                    }
                }
                if (changed) rows = fetchTransfers()
                onRefresh(devices, rows)
            } catch (e: CancellationException) {
                throw e
            } catch (e: QiAirdropHttpException) {
                // 注册 / 设备列表 / 传送列表 404：多半是中转已不支持隔空传送，复查能力而不是当业务或网络错误
                if (e.status == 404) {
                    val supported = try {
                        probeCapabilities()
                    } catch (c: CancellationException) {
                        throw c
                    } catch (p: Exception) {
                        onError(p)
                        return
                    }
                    onError(if (supported) e else QiAirdropUpgradeRequired())
                } else {
                    onError(e)
                }
            } catch (e: Exception) {
                onError(e)
            }
        }
        events.onSubscription { refresh(true) }.collect { refresh(it.type == "connected") }
    }
}
