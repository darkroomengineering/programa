package com.darkroom.programa.transport

import com.darkroom.programa.store.KeystoreStorage
import com.darkroom.programa.wire.LiveTerminalFrame
import com.darkroom.programa.wire.MobileChatPairingCode
import com.darkroom.programa.wire.MobileChatPush
import com.darkroom.programa.wire.MobileChatRequest
import com.darkroom.programa.wire.MobileChatResponse
import com.darkroom.programa.wire.MobileChatWire
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.flow
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withTimeout
import java.net.URI
import java.net.URLDecoder
import java.nio.charset.StandardCharsets

/**
 * Low-level QUIC/Iroh transport seam mirroring iOS `IrohLib` (`Endpoint`, `Connection`, `BiStream`).
 *
 * When linking the native `computer.iroh:iroh-android` UniFFI AAR, implement [IrohBackend]
 * using `Endpoint.bind(options)` with `MobileChatWire.alpnBytes` and pass it to [IrohCompanionClient].
 */
interface IrohBackend {
    suspend fun bind(secretKey: ByteArray, alpns: List<ByteArray>): IrohEndpoint
}

interface IrohEndpoint {
    suspend fun connect(ticket: String, alpn: ByteArray): IrohConnection
    suspend fun close()
}

interface IrohConnection {
    suspend fun openBi(): IrohBiStream
    suspend fun close()
}

interface IrohBiStream {
    suspend fun writeAll(data: ByteArray)
    suspend fun finish()
    suspend fun readToEnd(sizeLimit: Int): ByteArray
    suspend fun readExact(size: Int): ByteArray
}

/**
 * Default test double backend for JVM unit tests.
 * Production builds pass [IrohNativeBackend] from `MainActivity`.
 */
class IrohStubBackend : IrohBackend {
    override suspend fun bind(secretKey: ByteArray, alpns: List<ByteArray>): IrohEndpoint {
        throw CompanionIssue.Unreachable
    }
}

class IrohCompanionClient(
    private val keystore: KeystoreStorage,
    private val backend: IrohBackend = IrohStubBackend()
) : CompanionTransport {

    private data class PooledRpc(val ticket: String, val connection: IrohConnection)

    private val mutex = Mutex()
    private var endpoint: IrohEndpoint? = null
    private var pooledRpc: PooledRpc? = null

    override suspend fun savedMac(): PairedMac? {
        val bytes = keystore.getBytes(KEY_PAIRED_MAC) ?: return null
        return try {
            MobileChatWire.json.decodeFromString(
                PairedMac.serializer(),
                bytes.toString(StandardCharsets.UTF_8)
            )
        } catch (_: Exception) {
            throw CompanionIssue.Credential
        }
    }

    override suspend fun pair(code: String, deviceName: String): PairedMac {
        val normalized = normalizePairingCode(code)
        val parsed = MobileChatPairingCode.parse(normalized) ?: throw CompanionIssue.MalformedCode
        val mac = PairedMac(ticket = parsed.ticket, name = parsed.macName)
        val response = exchangeWithRetry(
            MobileChatRequest.Pair(code = parsed.token, deviceName = deviceName),
            mac
        )
        if (response !is MobileChatResponse.Paired) {
            throw CompanionIssue.PairingRefused
        }
        val encoded = MobileChatWire.json
            .encodeToString(PairedMac.serializer(), mac)
            .toByteArray(StandardCharsets.UTF_8)
        keystore.setBytes(KEY_PAIRED_MAC, encoded)
        return mac
    }

    override suspend fun forget() {
        keystore.remove(KEY_PAIRED_MAC)
        keystore.remove(KEY_IROH_IDENTITY)
        disconnect()
    }

    override suspend fun request(request: MobileChatRequest, mac: PairedMac): MobileChatResponse {
        val response = exchangeWithRetry(request, mac)
        if (response is MobileChatResponse.Failure) {
            throw CompanionIssue.Refused(response.failure)
        }
        return response
    }

    override fun pushes(epoch: String?, after: Long?, mac: PairedMac): Flow<MobileChatPush> = flow {
        val requestBytes = StreamFramer.encodeRequest(
            MobileChatRequest.Subscribe(epoch = epoch, after = after)
        )
        val connection = connect(mac)
        try {
            val stream = withTimeout(STREAM_OPEN_TIMEOUT_MS) {
                val bi = connection.openBi()
                bi.writeAll(requestBytes)
                bi.finish()
                bi
            }
            while (true) {
                val body = withTimeout(PUSH_READ_TIMEOUT_MS) {
                    val header = stream.readExact(4)
                    val length = MobileChatWire.frameLength(header)
                    if (length <= 0 || length > MobileChatWire.MAXIMUM_FRAME_BYTES) {
                        throw CompanionIssue.UnexpectedReply
                    }
                    stream.readExact(length)
                }
                emit(StreamFramer.decodePush(body))
            }
        } finally {
            runCatching { connection.close() }
        }
    }

    override fun liveTerminal(
        workspaceID: String,
        surfaceID: String?,
        mac: PairedMac
    ): Flow<LiveTerminalFrame> = flow {
        val requestBytes = StreamFramer.encodeRequest(
            MobileChatRequest.LiveTerminal(workspaceID = workspaceID, surfaceID = surfaceID)
        )
        val connection = connect(mac)
        try {
            val stream = withTimeout(STREAM_OPEN_TIMEOUT_MS) {
                val bi = connection.openBi()
                bi.writeAll(requestBytes)
                bi.finish()
                bi
            }
            while (true) {
                val body = withTimeout(PUSH_READ_TIMEOUT_MS) {
                    val header = stream.readExact(4)
                    val length = MobileChatWire.frameLength(header)
                    if (length <= 0 || length > MobileChatWire.MAXIMUM_FRAME_BYTES) {
                        throw CompanionIssue.UnexpectedReply
                    }
                    stream.readExact(length)
                }
                val frame = StreamFramer.decodeLiveTerminalFrame(body)
                emit(frame)
                if (frame is LiveTerminalFrame.End) return@flow
            }
        } finally {
            runCatching { connection.close() }
        }
    }

    override suspend fun disconnect() {
        val toCloseConn: IrohConnection?
        val toCloseEndpoint: IrohEndpoint?
        mutex.withLock {
            toCloseConn = pooledRpc?.connection
            pooledRpc = null
            toCloseEndpoint = endpoint
            endpoint = null
        }
        runCatching { toCloseConn?.close() }
        runCatching { toCloseEndpoint?.close() }
    }

    private suspend fun exchangeWithRetry(
        request: MobileChatRequest,
        mac: PairedMac
    ): MobileChatResponse {
        return try {
            exchange(request, mac)
        } catch (e: CompanionIssue.Unreachable) {
            delay(RETRY_DELAY_MS)
            exchange(request, mac)
        }
    }

    private suspend fun exchange(
        request: MobileChatRequest,
        mac: PairedMac
    ): MobileChatResponse {
        val payload = StreamFramer.encodeRequest(request)

        for (attempt in 0 until 2) {
            val (connection, reused) = rpcConnection(mac)
            try {
                val responseBytes = try {
                    withTimeout(RPC_TIMEOUT_MS) {
                        val stream = connection.openBi()
                        stream.writeAll(payload)
                        stream.finish()
                        stream.readToEnd(MobileChatWire.MAXIMUM_RESPONSE_BYTES)
                    }
                } catch (e: CancellationException) {
                    runCatching { connection.close() }
                    throw e
                } catch (e: CompanionIssue) {
                    throw e
                } catch (_: Exception) {
                    throw CompanionIssue.Unreachable
                }
                return StreamFramer.decodeResponse(responseBytes)
            } catch (e: Exception) {
                closePooledRpc()
                if (reused && attempt == 0 && e !is CancellationException) {
                    continue
                }
                throw e
            }
        }
        throw CompanionIssue.Unreachable
    }

    private suspend fun rpcConnection(mac: PairedMac): Pair<IrohConnection, Boolean> {
        mutex.withLock {
            val existing = pooledRpc
            if (existing != null && existing.ticket == mac.ticket) {
                return existing.connection to true
            }
        }
        closePooledRpc()
        val fresh = connect(mac)
        mutex.withLock {
            pooledRpc = PooledRpc(mac.ticket, fresh)
        }
        return fresh to false
    }

    private suspend fun closePooledRpc() {
        val stale = mutex.withLock {
            val current = pooledRpc?.connection
            pooledRpc = null
            current
        }
        runCatching { stale?.close() }
    }

    private suspend fun connect(mac: PairedMac): IrohConnection {
        val bound = boundEndpoint()
        return try {
            withTimeout(CONNECT_TIMEOUT_MS) {
                bound.connect(mac.ticket, MobileChatWire.alpnBytes)
            }
        } catch (e: CancellationException) {
            throw e
        } catch (e: CompanionIssue) {
            throw e
        } catch (_: Exception) {
            throw CompanionIssue.Unreachable
        }
    }

    private suspend fun boundEndpoint(): IrohEndpoint = mutex.withLock {
        endpoint?.let { return it }
        val secret = keystore.getOrCreateIdentity()
        val created = try {
            backend.bind(secret, listOf(MobileChatWire.alpnBytes))
        } catch (e: CancellationException) {
            throw e
        } catch (e: CompanionIssue) {
            throw e
        } catch (_: Exception) {
            throw CompanionIssue.Unreachable
        }
        endpoint = created
        created
    }

    companion object {
        const val KEY_PAIRED_MAC = "paired-mac"
        const val KEY_IROH_IDENTITY = "iroh-identity"

        private const val CONNECT_TIMEOUT_MS = 20_000L
        private const val RPC_TIMEOUT_MS = 15_000L
        private const val STREAM_OPEN_TIMEOUT_MS = 15_000L
        private const val PUSH_READ_TIMEOUT_MS = 25_000L
        private const val RETRY_DELAY_MS = 400L

        /**
         * Normalizes `programa://pair?code=...` and `programa://pair?...` deep links into
         * canonical `programa-pair://pair?...` pairing URLs (matching iOS `CompanionClient.normalizePairingCode`).
         */
        fun normalizePairingCode(text: String): String {
            val trimmed = text.trim()
            val uri = try {
                URI(trimmed)
            } catch (_: Exception) {
                return trimmed
            }
            if (!uri.scheme.equals("programa", ignoreCase = true) ||
                !uri.host.equals("pair", ignoreCase = true)
            ) {
                return trimmed
            }
            val rawQuery = uri.rawQuery
            if (rawQuery != null) {
                val pairs = rawQuery.split('&')
                if (pairs.size == 1) {
                    val eq = pairs[0].indexOf('=')
                    if (eq > 0) {
                        val key = decodeQueryComponent(pairs[0].substring(0, eq))
                        val value = decodeQueryComponent(pairs[0].substring(eq + 1))?.trim()
                        if (key == "code" && !value.isNullOrEmpty()) {
                            return value
                        }
                    }
                }
            }
            val userInfoPart = uri.rawUserInfo?.let { "$it@" }.orEmpty()
            val portPart = if (uri.port != -1) ":${uri.port}" else ""
            val rawPath = uri.rawPath.orEmpty()
            val queryPart = rawQuery?.let { "?$it" }.orEmpty()
            val fragmentPart = uri.rawFragment?.let { "#$it" }.orEmpty()
            return "programa-pair://${userInfoPart}pair${portPart}${rawPath}${queryPart}${fragmentPart}"
        }

        private fun decodeQueryComponent(component: String): String? = try {
            URLDecoder.decode(component.replace("+", "%2B"), StandardCharsets.UTF_8.name())
        } catch (_: Exception) {
            null
        }
    }
}
