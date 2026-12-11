package com.darkroom.programa.transport

import android.content.Context
import computer.iroh.BiStream
import computer.iroh.Connection
import computer.iroh.Endpoint
import computer.iroh.EndpointOptions
import computer.iroh.EndpointTicket
import computer.iroh.IrohAndroid
import computer.iroh.IrohException
import computer.iroh.presetN0
import kotlinx.coroutines.CancellationException
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Production [IrohBackend] backed by the native `computer.iroh:iroh-android:1.2.0` UniFFI AAR.
 */
class IrohNativeBackend(context: Context) : IrohBackend {
    private val appContext = context.applicationContext

    override suspend fun bind(secretKey: ByteArray, alpns: List<ByteArray>): IrohEndpoint {
        ensureAndroidContextInstalled(appContext)
        return try {
            val options = EndpointOptions(
                preset = presetN0(),
                secretKey = secretKey,
                alpns = alpns
            )
            val endpoint = Endpoint.bind(options)
            NativeEndpoint(endpoint)
        } catch (e: CancellationException) {
            throw e
        } catch (e: CompanionIssue) {
            throw e
        } catch (_: IrohException) {
            throw CompanionIssue.Unreachable
        } catch (_: Throwable) {
            throw CompanionIssue.Unreachable
        }
    }

    private class NativeEndpoint(private val endpoint: Endpoint) : IrohEndpoint {
        override suspend fun connect(ticket: String, alpn: ByteArray): IrohConnection {
            val parsedTicket = try {
                EndpointTicket.fromString(ticket)
            } catch (e: CancellationException) {
                throw e
            } catch (_: IrohException) {
                throw CompanionIssue.MalformedCode
            } catch (_: Throwable) {
                throw CompanionIssue.MalformedCode
            }
            val addr = try {
                parsedTicket.endpointAddr()
            } catch (e: CancellationException) {
                throw e
            } catch (_: Throwable) {
                throw CompanionIssue.MalformedCode
            }
            return try {
                NativeConnection(endpoint.connect(addr, alpn))
            } catch (e: CancellationException) {
                throw e
            } catch (e: CompanionIssue) {
                throw e
            } catch (_: IrohException) {
                throw CompanionIssue.Unreachable
            } catch (_: Throwable) {
                throw CompanionIssue.Unreachable
            }
        }

        override suspend fun close() {
            runCatching { endpoint.close() }
        }
    }

    private class NativeConnection(private val connection: Connection) : IrohConnection {
        override suspend fun openBi(): IrohBiStream {
            return try {
                NativeBiStream(connection.openBi())
            } catch (e: CancellationException) {
                throw e
            } catch (_: IrohException) {
                throw CompanionIssue.Unreachable
            } catch (_: Throwable) {
                throw CompanionIssue.Unreachable
            }
        }

        override suspend fun close() {
            runCatching { connection.close(0L, ByteArray(0)) }
        }
    }

    private class NativeBiStream(biStream: BiStream) : IrohBiStream {
        private val sendStream = biStream.send()
        private val recvStream = biStream.recv()

        override suspend fun writeAll(data: ByteArray) {
            try {
                sendStream.writeAll(data)
            } catch (e: CancellationException) {
                throw e
            } catch (_: IrohException) {
                throw CompanionIssue.Unreachable
            } catch (_: Throwable) {
                throw CompanionIssue.Unreachable
            }
        }

        override suspend fun finish() {
            try {
                sendStream.finish()
            } catch (e: CancellationException) {
                throw e
            } catch (_: IrohException) {
                throw CompanionIssue.Unreachable
            } catch (_: Throwable) {
                throw CompanionIssue.Unreachable
            }
        }

        override suspend fun readToEnd(sizeLimit: Int): ByteArray {
            if (sizeLimit < 0) throw CompanionIssue.UnexpectedReply
            return try {
                recvStream.readToEnd(sizeLimit.toUInt())
            } catch (e: CancellationException) {
                throw e
            } catch (_: IrohException) {
                throw CompanionIssue.Unreachable
            } catch (_: Throwable) {
                throw CompanionIssue.Unreachable
            }
        }

        override suspend fun readExact(size: Int): ByteArray {
            if (size < 0) throw CompanionIssue.UnexpectedReply
            return try {
                recvStream.readExact(size.toUInt())
            } catch (e: CancellationException) {
                throw e
            } catch (_: IrohException) {
                throw CompanionIssue.Unreachable
            } catch (_: Throwable) {
                throw CompanionIssue.Unreachable
            }
        }
    }

    companion object {
        private val contextInstalled = AtomicBoolean(false)

        private fun ensureAndroidContextInstalled(appContext: Context) {
            if (contextInstalled.compareAndSet(false, true)) {
                try {
                    IrohAndroid.installAndroidContext(appContext)
                } catch (t: Throwable) {
                    contextInstalled.set(false)
                    throw t
                }
            }
        }
    }
}
