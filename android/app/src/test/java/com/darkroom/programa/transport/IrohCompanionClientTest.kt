package com.darkroom.programa.transport

import com.darkroom.programa.store.InMemoryKeystoreStorage
import com.darkroom.programa.wire.MobileChatPairingCode
import com.darkroom.programa.wire.MobileChatPush
import com.darkroom.programa.wire.MobileChatRequest
import com.darkroom.programa.wire.MobileChatResponse
import com.darkroom.programa.wire.MobileChatSnapshot
import com.darkroom.programa.wire.MobileChatWire
import com.darkroom.programa.wire.WorkspaceResponse
import com.darkroom.programa.wire.WorkspaceWireTest
import kotlinx.coroutines.flow.toList
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.net.URLEncoder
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
        // The host's Swift encoder escapes slashes; the frame must still decode.
        val push3Json = """{"epoch":"E-1","sequence":3,"topic":"workspaces","response":{"workspace":{"_0":""" +
            """{"snapshot":{"_0":${WorkspaceWireTest.SNAPSHOT_JSON.replace("\"directory\":\"programa\"", "\"directory\":\"\\/src\\/programa\"")}}}}}}"""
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
            write(MobileChatWire.frame(push3Json.toByteArray(StandardCharsets.UTF_8)))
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
        assertEquals(3, received.size)
        assertEquals(1L, received[0].sequence)
        assertEquals(2L, received[1].sequence)
        assertEquals(MobileChatPush.Topic.LIST, received[1].topic)
        assertEquals(MobileChatPush.Topic.WORKSPACES, received[2].topic)
        val workspaces = (received[2].response as MobileChatResponse.Workspace).response as WorkspaceResponse.Snapshot
        assertEquals("/src/programa", workspaces.snapshot.workspaces.single().directory)
    }

    @Test
    fun normalizePairingCode_handlesDeepLinksAndCanonicalUrls() {
        val token = "0123456789abcdef".repeat(4)
        val canonical = MobileChatPairingCode("ticket-1", token, "Studio Mac").toUrl()

        // Canonical URL with surrounding whitespace stays canonical.
        assertEquals(canonical, IrohCompanionClient.normalizePairingCode("  $canonical\n"))

        // programa://pair?v=1&... rewrites scheme to programa-pair://pair?...
        val directDeepLink = canonical.replaceFirst("programa-pair://", "programa://")
        assertEquals(canonical, IrohCompanionClient.normalizePairingCode(directDeepLink))
        assertEquals(
            MobileChatPairingCode("ticket-1", token, "Studio Mac"),
            MobileChatPairingCode.parse(IrohCompanionClient.normalizePairingCode(directDeepLink))
        )

        // Case-insensitive scheme/host normalization.
        val upperDeepLink = canonical.replaceFirst("programa-pair://pair", "PROGRAMA://PAIR")
        assertEquals(canonical, IrohCompanionClient.normalizePairingCode(upperDeepLink))

        // programa://pair?code=<encoded canonical> unwraps embedded pairing code.
        val encoded = URLEncoder.encode(canonical, StandardCharsets.UTF_8.name()).replace("+", "%20")
        val wrappedDeepLink = "programa://pair?code=$encoded"
        assertEquals(canonical, IrohCompanionClient.normalizePairingCode(wrappedDeepLink))
        assertEquals(
            MobileChatPairingCode("ticket-1", token, "Studio Mac"),
            MobileChatPairingCode.parse(IrohCompanionClient.normalizePairingCode(wrappedDeepLink))
        )

        // Unrelated URLs or raw strings are only trimmed.
        assertEquals("https://example.com/pair", IrohCompanionClient.normalizePairingCode(" https://example.com/pair "))
        assertEquals("not a url", IrohCompanionClient.normalizePairingCode("  not a url  "))
    }

    @Test
    fun pair_acceptsNormalizedDeepLinkFormats() = runTest {
        val keystore = InMemoryKeystoreStorage()
        val backend = object : IrohBackend {
            override suspend fun bind(secretKey: ByteArray, alpns: List<ByteArray>): IrohEndpoint =
                object : IrohEndpoint {
                    override suspend fun connect(ticket: String, alpn: ByteArray): IrohConnection =
                        object : IrohConnection {
                            override suspend fun openBi(): IrohBiStream = object : IrohBiStream {
                                override suspend fun writeAll(data: ByteArray) = Unit
                                override suspend fun finish() = Unit
                                override suspend fun readToEnd(sizeLimit: Int): ByteArray =
                                    MobileChatWire.json
                                        .encodeToString(MobileChatResponse.serializer(), MobileChatResponse.Paired)
                                        .toByteArray(StandardCharsets.UTF_8)
                                override suspend fun readExact(size: Int): ByteArray = ByteArray(size)
                            }
                            override suspend fun close() = Unit
                        }
                    override suspend fun close() = Unit
                }
        }

        val client = IrohCompanionClient(keystore, backend)
        val token = "fedcba9876543210".repeat(4)
        val canonical = MobileChatPairingCode("ticket-deep", token, "Mac Mini").toUrl()
        val encoded = URLEncoder.encode(canonical, StandardCharsets.UTF_8.name()).replace("+", "%20")

        val pairedFromWrapped = client.pair("programa://pair?code=$encoded", "Pixel 9")
        assertEquals("Mac Mini", pairedFromWrapped.name)
        assertEquals("ticket-deep", pairedFromWrapped.ticket)

        val pairedFromDirect = client.pair(canonical.replaceFirst("programa-pair://", "programa://"), "Pixel 9")
        assertEquals("Mac Mini", pairedFromDirect.name)
        assertEquals("ticket-deep", pairedFromDirect.ticket)
    }
}
