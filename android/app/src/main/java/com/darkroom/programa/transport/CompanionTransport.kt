package com.darkroom.programa.transport

import com.darkroom.programa.wire.LiveTerminalFrame
import com.darkroom.programa.wire.MobileChatFailure
import com.darkroom.programa.wire.MobileChatPush
import com.darkroom.programa.wire.MobileChatRequest
import com.darkroom.programa.wire.MobileChatResponse
import com.darkroom.programa.wire.MobileChatWire
import kotlinx.coroutines.flow.Flow
import kotlinx.serialization.Serializable
import java.io.EOFException
import java.io.InputStream
import java.io.OutputStream
import java.nio.charset.StandardCharsets

@Serializable
data class PairedMac(
    val ticket: String,
    val name: String
)

sealed class CompanionIssue(message: String? = null, cause: Throwable? = null) : Exception(message, cause) {
    data object MalformedCode : CompanionIssue("Malformed pairing code")
    data object PairingRefused : CompanionIssue("Pairing refused")
    data object Credential : CompanionIssue("Credential storage error")
    data object Unreachable : CompanionIssue("Host unreachable")
    data object UnexpectedReply : CompanionIssue("Unexpected reply")
    data class Refused(val failure: MobileChatFailure) : CompanionIssue("Host refused: $failure")

    val label: String
        get() = when (this) {
            MalformedCode -> "Scan or paste the full pairing code from your Mac."
            PairingRefused -> "The Mac refused this pairing code. Generate a new code and try again."
            Credential -> "Programa could not access its credentials. Unlock your device and try again."
            Unreachable -> "Could not reach your Mac. Check that it is awake and Programa is running."
            UnexpectedReply -> "Programa received an unexpected reply. Check that both apps are up to date."
            is Refused -> when (failure) {
                MobileChatFailure.UNAUTHORIZED -> "This device no longer has access. Pair it again on your Mac."
                MobileChatFailure.INVALID_REQUEST -> "The Mac could not accept this request."
                MobileChatFailure.NOT_FOUND -> "This job or repository is unavailable on your Mac."
                MobileChatFailure.BUSY -> "The Mac is busy. Try again in a moment."
                MobileChatFailure.UNAVAILABLE -> "Programa is unavailable on your Mac."
                MobileChatFailure.STORAGE -> "The Mac could not read or save this job."
            }
        }

    companion object {
        fun from(error: Throwable): CompanionIssue =
            (error as? CompanionIssue) ?: Unreachable
    }
}

interface CompanionTransport {
    suspend fun savedMac(): PairedMac?
    suspend fun pair(code: String, deviceName: String): PairedMac
    suspend fun forget()
    suspend fun request(request: MobileChatRequest, mac: PairedMac): MobileChatResponse
    fun pushes(epoch: String?, after: Long?, mac: PairedMac): Flow<MobileChatPush>
    fun liveTerminal(workspaceID: String, surfaceID: String?, mac: PairedMac): Flow<LiveTerminalFrame>
    suspend fun disconnect()
}

object StreamFramer {
    fun encodeRequest(request: MobileChatRequest): ByteArray {
        val bytes = MobileChatWire.json
            .encodeToString(MobileChatRequest.serializer(), request)
            .toByteArray(StandardCharsets.UTF_8)
        if (bytes.size > MobileChatWire.MAXIMUM_REQUEST_BYTES) {
            throw CompanionIssue.Refused(MobileChatFailure.INVALID_REQUEST)
        }
        return bytes
    }

    fun decodeResponse(bytes: ByteArray): MobileChatResponse {
        if (bytes.size > MobileChatWire.MAXIMUM_RESPONSE_BYTES) {
            throw CompanionIssue.UnexpectedReply
        }
        return try {
            MobileChatWire.json.decodeFromString(
                MobileChatResponse.serializer(),
                bytes.toString(StandardCharsets.UTF_8)
            )
        } catch (_: Exception) {
            throw CompanionIssue.UnexpectedReply
        }
    }

    fun decodePush(bytes: ByteArray): MobileChatPush = try {
        MobileChatWire.json.decodeFromString(
            MobileChatPush.serializer(),
            bytes.toString(StandardCharsets.UTF_8)
        )
    } catch (_: Exception) {
        throw CompanionIssue.UnexpectedReply
    }

    fun decodeLiveTerminalFrame(bytes: ByteArray): LiveTerminalFrame = try {
        MobileChatWire.json.decodeFromString(
            LiveTerminalFrame.serializer(),
            bytes.toString(StandardCharsets.UTF_8)
        )
    } catch (_: Exception) {
        throw CompanionIssue.UnexpectedReply
    }

    fun writeFrame(output: OutputStream, body: ByteArray) {
        require(body.isNotEmpty() && body.size <= MobileChatWire.MAXIMUM_FRAME_BYTES) {
            "Frame body size ${body.size} outside 1..${MobileChatWire.MAXIMUM_FRAME_BYTES}"
        }
        output.write(MobileChatWire.frame(body))
        output.flush()
    }

    /**
     * Reads one 4-byte big-endian length-prefixed frame.
     * Returns null on a clean EOF before any header bytes are read.
     */
    fun readFrame(
        input: InputStream,
        maxBytes: Int = MobileChatWire.MAXIMUM_FRAME_BYTES
    ): ByteArray? {
        val first = input.read()
        if (first == -1) return null
        val header = ByteArray(4)
        header[0] = first.toByte()
        readFully(input, header, 1, 3)

        val length = MobileChatWire.frameLength(header)
        if (length <= 0 || length > maxBytes) {
            throw CompanionIssue.UnexpectedReply
        }
        val body = ByteArray(length)
        readFully(input, body, 0, length)
        return body
    }

    private fun readFully(input: InputStream, buffer: ByteArray, offset: Int, count: Int) {
        var read = 0
        while (read < count) {
            val n = input.read(buffer, offset + read, count - read)
            if (n < 0) throw EOFException("Unexpected end of stream after $read/$count bytes")
            read += n
        }
    }
}
