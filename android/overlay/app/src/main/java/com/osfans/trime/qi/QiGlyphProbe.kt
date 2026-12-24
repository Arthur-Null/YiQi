package com.osfans.trime.qi

import android.graphics.Paint
import android.graphics.Typeface
import android.os.Build
import com.osfans.trime.core.data.DataManager
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.asCoroutineDispatcher
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.yield
import timber.log.Timber
import java.io.File
import java.io.RandomAccessFile
import java.security.MessageDigest
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean

/**
 * F21：本机字形探测（方案 C 端侧兜底）。
 *
 * 用与候选栏相同 Typeface 的 Paint，逐个单字调用 [Paint.hasGlyph]，写出
 * `<user_data_dir>/qi_local/qi_missing_glyphs.{txt,ver}`，由 qi_glyph_filter.lua 在分页前
 * 滤掉会显示成方框的候选。先扫主清单（约 421 字）写 stage=primary，再低优先级分批扫补充清单
 * （约 2 万字）升级为 stage=full。缓存与本机系统版本、清单指纹都对得上时直接跳过。
 */
object QiGlyphProbe {
    private const val PRIMARY = "qi_probe_chars.txt"
    private const val AUX = "qi_probe_chars_aux.txt"
    private const val OUT = "qi_missing_glyphs"
    private const val BATCH = 512
    private const val SHA_PREFIX = "# sha256:"

    // 独立的低优先级后台线程，不占 IO 线程池，也不与按键处理抢 CPU
    private val scope = CoroutineScope(
        SupervisorJob() +
            Executors.newSingleThreadExecutor { r ->
                Thread(r, "qi-glyph-probe").apply {
                    isDaemon = true
                    priority = Thread.MIN_PRIORITY
                }
            }.asCoroutineDispatcher(),
    )
    private val running = AtomicBoolean(false)

    /** IME 初始化（Rime 就绪、主题载入）后调用；正在扫或缓存命中时几乎零开销。 */
    fun start(typeface: Typeface) {
        if (!running.compareAndSet(false, true)) return
        scope.launch {
            try {
                run(typeface)
            } catch (e: Exception) {
                Timber.w(e, "glyph probe failed")
            } finally {
                running.set(false)
            }
        }
    }

    private suspend fun run(typeface: Typeface) {
        val shared = DataManager.sharedDataDir
        val user = DataManager.userDataDir
        // 目录尚不可用时安全延后：下次 IME 初始化再试，不报错、不动已有缓存
        if (!shared.isDirectory || !user.isDirectory) return
        val primary = Manifest.load(File(shared, PRIMARY)) ?: return
        val aux = Manifest.load(File(shared, AUX))
        val local = File(user, "qi_local")
        val os = osVersion()
        val fullManifest = aux?.let { primary.sha + "+" + it.sha }
        val current = Header.read(local)

        if (fullManifest != null) {
            if (current?.matches("full", fullManifest, os) == true) return
        } else if (current?.covers(primary.sha, os) == true) {
            return
        }

        val paint = Paint().apply { this.typeface = typeface }
        val primaryMissing = missing(primary.chars, paint)
        if (current?.covers(primary.sha, os) != true) {
            commit(local, "primary", primary.sha, os, primaryMissing)
        }
        if (aux == null || fullManifest == null) return
        val all = LinkedHashSet(primaryMissing)
        all.addAll(missing(aux.chars, paint))
        commit(local, "full", fullManifest, os, all.toList())
    }

    /** 只把单个码位交给 hasGlyph；分批让出线程，不与输入抢 CPU。 */
    private suspend fun missing(chars: List<String>, paint: Paint): List<String> {
        val out = ArrayList<String>()
        chars.forEachIndexed { i, ch ->
            if (!paint.hasGlyph(ch)) out.add(ch)
            if ((i + 1) % BATCH == 0) {
                currentCoroutineContext().ensureActive()
                yield()
            }
        }
        return out
    }

    /** 系统版本 + 构建号：系统更新可能增删字体，变了就重扫。不含空格，作为头行字段。 */
    private fun osVersion(): String {
        fun safe(s: String?) = s.orEmpty().filter { it.isLetterOrDigit() || it == '.' || it == '-' || it == '_' }
        return "android${safe(Build.VERSION.RELEASE)}-sdk${Build.VERSION.SDK_INT}-${safe(Build.ID)}-${safe(Build.VERSION.INCREMENTAL)}"
    }

    private class Manifest(val sha: String, val chars: List<String>) {
        companion object {
            /** 第 1 行 `# sha256:<hex>`，其后每行一个字；缺失或读不出时返回 null（安全跳过）。 */
            fun load(file: File): Manifest? {
                if (!file.isFile) return null
                val bytes = runCatching { file.readBytes() }.getOrNull() ?: return null
                val lines = String(bytes, Charsets.UTF_8).split('\n').map { it.removeSuffix("\r") }.toMutableList()
                var sha = ""
                if (lines.firstOrNull()?.startsWith(SHA_PREFIX) == true) {
                    sha = lines.removeAt(0).removePrefix(SHA_PREFIX).trim().lowercase()
                }
                if (!Regex("^[0-9a-f]{64}$").matches(sha)) {
                    sha = MessageDigest.getInstance("SHA-256").digest(bytes).joinToString("") { "%02x".format(it) }
                }
                // 与 qi_glyph_filter.lua 一致：每行恰好一个码位才参与探测
                val chars = lines.filter { it.isNotEmpty() && it.codePointCount(0, it.length) == 1 }
                return Manifest(sha, chars)
            }
        }
    }

    private class Header(val fields: Map<String, String>) {
        fun matches(stage: String, manifest: String, os: String) =
            fields["stage"] == stage && fields["manifest"] == manifest && fields["os"] == os

        /** 已有本机、本份主清单的结果（primary，或以它为前缀的 full）。 */
        fun covers(primary: String, os: String): Boolean {
            if (fields["os"] != os) return false
            val m = fields["manifest"] ?: return false
            return when (fields["stage"]) {
                "primary" -> m == primary
                "full" -> m.startsWith("$primary+")
                else -> false
            }
        }

        companion object {
            fun parse(line: String): Header? {
                val parts = line.split(' ').filter { it.isNotEmpty() }
                if (parts.size < 3 || parts[0] != "#" || parts[1] != "v1") return null
                val f = HashMap<String, String>()
                for (p in parts.drop(2)) {
                    val eq = p.indexOf('=')
                    if (eq > 0) f[p.substring(0, eq)] = p.substring(eq + 1)
                }
                return Header(f)
            }

            fun read(local: File): Header? {
                val ver = File(local, "$OUT.ver")
                if (!ver.isFile) return null
                val line = runCatching { ver.readText().lineSequence().firstOrNull() }.getOrNull() ?: return null
                return parse(line.removeSuffix("\r"))
            }
        }
    }

    /** 先原子写 .txt 就位，再原子写 .ver；加锁且绝不把同一份清单的 full 降级回 primary。 */
    private fun commit(local: File, stage: String, manifest: String, os: String, missing: List<String>) {
        if (!local.isDirectory && !local.mkdirs()) return
        RandomAccessFile(File(local, ".qi_glyph_probe.lock"), "rw").use { raf ->
            raf.channel.lock().use {
                Header.read(local)?.let { cur ->
                    if (cur.matches(stage, manifest, os)) return
                    if (stage == "primary" && cur.fields["stage"] == "full" && cur.covers(manifest, os)) return
                }
                val header = "# v1 manifest=$manifest os=$os stage=$stage gen=${System.currentTimeMillis()}"
                val body = if (missing.isEmpty()) "" else missing.joinToString("\n", postfix = "\n")
                if (!atomicWrite(File(local, "$OUT.txt"), "$header\n$body")) return
                atomicWrite(File(local, "$OUT.ver"), "$header\n")
            }
        }
    }

    private fun atomicWrite(dst: File, text: String): Boolean {
        val tmp = File(dst.parentFile, ".${dst.name}.tmp")
        return runCatching {
            tmp.outputStream().use { out ->
                out.write(text.toByteArray(Charsets.UTF_8))
                out.fd.sync()
            }
            if (!tmp.renameTo(dst)) error("rename ${tmp.name} → ${dst.name}")
            true
        }.getOrElse {
            Timber.w(it, "glyph probe write failed")
            tmp.delete()
            false
        }
    }
}
