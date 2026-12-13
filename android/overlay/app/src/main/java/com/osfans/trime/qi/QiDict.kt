package com.osfans.trime.qi

import android.os.SystemClock
import com.osfans.trime.core.data.DataManager
import com.osfans.trime.daemon.RimeDaemon
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withTimeout
import kotlinx.coroutines.withTimeoutOrNull
import java.io.File
import java.security.MessageDigest
import java.util.Properties
import java.util.UUID

object QiDict {
    private const val FILE = "rime_frost.userdb.txt"
    private const val PENDING = "remotePending."
    private const val APPLIED = "remoteApplied."
    private const val LOCAL_INTERVAL = 30 * 60_000L
    private val levelData = Regex("""[0-9]+\.(ldb|sst|log)""")
    private val dir get() = DataManager.userDataDir
    private val idRegex = Regex("^[A-Za-z0-9_-]{1,64}$")
    private val syncLock = Mutex()

    fun valid(id: String) = idRegex.matches(id)

    private fun installation(): String? {
        val yaml = File(dir, "installation.yaml").takeIf { it.isFile }?.readText() ?: return null
        return Regex("(?m)^installation_id:\\s*\"?([A-Za-z0-9_-]+)").find(yaml)?.groupValues?.get(1)
    }

    fun ownSnapshot(): ByteArray? {
        val id = installation() ?: return null
        return File(dir, "sync/$id/$FILE").takeIf { it.isFile && it.length() > 0 }?.readBytes()
    }

    private fun ByteArray.hex() = joinToString("") { "%02x".format(it) }
    private fun hash(bytes: ByteArray) = MessageDigest.getInstance("SHA-256").digest(bytes).hex()

    // Match Go bytes.Split and Swift split(omittingEmptySubsequences: false),
    // including CR bytes and the empty record following a final LF.
    fun fingerprint(text: ByteArray): String {
        val digest = MessageDigest.getInstance("SHA-256")
        var start = 0
        for (i in 0..text.size) {
            if (i < text.size && text[i] != 10.toByte()) continue
            if (start == i || text[start] != 35.toByte()) {
                digest.update(text, start, i - start)
                digest.update(10.toByte())
            }
            start = i + 1
        }
        return digest.digest().hex()
    }

    private fun File.replace(bytes: ByteArray) {
        parentFile!!.mkdirs()
        val tmp = File(parentFile, "$name.tmp")
        tmp.outputStream().use {
            it.write(bytes)
            it.fd.sync()
        }
        check(tmp.renameTo(this))
    }

    private fun localStat(): String? {
        val db = File(dir, "rime_frost.userdb")
        if (db.isFile) return if (db.length() > 0) "${db.length()}:${db.lastModified()}" else null
        // Tables are immutable and WALs append. Reopening LevelDB can rotate
        // CURRENT/MANIFEST, touch diagnostics or create an empty WAL.
        val data = db.listFiles()?.mapNotNull { file ->
            if (!levelData.matches(file.name) || !file.isFile) return@mapNotNull null
            file.length().takeIf { it > 0 }?.let { "${file.name}:$it" }
        } ?: return null
        if (data.isEmpty() && !File(db, "CURRENT").isFile) return null
        return hash(data.sorted().joinToString("\n").toByteArray())
    }

    private data class Keyboard(val visible: Boolean, val idleAfter: Long)
    @Volatile private var keyboard = Keyboard(false, 0)
    @Volatile internal var current: Coordinator? = null
        private set

    fun setKeyboardVisible(visible: Boolean) {
        if (keyboard.visible == visible) return
        keyboard = Keyboard(visible, SystemClock.elapsedRealtime() + 1_500L)
        if (!visible) current?.requestCheck()
    }

    internal fun bind(checkpoint: File, group: String): Coordinator {
        current?.close()
        return Coordinator(checkpoint, group).also { current = it }
    }

    fun store(from: String, text: ByteArray): Boolean {
        val worker = current ?: return false
        if (!valid(from) || text.isEmpty()) return false
        worker.store(from, text)
        return true
    }

    suspend fun sync() {
        current?.requestCheck()
    }

    internal data class Upload(val bytes: ByteArray, val fingerprint: String)

    // One worker per pairing, independent of socket generations. Switching groups
    // retires the worker without interrupting native maintenance already in flight.
    internal class Coordinator(private val checkpoint: File, private val group: String) {
        private val state = Properties()
        private class Arrival(val bytes: ByteArray, val keyboardAtReceipt: Keyboard)
        private val incoming = mutableMapOf<String, Arrival>()
        private val wake = Channel<Unit>(Channel.CONFLATED)
        val uploads = Channel<Unit>(Channel.CONFLATED)
        @Volatile private var closed = false
        private var debounceKeyboard: Keyboard? = null
        private var initialized = false
        private var mergeAfter = 0L
        private var retryAfter = 0L
        private var backoff = 5_000L

        fun close() {
            closed = true
            wake.trySend(Unit)
        }

        fun requestCheck() {
            wake.trySend(Unit)
        }

        fun store(from: String, bytes: ByteArray) {
            require(valid(from) && bytes.isNotEmpty())
            synchronized(incoming) { incoming[from] = Arrival(bytes, keyboard) }
            requestCheck()
        }

        private fun persist() {
            val bytes = java.io.ByteArrayOutputStream()
            state.store(bytes, null)
            checkpoint.replace(bytes.toByteArray())
        }

        private fun reconcile() {
            state.clear()
            if (checkpoint.exists()) checkpoint.inputStream().use { state.load(it) }
            val own = installation()
            val sync = File(dir, "sync")
            val peers = if (sync.exists()) checkNotNull(sync.listFiles()).filter {
                it.name != own && valid(it.name) && File(it, FILE).isFile
            } else emptyList()
            if (state.getProperty("group") != group) {
                // Unbound legacy files cannot prove group membership. The relay
                // replays current peers. Keep the originals outside Rime's tree.
                val archive = File(dir.parentFile, "qi-archive/${UUID.randomUUID()}")
                for (peer in peers) {
                    val target = File(archive, "${peer.name}/$FILE")
                    target.parentFile!!.mkdirs()
                    check(File(peer, FILE).renameTo(target))
                }
                state.clear()
                state.setProperty("group", group)
                state.setProperty("bootstrapCompleted", "false")
                state.setProperty("lastSuccessfulMaintenanceAt", "0")
                state.setProperty("localDirty", "false")
                state.setProperty("localUserDBStat", "")
                state.setProperty("lastUploadedFingerprint", "")
            } else {
                // Recover a crash between the two atomic renames.
                for (peer in peers) record(peer.name, hash(File(peer, FILE).readBytes()))
            }
            persist()
            initialized = true
        }

        private fun record(id: String, fullHash: String): Boolean {
            val key = PENDING + id
            if (state[APPLIED + id] == fullHash) return state.remove(key) != null
            return state.setProperty(key, fullHash) != fullHash
        }

        private fun drain() {
            val batch = synchronized(incoming) { incoming.toMap() }
            for ((id, arrival) in batch) {
                if (id != installation()) {
                    val bytes = arrival.bytes
                    val file = File(dir, "sync/$id/$FILE")
                    val digest = hash(bytes)
                    if (!file.isFile || !file.readBytes().contentEquals(bytes)) file.replace(bytes)
                    if (record(id, digest)) {
                        persist()
                        if (state.containsKey(PENDING + id)) {
                            debounceKeyboard = arrival.keyboardAtReceipt
                            mergeAfter = SystemClock.elapsedRealtime() + 2_000L
                        }
                    }
                }
                synchronized(incoming) { if (incoming[id] === arrival) incoming.remove(id) }
            }
        }

        private fun retry(): Long {
            retryAfter = SystemClock.elapsedRealtime() + backoff
            backoff = (backoff * 2).coerceAtMost(300_000L)
            return retryAfter
        }

        suspend fun run() {
            var deadline = 0L
            while (!closed) {
                if (deadline == Long.MAX_VALUE) wake.receive()
                else withTimeoutOrNull(deadline - SystemClock.elapsedRealtime()) { wake.receive() }
                if (closed) return
                deadline = syncLock.withLock {
                    if (closed) return
                    try {
                        checkWork()
                    } catch (_: Exception) {
                        currentCoroutineContext().ensureActive()
                        // Reload durable state before exposing any partial changes.
                        initialized = false
                        retry()
                    }
                }
            }
        }

        // Never wait for idle or network I/O while holding the engine lock.
        private suspend fun checkWork(): Long {
            if (!initialized) reconcile()
            if (closed || group.isEmpty()) return Long.MAX_VALUE
            drain()
            val stat = localStat()
            if (stat != state["localUserDBStat"] && state["localDirty"] != "true") {
                state["localDirty"] = "true"
                persist()
            }
            val pending = state.stringPropertyNames().filter { it.startsWith(PENDING) }
            val now = SystemClock.elapsedRealtime()
            val last = state.getProperty("lastSuccessfulMaintenanceAt")?.toLongOrNull() ?: 0L
            val elapsed = System.currentTimeMillis() - last
            val dirty = state["localDirty"] == "true"
            val needsMaintenance = state["bootstrapCompleted"] != "true" || pending.isNotEmpty() ||
                (dirty && elapsed >= LOCAL_INTERVAL)
            if (!needsMaintenance) {
                uploads.trySend(Unit)
                return if (dirty) now + LOCAL_INTERVAL - elapsed.coerceAtLeast(0) else Long.MAX_VALUE
            }
            if (stat == null) return now + 60_000L
            val idle = keyboard
            if (idle.visible) return Long.MAX_VALUE
            // A fresh hide replaces the burst timer with the keyboard grace period.
            val debounce = if (pending.isNotEmpty() && idle === debounceKeyboard) mergeAfter else 0L
            val readyAt = maxOf(retryAfter, idle.idleAfter, debounce)
            if (now < readyAt) return readyAt
            for (key in pending) {
                val file = File(dir, "sync/${key.removePrefix(PENDING)}/$FILE")
                if (!file.isFile) return retry()
                // A restored or externally replaced file needs reconciliation.
                if (hash(file.readBytes()) != state[key]) {
                    initialized = false
                    return now
                }
            }
            val success = maybeMerge(idle)
            // Visibility gates entry only. Once native sync succeeds, acknowledge
            // this batch even if the keyboard reopened. New arrivals stay queued
            // in incoming until the next drain under syncLock.
            if (closed) return Long.MAX_VALUE
            if (success == null) return SystemClock.elapsedRealtime() + 60_000L
            if (!success) return retry()
            val after = localStat() ?: return retry()
            val snapshot = ownSnapshot() ?: return retry()
            val fp = fingerprint(snapshot)
            if (closed) return Long.MAX_VALUE
            state["exportedFingerprint"] = fp
            for (key in pending) state[APPLIED + key.removePrefix(PENDING)] = state.remove(key)!!
            state["bootstrapCompleted"] = "true"
            state["lastSuccessfulMaintenanceAt"] = System.currentTimeMillis().toString()
            state["localUserDBStat"] = after
            state["localDirty"] = "false"
            persist()
            backoff = 5_000L
            uploads.trySend(Unit)
            return Long.MAX_VALUE
        }

        // null means deferred before entering maintenance. Only an actual
        // engine failure should impose exponential backoff on the next hide.
        private suspend fun maybeMerge(idle: Keyboard): Boolean? {
            val session = RimeDaemon.createSession("qi-dict")
            try {
                return withTimeout(5 * 60_000L) {
                    session.runOnReady {
                        if (closed || keyboard !== idle || statusCached.isComposing) null
                        else syncUserData()
                    }
                }
            } finally {
                RimeDaemon.destroySession("qi-dict")
            }
        }

        suspend fun export(): Upload? = syncLock.withLock {
            if (closed || !initialized || state["bootstrapCompleted"] != "true" ||
                state.stringPropertyNames().any { it.startsWith(PENDING) }
            ) return null
            if (state["exportedFingerprint"] == state["lastUploadedFingerprint"]) return null
            val bytes = ownSnapshot() ?: return null
            val fp = fingerprint(bytes)
            if (fp != state["exportedFingerprint"] || fp == state["lastUploadedFingerprint"]) return null
            Upload(bytes, fp)
        }

        suspend fun uploaded(fp: String) = syncLock.withLock {
            if (!closed && initialized) {
                val previous = state.setProperty("lastUploadedFingerprint", fp)
                try {
                    persist()
                } catch (e: Exception) {
                    state["lastUploadedFingerprint"] = previous ?: ""
                    throw e
                }
            }
        }
    }
}
