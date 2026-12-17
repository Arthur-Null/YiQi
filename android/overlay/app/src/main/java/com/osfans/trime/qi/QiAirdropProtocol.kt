package com.osfans.trime.qi

private val devicePattern = Regex("[A-Za-z0-9_-]{1,64}")
private val transferPattern = Regex("[0-9a-f]{32}")
private val mimePattern = Regex("[A-Za-z0-9!#$%&'*+.^_\u0060|~-]+/[A-Za-z0-9!#$%&'*+.^_\u0060|~-]+")
private val reserved = Regex("(?i)(con|prn|aux|nul|com[1-9¹²³]|lpt[1-9¹²³])")
private val unsafe = Regex("""[\p{Cc}\u061c\u200e\u200f\u202a-\u202e\u2066-\u2069<>:"|?*]""")

internal fun validDevice(id: String) = id.also { require(devicePattern.matches(it)) }
internal fun validTransfer(id: String) = id.also { require(transferPattern.matches(it)) }
internal fun validMime(mime: String) = mime.length <= 255 && mimePattern.matches(mime)
private fun String.utf8Length() = encodeToByteArray(throwOnInvalidSequence = true).size

fun sanitizeFileName(name: String, transferId: String = randomId()): String {
    val leaf = name.substringAfterLast('/').substringAfterLast('\\').replace(unsafe, "_")
    val bytes = leaf.toByteArray()
    var end = minOf(220, bytes.size)
    while (end > 0 && end < bytes.size && bytes[end].toInt() and 0xc0 == 0x80) end--
    val safe = bytes.decodeToString(0, end).trimEnd(' ', '.')
    return if (safe.isBlank() || reserved.matches(safe.substringBefore('.').trimEnd())) {
        "YiQi-" + validTransfer(transferId)
    } else safe
}

data class QiAirdropProfile(
    val name: String,
    val platform: String = "android",
    val formFactor: String = "mobile",
    val updatedAt: Long = System.currentTimeMillis(),
) {
    init {
        require(name == name.trim() && name.utf8Length() in 1..128 && name.none(Char::isISOControl))
        require(platform in setOf("macos", "windows", "linux", "ios", "android"))
        require(formFactor in setOf("desktop", "mobile", "tablet"))
        require(updatedAt in 0 until (1L shl 53))
    }

    internal fun json() = json("name" to name, "platform" to platform, "formFactor" to formFactor, "updatedAt" to updatedAt)
}

internal fun Wire.profile(): QiAirdropProfile {
    exact("name", "platform", "formFactor", "updatedAt")
    return QiAirdropProfile(string("name"), string("platform"), string("formFactor"), number("updatedAt"))
}

// A null profile represents an unauthenticated or malformed row. Never offer it as a target.
class QiAirdropDevice(
    val deviceId: String,
    val profile: QiAirdropProfile?,
    val online: Boolean,
    val lastSeenAt: Long,
)

internal fun Wire.device(crypto: QiAirdropCrypto): QiAirdropDevice {
    exact("deviceId", "profileCipher", "online", "lastSeenAt")
    val id = validDevice(string("deviceId"))
    val profile = try {
        crypto.openProfile(id, string("profileCipher"))
    } catch (_: Exception) {
        null
    }
    return QiAirdropDevice(id, profile, flag("online"), number("lastSeenAt"))
}

internal class Envelope(
    val fileName: String,
    val mimeType: String,
    val size: Long,
    val sha256: String,
    val noncePrefix: ByteArray = randomBytes(8),
    val fileKey: ByteArray = randomBytes(32),
) {
    init {
        chunks(size)
        require(fileName.utf8Length() in 1..1024 && '/' !in fileName && '\\' !in fileName)
        require(validMime(mimeType) && sha256.matches(Regex("[0-9a-f]{64}")))
        require(noncePrefix.size == 8 && fileKey.size == 32)
    }

    fun json() = json(
        "fileName" to fileName, "mimeType" to mimeType, "plaintextSize" to size,
        "sha256" to sha256, "chunkSize" to CHUNK, "chunkCount" to chunks(size),
        "noncePrefix" to noncePrefix.b64(), "fileKey" to fileKey.b64(),
    )
}

internal fun Wire.envelope(): Envelope {
    exact("fileName", "mimeType", "plaintextSize", "sha256", "chunkSize", "chunkCount", "noncePrefix", "fileKey")
    val size = number("plaintextSize")
    require(number("chunkSize") == CHUNK.toLong() && number("chunkCount") == chunks(size).toLong())
    return Envelope(string("fileName"), string("mimeType"), size, string("sha256"), string("noncePrefix").binary(), string("fileKey").binary())
}

class QiAirdropTransfer internal constructor(
    internal val route: Route,
    val state: String,
    val createdAt: Long,
    val committedAt: Long?,
    val expiresAt: Long,
    val finishedAt: Long?,
    val nextChunk: Int?,
    internal val envelope: Envelope?,
    internal val group: String,
) {
    val transferId get() = route.id
    val fromDeviceId get() = route.from
    val toDeviceId get() = route.to
    val fileName = envelope?.let { sanitizeFileName(it.fileName, transferId) }
    val mimeType get() = envelope?.mimeType
    val plaintextSize get() = envelope?.size
    val sha256 get() = envelope?.sha256
}

class QiAirdropTransfers(val inbox: List<QiAirdropTransfer>, val sent: List<QiAirdropTransfer>)

internal fun Wire.transfer(self: String, incoming: Boolean, crypto: QiAirdropCrypto, group: String): QiAirdropTransfer {
    val route = Route(string("transferId"), string("fromDeviceId"), string("toDeviceId"))
    require(self == if (incoming) route.to else route.from)
    val state = string("state")
    val committed = time("committedAt")
    val finished = time("finishedAt")
    val common = arrayOf("transferId", "fromDeviceId", "toDeviceId", "state", "createdAt", "committedAt", "expiresAt", "finishedAt")
    if (incoming || state in setOf("ready", "received", "rejected")) require(committed != null)
    var next: Int? = null
    var envelope: Envelope? = null
    if (state == "uploading" || state == "ready") {
        exact(*common, "plaintextSize", "chunkCount", "ciphertextSize", "envelopeCipher", "nextChunk")
        require(finished == null && (state == "ready") == (committed != null))
        val size = number("plaintextSize")
        val count = chunks(size).toLong()
        require(number("chunkCount") == count && number("ciphertextSize") == size + TAG * count)
        val cursor = number("nextChunk")
        require(cursor <= count && (state != "ready" || cursor == count))
        next = cursor.toInt()
        envelope = crypto.openEnvelope(route, string("envelopeCipher"), size)
    } else {
        exact(*common)
        require(state in setOf("received", "cancelled", "rejected", "expired") && finished != null)
    }
    return QiAirdropTransfer(route, state, number("createdAt"), committed, number("expiresAt"), finished, next, envelope, group)
}
