package com.darkroom.programa.store

import com.darkroom.programa.transport.CompanionIssue
import com.darkroom.programa.transport.CompanionTransport
import com.darkroom.programa.transport.PairedMac
import com.darkroom.programa.wire.GlobalChatProvider
import com.darkroom.programa.wire.GlobalChatRequest
import com.darkroom.programa.wire.GlobalChatResponse
import com.darkroom.programa.wire.GlobalChatSnapshot
import com.darkroom.programa.wire.GlobalChatIssue
import com.darkroom.programa.wire.LiveTerminalFrame
import com.darkroom.programa.wire.MobileChatFailure
import com.darkroom.programa.wire.MobileChatJob
import com.darkroom.programa.wire.MobileChatOpenWorkspaces
import com.darkroom.programa.wire.MobileChatPush
import com.darkroom.programa.wire.MobileChatRepository
import com.darkroom.programa.wire.MobileChatRequest
import com.darkroom.programa.wire.MobileChatResponse
import com.darkroom.programa.wire.MobileChatSnapshot
import com.darkroom.programa.wire.MobileChatWire
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeout

sealed interface ConnectionState {
    data object Loading : ConnectionState
    data class Unpaired(val issue: CompanionIssue? = null) : ConnectionState
    data object Pairing : ConnectionState
    data object Forgetting : ConnectionState
    data class Online(override val mac: PairedMac) : ConnectionState
    data class Offline(override val mac: PairedMac, val issue: CompanionIssue) : ConnectionState

    val mac: PairedMac?
        get() = null
}

data class CompanionUiState(
    val connection: ConnectionState = ConnectionState.Loading,
    val repositories: List<MobileChatRepository> = emptyList(),
    val jobs: List<MobileChatJob> = emptyList(),
    val openWorkspaces: MobileChatOpenWorkspaces? = null,
    val supportsWorkspaceTasks: Boolean = false,
    val supportsClosingWorkspaces: Boolean = false,
    val supportsGlobalChat: Boolean = false,
    val supportsPush: Boolean = false,
    val supportsLiveTerminal: Boolean = false,
    val supportsDirectTaskLaunch: Boolean = false,
    val allowsTerminalControl: Boolean? = null,
    val globalSnapshot: GlobalChatSnapshot? = null,
    val globalIssue: GlobalChatIssue? = null,
    val streaming: Boolean = false
)

class CompanionStore(
    private val transport: CompanionTransport,
    private val keystore: KeystoreStorage,
    private val scope: CoroutineScope
) {
    private val _state = MutableStateFlow(
        CompanionUiState(
            supportsGlobalChat = keystore.getBoolean(KEY_SUPPORTS_GLOBAL_CHAT, false)
        )
    )
    val state: StateFlow<CompanionUiState> = _state.asStateFlow()

    private var pairingGeneration = MobileChatWire.newUuid()
    private var snapshotGeneration = 0
    private var pushEpoch: String? = null
    private var pushSequence: Long = 0L
    private var globalSequence: Long = -1L
    private var pushJob: Job? = null

    suspend fun launch() {
        if (_state.value.connection !is ConnectionState.Loading) return
        try {
            val mac = transport.savedMac()
            if (mac != null) {
                _state.update { it.copy(connection = ConnectionState.Online(mac)) }
                refresh()
                if (_state.value.connection is ConnectionState.Online) {
                    refreshGlobalSnapshot()
                }
                startPushStreamIfSupported()
            } else {
                _state.update { it.copy(connection = ConnectionState.Unpaired(null)) }
            }
        } catch (e: CancellationException) {
            throw e
        } catch (e: Throwable) {
            _state.update { it.copy(connection = ConnectionState.Unpaired(CompanionIssue.from(e))) }
        }
    }

    suspend fun pair(code: String, deviceName: String): Boolean {
        if (_state.value.connection !is ConnectionState.Unpaired) return false
        _state.update { it.copy(connection = ConnectionState.Pairing) }
        return try {
            val mac = transport.pair(code, deviceName)
            pairingGeneration = MobileChatWire.newUuid()
            _state.update { it.copy(connection = ConnectionState.Online(mac)) }
            refresh()
            if (_state.value.connection is ConnectionState.Online) {
                refreshGlobalSnapshot()
            }
            startPushStreamIfSupported()
            true
        } catch (e: CancellationException) {
            throw e
        } catch (e: Throwable) {
            _state.update { it.copy(connection = ConnectionState.Unpaired(CompanionIssue.from(e))) }
            false
        }
    }

    suspend fun forgetMac() {
        val mac = _state.value.connection.mac ?: return
        stopPushStream()
        pairingGeneration = MobileChatWire.newUuid()
        _state.update { it.copy(connection = ConnectionState.Forgetting, openWorkspaces = null) }
        try {
            transport.forget()
            keystore.setBoolean(KEY_SUPPORTS_GLOBAL_CHAT, false)
            pushEpoch = null
            pushSequence = 0L
            globalSequence = -1L
            _state.value = CompanionUiState(connection = ConnectionState.Unpaired(null))
        } catch (e: CancellationException) {
            throw e
        } catch (e: Throwable) {
            _state.update { it.copy(connection = ConnectionState.Offline(mac, CompanionIssue.from(e))) }
        }
    }

    suspend fun suspendTransport() {
        stopPushStream()
        snapshotGeneration += 1
        transport.disconnect()
    }

    fun close() {
        stopPushStream()
        snapshotGeneration += 1
        val cleanupJob = SupervisorJob()
        CoroutineScope(cleanupJob + Dispatchers.IO).launch {
            try {
                withTimeout(5_000L) {
                    transport.disconnect()
                }
            } catch (_: Throwable) {
                // Best-effort transport teardown during ViewModel clear.
            } finally {
                cleanupJob.cancel()
            }
        }
    }

    fun onForeground() {
        scope.launch {
            if (_state.value.connection is ConnectionState.Loading) {
                launch()
            } else if (_state.value.connection.mac != null) {
                refresh()
                if (_state.value.connection is ConnectionState.Online) {
                    refreshGlobalSnapshot()
                }
                startPushStreamIfSupported()
            }
        }
    }

    suspend fun refresh() {
        snapshotGeneration += 1
        val generation = snapshotGeneration
        try {
            val response = request(MobileChatRequest.List)
            if (generation != snapshotGeneration) return
            val snapshot = (response as? MobileChatResponse.Snapshot)?.snapshot
                ?: throw CompanionIssue.UnexpectedReply
            applySnapshot(snapshot)
            startPushStreamIfSupported()
        } catch (e: CancellationException) {
            throw e
        } catch (e: Throwable) {
            if (generation != snapshotGeneration) return
            val mac = _state.value.connection.mac ?: return
            _state.update { current ->
                current.copy(
                    connection = ConnectionState.Offline(mac, CompanionIssue.from(e)),
                    globalIssue = if (current.globalSnapshot == null) GlobalChatIssue.UNAVAILABLE else current.globalIssue
                )
            }
        }
    }

    suspend fun refreshGlobalSnapshot() {
        global(GlobalChatRequest.Snapshot)
    }

    suspend fun launchTask(
        repositoryID: String,
        title: String,
        prompt: String,
        provider: GlobalChatProvider?
    ): GlobalChatResponse = global(
        GlobalChatRequest.LaunchTask(
            id = MobileChatWire.newUuid(),
            repositoryID = repositoryID,
            title = title,
            prompt = prompt,
            provider = provider
        )
    )

    suspend fun global(command: GlobalChatRequest): GlobalChatResponse {
        if (!_state.value.supportsGlobalChat) {
            if (command is GlobalChatRequest.Snapshot) {
                _state.update { it.copy(globalIssue = GlobalChatIssue.DISABLED) }
            }
            return GlobalChatResponse.Failure(GlobalChatIssue.DISABLED)
        }
        return try {
            val response = request(MobileChatRequest.Global(command))
            val globalResp = (response as? MobileChatResponse.Global)?.response
                ?: GlobalChatResponse.Failure(GlobalChatIssue.UNAVAILABLE)
            when (globalResp) {
                is GlobalChatResponse.Snapshot -> applyGlobalCapabilities(globalResp)
                is GlobalChatResponse.Failure -> {
                    if (command is GlobalChatRequest.Snapshot) {
                        _state.update { it.copy(globalIssue = globalResp.issue) }
                    }
                }
                else -> Unit
            }
            globalResp
        } catch (e: CompanionIssue.Refused) {
            val issue = if (e.failure == MobileChatFailure.UNAUTHORIZED) {
                GlobalChatIssue.DISABLED
            } else {
                GlobalChatIssue.UNAVAILABLE
            }
            if (command is GlobalChatRequest.Snapshot) {
                _state.update { it.copy(globalIssue = issue) }
            }
            GlobalChatResponse.Failure(issue)
        } catch (e: CancellationException) {
            throw e
        } catch (_: Throwable) {
            if (command is GlobalChatRequest.Snapshot) {
                _state.update { it.copy(globalIssue = GlobalChatIssue.UNAVAILABLE) }
            }
            GlobalChatResponse.Failure(GlobalChatIssue.UNAVAILABLE)
        }
    }

    fun liveTerminal(workspaceID: String, surfaceID: String?): Flow<LiveTerminalFrame>? {
        val current = _state.value
        val mac = current.connection.mac ?: return null
        if (!current.supportsLiveTerminal) return null
        return transport.liveTerminal(workspaceID, surfaceID, mac)
    }

    private fun startPushStreamIfSupported() {
        val current = _state.value
        if (!current.supportsPush || current.connection.mac == null) return
        if (pushJob?.isActive == true) return
        pushJob = scope.launch { streamPushes() }
    }

    private fun stopPushStream() {
        pushJob?.cancel()
        pushJob = null
        _state.update { it.copy(streaming = false) }
    }

    private suspend fun streamPushes() {
        var pauseMs = 1_000L
        try {
            while (scope.isActive) {
                val current = _state.value
                val mac = current.connection.mac
                if (!current.supportsPush || mac == null) break
                try {
                    transport.pushes(pushEpoch, if (pushEpoch != null) pushSequence else null, mac)
                        .collect { push ->
                            _state.update { it.copy(streaming = true) }
                            pauseMs = 1_000L
                            receivePush(push)
                        }
                } catch (e: CancellationException) {
                    throw e
                } catch (_: Throwable) {
                    // Back off and reconnect while active.
                }
                _state.update { it.copy(streaming = false) }
                delay(pauseMs)
                pauseMs = (pauseMs * 2).coerceAtMost(30_000L)
            }
        } finally {
            _state.update { it.copy(streaming = false) }
        }
    }

    private fun receivePush(push: MobileChatPush) {
        val known = if (pushEpoch == push.epoch) pushSequence else 0L
        if (pushEpoch != push.epoch) {
            globalSequence = -1L
        }
        pushEpoch = push.epoch
        pushSequence = maxOf(known, push.sequence)

        when {
            push.topic == MobileChatPush.Topic.LIST && push.response is MobileChatResponse.Snapshot -> {
                snapshotGeneration += 1
                applySnapshot(push.response.snapshot)
                val conn = _state.value.connection
                if (conn is ConnectionState.Offline) {
                    _state.update { it.copy(connection = ConnectionState.Online(conn.mac)) }
                }
            }
            push.topic == MobileChatPush.Topic.GLOBAL && push.response is MobileChatResponse.Global -> {
                if (push.sequence < globalSequence) return
                globalSequence = push.sequence
                applyGlobalCapabilities(push.response.response)
            }
        }
    }

    private fun applySnapshot(snapshot: MobileChatSnapshot) {
        val globalSupported = snapshot.supportsGlobalChat == true
        keystore.setBoolean(KEY_SUPPORTS_GLOBAL_CHAT, globalSupported)
        _state.update {
            it.copy(
                repositories = snapshot.repositories,
                jobs = snapshot.jobs.sortedByDescending { job -> job.updatedAt },
                openWorkspaces = snapshot.openWorkspaces,
                supportsWorkspaceTasks = snapshot.supportsWorkspaceTasks == true,
                supportsClosingWorkspaces = snapshot.supportsClosingWorkspaces == true,
                supportsGlobalChat = globalSupported,
                supportsPush = snapshot.supportsPush == true,
                supportsLiveTerminal = snapshot.supportsLiveTerminal == true,
                globalIssue = if (!globalSupported) GlobalChatIssue.DISABLED else it.globalIssue
            )
        }
    }

    private fun applyGlobalCapabilities(response: GlobalChatResponse) {
        when (response) {
            is GlobalChatResponse.Snapshot -> {
                val snapshot = response.snapshot
                _state.update { current ->
                    current.copy(
                        globalSnapshot = snapshot,
                        globalIssue = null,
                        supportsPush = current.supportsPush || snapshot.supportsPush == true,
                        supportsLiveTerminal = current.supportsLiveTerminal || snapshot.supportsLiveTerminal == true,
                        supportsDirectTaskLaunch = current.supportsDirectTaskLaunch || snapshot.supportsDirectTaskLaunch == true,
                        allowsTerminalControl = snapshot.allowsTerminalControl ?: current.allowsTerminalControl
                    )
                }
                startPushStreamIfSupported()
            }
            is GlobalChatResponse.Failure -> {
                _state.update { it.copy(globalIssue = response.issue) }
            }
            else -> Unit
        }
    }

    private suspend fun request(request: MobileChatRequest): MobileChatResponse {
        val mac = _state.value.connection.mac ?: throw CompanionIssue.Refused(MobileChatFailure.UNAUTHORIZED)
        val generation = pairingGeneration
        return try {
            val response = transport.request(request, mac)
            if (pairingGeneration != generation) throw CancellationException()
            _state.update { it.copy(connection = ConnectionState.Online(mac)) }
            response
        } catch (e: CancellationException) {
            throw e
        } catch (e: Throwable) {
            if (pairingGeneration != generation) throw CancellationException()
            val issue = CompanionIssue.from(e)
            when (issue) {
                is CompanionIssue.Refused -> {
                    if (issue.failure == MobileChatFailure.UNAUTHORIZED) {
                        snapshotGeneration += 1
                        _state.update {
                            it.copy(
                                openWorkspaces = null,
                                connection = ConnectionState.Offline(mac, issue)
                            )
                        }
                    }
                }
                CompanionIssue.Unreachable, CompanionIssue.UnexpectedReply -> {
                    snapshotGeneration += 1
                    _state.update { it.copy(connection = ConnectionState.Offline(mac, issue)) }
                }
                CompanionIssue.MalformedCode, CompanionIssue.PairingRefused, CompanionIssue.Credential -> Unit
            }
            throw issue
        }
    }

    companion object {
        private const val KEY_SUPPORTS_GLOBAL_CHAT = "companion.supportsGlobalChat"
    }
}
