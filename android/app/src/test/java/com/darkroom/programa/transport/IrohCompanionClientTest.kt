package com.darkroom.programa.transport

import com.darkroom.programa.store.InMemoryKeystoreStorage
import com.darkroom.programa.wire.MobileChatPairingCode
import com.darkroom.programa.wire.MobileChatPush
import com.darkroom.programa.wire.MobileChatRequest
import com.darkroom.programa.wire.MobileChatResponse
import com.darkroom.programa.wire.MobileChatSnapshot
import com.darkroom.programa.wire.MobileChatWire
import kotlinx.coroutines.flow.toList
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.nio.charset.StandardCharsets

class IrohCompanionClientTest {

    @Test
    fun pairAndPooledRpc_reuseConnectionAndPersistMac() = runTest {
        val keystore = InMemoryKeystoreStorage()
        var connectCount = 0
        var seenAlpn: String? = null

        val backend = object : IrohBackend {
            override suspend fun bind(secretKey: ByteArray, alpns: List<ByteArray>): IrohEndpoint {
                assertEquals(32, secretKey.size)
                seenAlpn = alpns.first().toString(StandardCharsets.UTF_8)
                return object : IrohEndpoint {
                    override suspend fun connect(ticket: String, alpn: ByteArray): IrohConnection {
                        connectCount += 1
                        return object : IrohConnection {
                            override suspend fun openBi(): IrohBiStream = object : IrohBiStream {
                                private val written = ByteArrayOutputStream()
                                override suspend fun writeAll(data: ByteArray) {
                                    written.write(data)
                                }
                                override suspend fun finish() = Unit
                                override suspend fun readToEnd(sizeLimit: Int): ByteArray {
                                    val req = MobileChatWire.json.decodeFromString(
                                        MobileChatRequest.serializer(),
                                        written.toByteArray().toString(StandardCharsets.UTF_8)
                                    )
                                    val resp: MobileChatResponse = when (req) {
                                        is MobileChatRequest.Pair -> MobileChatResponse.Paired
                                        MobileChatRequest.List -> MobileChatResponse.Snapshot(
                                            MobileChatSnapshot(
                                                repositories = emptyList(),
                                                jobs = emptyList(),
                                                supportsGlobalChat = true
                                            )
                                        )
                                        else -> MobileChatResponse.Paired
                                    }
                                    return MobileChatWire.json
                                        .encodeToString(MobileChatResponse.serializer(), resp)
                                        .toByteArray(StandardCharsets.UTF_8)
                                }
                                override suspend fun readExact(size: Int): ByteArray = ByteArray(size)
                            }
                            override suspend fun close() = Unit
                        }
                    }
                    override suspend fun close() = Unit
                }
            }
        }

        val client = IrohCompanionClient(keystore, backend)
        val token = "0123456789abcdef".repeat(4)
        val code = MobileChatPairingCode("ticket-1", token, "Studio Mac").toUrl()

        val paired = client.pair(code, "Pixel")
        assertEquals("Studio Mac", paired.name)
        assertEquals(MobileChatWire.ALPN, seenAlpn)
        assertEquals(paired, client.savedMac())

        val listResp = client.request(MobileChatRequest.List, paired)
        assertTrue(listResp is MobileChatResponse.Snapshot)
        // Both pair + list reused the same pooled connection.
        assertEquals(1, connectCount)

        client.forget()
        assertNull(client.savedMac())
    }

    @Test
    fun pushes_decodesLengthPrefixedPushFrames() = runTest {
        val keystore = InMemoryKeystoreStorage()
        val push1 = MobileChatPush(
            epoch = "E-1",
            sequence = 1L,
            topic = null,
            response = null
        )
        val push2 = MobileChatPush(
            epoch = "E-1",
            sequence = 2L,
            topic = MobileChatPush.Topic.LIST,
            response = MobileChatResponse.Snapshot(
                MobileChatSnapshot(repositories = emptyList(), jobs = emptyList())
            )
        )
        val framedStream = ByteArrayOutputStream().apply {
            write(
                MobileChatWire.frame(
                    MobileChatWire.json.encodeToString(MobileChatPush.serializer(), push1)
                        .toByteArray(StandardCharsets.UTF_8)
                )
            )
            write(
                MobileChatWire.frame(
                    MobileChatWire.json.encodeToString(MobileChatPush.serializer(), push2)
                        .toByteArray(StandardCharsets.UTF_8)
                )
            )
        }.toByteArray()

        val backend = object : IrohBackend {
            override suspend fun bind(secretKey: ByteArray, alpns: List<ByteArray>): IrohEndpoint =
                object : IrohEndpoint {
                    override suspend fun connect(ticket: String, alpn: ByteArray): IrohConnection =
                        object : IrohConnection {
                            override suspend fun openBi(): IrohBiStream {
                                val input = ByteArrayInputStream(framedStream)
                                return object : IrohBiStream {
                                    override suspend fun writeAll(data: ByteArray) = Unit
                                    override suspend fun finish() = Unit
                                    override suspend fun readToEnd(sizeLimit: Int): ByteArray = ByteArray(0)
                                    override suspend fun readExact(size: Int): ByteArray {
                                        val buf = ByteArray(size)
                                        var offset = 0
                                        while (offset < size) {
                                            val n = input.read(buf, offset, size - offset)
                                            if (n < 0) throw java.io.EOFException()
                                            offset += n
                                        }
                                        return buf
                                    }
                                }
                            }
                            override suspend fun close() = Unit
                        }
                    override suspend fun close() = Unit
                }
        }

        val client = IrohCompanionClient(keystore, backend)
        val received = mutableListOf<MobileChatPush>()
        runCatching {
            client.pushes(null, null, PairedMac("t", "Mac")).toList(received)
        }
        assertEquals(2, received.size)
        assertEquals(1L, received[0].sequence)
        assertEquals(2L, received[1].sequence)
        assertEquals(MobileChatPush.Topic.LIST, received[1].topic)
    }
}
