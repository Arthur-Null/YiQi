package com.osfans.trime.qi

import okio.ByteString.Companion.decodeBase64
import okio.ByteString.Companion.decodeHex
import okio.ByteString.Companion.toByteString
import java.io.ByteArrayOutputStream
import java.io.DataInputStream
import java.io.DataOutputStream
import java.io.InputStream
import java.io.OutputStream
import java.security.MessageDigest
import java.security.SecureRandom
import javax.crypto.Cipher
import javax.crypto.Mac
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

internal const val CHUNK = 524288
internal const val BATCH = 4194304
internal const val TAG = 16
internal const val PROFILE = "qi-device-profile-v1"
internal const val ENVELOPE = "qi-file-envelope-v1"

private val random = SecureRandom()
internal fun randomBytes(length: Int) = ByteArray(length).also(random::nextBytes)
internal fun randomId() = randomBytes(16).toByteString().hex()
internal fun ByteArray.b64() = toByteString().base64()
internal fun String.binary(): ByteArray {
    require(length <= 8192)
    val bytes = requireNotNull(decodeBase64())
    require(bytes.base64() == this)
    return bytes.toByteArray()
}

internal fun chunks(size: Long): Int {
    require(size in 0..QiAirdropClient.MAX_FILE_BYTES)
    return maxOf(1, (size.toInt() + CHUNK - 1) / CHUNK)
}

private fun binaryData(write: DataOutputStream.() -> Unit): ByteArray =
    ByteArrayOutputStream().apply { DataOutputStream(this).write() }.toByteArray()

private fun DataOutputStream.label(text: String) {
    val bytes = text.toByteArray()
    require(bytes.size <= 255)
    writeByte(bytes.size)
    write(bytes)
}

internal fun profileAAD(id: String) = binaryData {
    label(PROFILE)
    label(validDevice(id))
}

internal data class Route(val id: String, val from: String, val to: String) {
    init {
        validTransfer(id)
        require(validDevice(from) != validDevice(to))
    }

    fun aad(label: String) = binaryData {
        label(label)
        write(id.decodeHex().toByteArray())
        label(from)
        label(to)
    }
}

internal fun crypt(mode: Int, key: ByteArray, nonce: ByteArray, aad: ByteArray, input: ByteArray): ByteArray {
    require(key.size == 32 && nonce.size == 12)
    return Cipher.getInstance("AES/GCM/NoPadding").run {
        init(mode, SecretKeySpec(key, "AES"), GCMParameterSpec(128, nonce))
        updateAAD(aad)
        doFinal(input)
    }
}

internal class QiAirdropCrypto(group: ByteArray) {
    private fun derive(group: ByteArray, label: String) = Mac.getInstance("HmacSHA256").run {
        require(group.size == 32)
        init(SecretKeySpec(group, "HmacSHA256"))
        doFinal(label.toByteArray())
    }

    val profileKey = derive(group, PROFILE)
    val envelopeKey = derive(group, ENVELOPE)

    private fun seal(key: ByteArray, aad: ByteArray, json: String): String {
        val nonce = randomBytes(12)
        return (nonce + crypt(Cipher.ENCRYPT_MODE, key, nonce, aad, json.toByteArray())).b64()
            .also { require(it.length <= 8192) }
    }

    private fun open(key: ByteArray, aad: ByteArray, cipher: String): Wire {
        val raw = cipher.binary()
        require(raw.size >= 28)
        val plain = crypt(Cipher.DECRYPT_MODE, key, raw.copyOf(12), aad, raw.copyOfRange(12, raw.size))
        return readWire(plain.inputStream())
    }

    fun sealProfile(id: String, profile: QiAirdropProfile) = seal(profileKey, profileAAD(id), profile.json())
    fun openProfile(id: String, cipher: String) = open(profileKey, profileAAD(id), cipher).profile()
    fun sealEnvelope(route: Route, envelope: Envelope) = seal(envelopeKey, route.aad(ENVELOPE), envelope.json())
    fun openEnvelope(route: Route, cipher: String, size: Long) =
        open(envelopeKey, route.aad(ENVELOPE), cipher).envelope().also { require(it.size == size) }
}

internal class Blocks(route: Route, private val envelope: Envelope) {
    private val prefix = route.aad("qi-file-chunk-v1")
    private val size = envelope.size
    val count = chunks(size)

    fun length(index: Int): Int {
        require(index in 0 until count)
        return minOf(CHUNK, size.toInt() - index * CHUNK)
    }

    fun nonce(index: Int) = binaryData {
        write(envelope.noncePrefix)
        writeInt(index)
    }

    fun aad(index: Int) = binaryData {
        write(prefix)
        writeLong(size)
        writeInt(CHUNK)
        writeInt(count)
        writeInt(index)
        writeInt(length(index))
        writeByte(if (index == count - 1) 1 else 0)
    }

    fun encrypt(index: Int, plain: ByteArray): ByteArray {
        require(plain.size == length(index))
        return crypt(Cipher.ENCRYPT_MODE, envelope.fileKey, nonce(index), aad(index), plain)
    }

    // Exclusive end. The request limit includes each authentication tag.
    fun batchEnd(start: Int): Int {
        require(start in 0 until count)
        var end = start
        var bytes = 0
        while (end < count && end - start < 8) {
            bytes += length(end) + TAG
            if (bytes > BATCH) break
            end++
        }
        return end
    }

    fun decrypt(input: InputStream, output: OutputStream, progress: (Long) -> Unit) {
        val stream = DataInputStream(input)
        val digest = MessageDigest.getInstance("SHA-256")
        var total = 0L
        repeat(count) { index ->
            val block = ByteArray(length(index) + TAG).also { stream.readFully(it) }
            val plain = crypt(Cipher.DECRYPT_MODE, envelope.fileKey, nonce(index), aad(index), block)
            require(plain.size == length(index))
            digest.update(plain)
            output.write(plain)
            total += plain.size
            progress(total)
        }
        require(total == size && stream.read() == -1 && digest.digest().toByteString().hex() == envelope.sha256)
    }
}
