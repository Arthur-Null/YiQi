package com.osfans.trime.qi

import kotlinx.serialization.json.JsonPrimitive
import java.io.InputStream
import java.io.InputStreamReader
import java.io.Reader

// Only the V1 grammar: flat scalar records or a root containing arrays of records/strings.
// Read one record at a time so even a full mailbox never buffers the response body.
internal class Wire(private val fields: Map<String, Any?>) {
    fun exact(vararg names: String) = require(fields.keys == names.toSet())
    fun string(name: String) = fields.getValue(name) as String
    fun flag(name: String) = fields.getValue(name) as Boolean
    fun number(name: String) = fields.getValue(name) as Long
    fun time(name: String) = fields.getValue(name) as Long?
}

internal fun json(vararg fields: Pair<String, Any>) = fields.joinToString(",", "{", "}") { (key, value) ->
    val literal = when (value) {
        is Number -> JsonPrimitive(value)
        else -> JsonPrimitive(value as String)
    }
    "\"$key\":$literal"
}

private class WireReader(private val reader: Reader, private var budget: Int) {
    private var c = reader.read()
    private fun advance() {
        require(--budget >= 0)
        c = reader.read()
    }

    private fun space() {
        while (c == 32 || c == 9 || c == 10 || c == 13) advance()
    }

    private fun take(char: Char): Boolean {
        space()
        if (c != char.code) return false
        advance()
        return true
    }

    fun finish() {
        space()
        require(c == -1)
    }

    fun string(): String {
        require(take('"'))
        val result = StringBuilder()
        while (c != 34) {
            require(c >= 32 && result.length < 8192)
            if (c == 92) {
                advance()
                when (val escape = c.toChar()) {
                    '"', '\\', '/' -> result.append(escape)
                    'b' -> result.append('\b')
                    'f' -> result.append('\u000c')
                    'r' -> result.append('\r')
                    'n' -> result.append('\n')
                    't' -> result.append('\t')
                    'u' -> {
                        var code = 0
                        repeat(4) {
                            advance()
                            require(c in 0..127)
                            code = code * 16 + c.toChar().digitToInt(16)
                        }
                        result.append(code.toChar())
                    }
                    else -> error("Invalid escape")
                }
            } else result.append(c.toChar())
            advance()
        }
        advance()
        return result.toString().also { it.encodeToByteArray(throwOnInvalidSequence = true) }
    }

    private fun scalar(): Any? {
        space()
        if (c == 34) return string()
        if (c in 48..57) {
            var n = 0L
            do {
                n = n * 10 + c - 48
                require(n < (1L shl 53))
                advance()
            } while (n > 0 && c in 48..57)
            return n
        }
        val word = when (c.toChar()) {
            't' -> "true"
            'f' -> "false"
            'n' -> "null"
            else -> error("Invalid JSON scalar")
        }
        for (letter in word) {
            require(c == letter.code)
            advance()
        }
        return if (word == "null") null else word == "true"
    }

    fun record(): Wire {
        val fields = mutableMapOf<String, Any?>()
        require(take('{'))
        do {
            val key = string()
            require(fields.size < 16 && key !in fields && take(':'))
            fields[key] = scalar()
        } while (take(','))
        require(take('}'))
        return Wire(fields)
    }

    fun arrays(names: Set<String>, max: Int, consume: (String, WireReader) -> Unit) {
        val missing = names.toMutableSet()
        var remaining = max
        require(take('{'))
        do {
            val key = string()
            require(missing.remove(key) && take(':') && take('['))
            if (!take(']')) {
                do {
                    require(remaining-- > 0)
                    consume(key, this)
                } while (take(','))
                require(take(']'))
            }
        } while (take(','))
        require(missing.isEmpty() && take('}'))
        finish()
    }
}

private fun InputStream.wire(limit: Int) = WireReader(InputStreamReader(this, Charsets.UTF_8.newDecoder()).buffered(), limit)
internal fun readWire(input: InputStream) = input.wire(16384).run { record().also { finish() } }

internal fun capabilities(input: InputStream): Boolean {
    var found = false
    input.wire(16384).arrays(setOf("capabilities"), 1024) { _, reader ->
        if (reader.string() == "airdrop-v1") found = true
    }
    return found
}

internal fun readLists(input: InputStream, names: Set<String>, max: Int, consume: (String, Wire) -> Unit) {
    input.wire(max * 16384).arrays(names, max) { name, reader -> consume(name, reader.record()) }
}
