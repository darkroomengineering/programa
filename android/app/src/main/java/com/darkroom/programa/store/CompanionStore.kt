package com.darkroom.programa.store

import com.darkroom.programa.transport.CompanionIssue
import com.darkroom.programa.transport.CompanionTransport
import com.darkroom.programa.transport.PairedMac
import com.darkroom.programa.wire.GlobalChatIssue
import com.darkroom.programa.wire.GlobalChatRequest
import com.darkroom.programa.wire.GlobalChatResponse
import com.darkroom.programa.wire.GlobalChatSnapshot
import com.darkroom.programa.wire.LiveTerminalFrame
import com.darkroom.programa.wire.LiveTerminalInput
import com.darkroom.programa.wire.MobileChatFailure
import com.darkroom.programa.wire.MobileChatPush
import com.darkroom.programa.wire.MobileChatRequest
import com.darkroom.programa.wire.MobileChatResponse
import com.darkroom.programa.wire.MobileChatSnapshot
import com.darkroom.programa.wire.MobileChatWire
import com.darkroom.programa.wire.WorkspaceCapabilities
import com.darkroom.programa.wire.WorkspaceCloneSpec
import com.darkroom.programa.wire.WorkspaceCreateSpec
import com.darkroom.programa.wire.WorkspaceIssue
import com.darkroom.programa.wire.WorkspacePaneCreateSpec
import com.darkroom.programa.wire.WorkspaceRequest
import com.darkroom.programa.wire.WorkspaceResponse
import com.darkroom.programa.wire.WorkspaceSnapshot
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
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

/**
 * Workspaces and Global Chat are separate slices: the host shares them under separate Mobile Access settings,
 * so losing one never clears the other.
 */
data class CompanionUiState(
    val connection: ConnectionState = ConnectionState.Loading,
    val supportsGlobalChat: Boolean = false,
    val supportsPush: Boolean = false,
    val supportsWorkspaces: Boolean = false,
    val listSupportsLiveTerminal: Boolean = false,
    val workspaceSnapshot: WorkspaceSnapshot? = null,
    val workspaceIssue: WorkspaceIssue? = null,
    val globalSnapshot: GlobalChatSnapshot? = null,
    val globalIssue: GlobalChatIssue? = null,
    val streaming: Boolean = false
) {
    val capabilities: WorkspaceCapabilities
        get() = workspaceSnapshot?.capabilities ?: WorkspaceCapabilities.NONE

    val canViewWorkspaces: Boolean get() = supportsWorkspaces && capabilities.canView
    val canControlWorkspaces: Boolean get() = canViewWorkspaces && capabilities.canControl
    val canCreateWorkspaces: Boolean get() = canControlWorkspaces && capabilities.canCreate
    val canCloneGitHub: Boolean get() = canCreateWorkspaces && capabilities.canCloneGitHub
    val canDiff: Boolean get() = canViewWorkspaces && capabilities.canDiff
    val canDiffActions: Boolean get() = canDiff && canControlWorkspaces && capabilities.canDiffActions
    val canManagePanes: Boolean get() = canControlWorkspaces && capabilities.canManagePanes
    val canManagePorts: Boolean get() = canControlWorkspaces && capabilities.canManagePorts

    /** Global Chat shows only when the host shares it; a workspace snapshot can also say it's off. */
    val canUseGlobalChat: Boolean
        get() = supportsGlobalChat &&
            globalIssue != GlobalChatIssue.DISABLED &&
            workspaceSnapshot?.capabilities?.canUseGlobalChat != false

    /** A host that answers workspace requests says so in its capabilities; an older one ties it to Global Chat. */
    val supportsLiveTerminal: Boolean
        get() = if (supportsWorkspaces) {
            canViewWorkspaces && capabilities.supportsLiveTerminal
        } else {
            globalSnapshot != null && (globalSnapshot.supportsLiveTerminal ?: listSupportsLiveTerminal)
        }

    /** Waiting prompts, agent asks, usage limits and ready pull requests across workspaces. */
    val attentionCount: Int get() = workspaceSnapshot?.attention?.size ?: 0
}

class CompanionStore(
    private val transport: CompanionTransport,
    private val keystore: KeystoreStorage,
    private val scope: CoroutineScope,
    private val workspacePollMs: Long = WORKSPACE_POLL_MS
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
    private var globalGeneration = 0
    private var workspaceSequence: Long = -1L
    private var workspaceGeneration = 0
    private var pushJob: Job? = null
    private var pollJob: Job? = null

    suspend fun launch() {
        if (_state.value.connection !is ConnectionState.Loading) return
        try {
            val mac = transport.savedMac()
            if (mac != null) {
                _state.update { it.copy(connection = ConnectionState.Online(mac)) }
                refreshAll()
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
            refreshAll()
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
        stopBackgroundWork()
        pairingGeneration = MobileChatWire.newUuid()
        _state.update { it.copy(connection = ConnectionState.Forgetting) }
        try {
            transport.forget()
            keystore.setBoolean(KEY_SUPPORTS_GLOBAL_CHAT, false)
            resetPushCursors()
            _state.value = CompanionUiState(connection = ConnectionState.Unpaired(null))
        } catch (e: CancellationException) {
            throw e
        } catch (e: Throwable) {
            _state.update { it.copy(connection = ConnectionState.Offline(mac, CompanionIssue.from(e))) }
        }
    }

    suspend fun suspendTransport() {
        stopBackgroundWork()
        snapshotGeneration += 1
        transport.disconnect()
    }

    fun close() {
        stopBackgroundWork()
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
                refreshAll()
            }
        }
    }

    /** The list snapshot first (it names what the host supports), then each slice it shares. */
    suspend fun refreshAll() {
        refresh()
        if (_state.value.connection !is ConnectionState.Online) return
        if (_state.value.supportsWorkspaces) refreshWorkspaces()
        refreshGlobalSnapshot()
        startPushStreamIfSupported()
        startWorkspacePolling()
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

    // region Workspaces

    // Starting a poll doesn't supersede an in-flight reply. Accepting its snapshot does.
    private var workspaceRequestOrder = 0L
    private var acceptedWorkspaceOrder = 0L

    suspend fun refreshWorkspaces(): WorkspaceResponse = workspace(WorkspaceRequest.Snapshot)

    suspend fun workspace(request: WorkspaceRequest): WorkspaceResponse {
        if (!_state.value.supportsWorkspaces) return WorkspaceResponse.Failure(WorkspaceIssue.UNAVAILABLE)
        val generation = workspaceGeneration
        val order = ++workspaceRequestOrder
        fun superseded() = generation != workspaceGeneration || order < acceptedWorkspaceOrder
        val response = try {
            (request(MobileChatRequest.Workspace(request)) as? MobileChatResponse.Workspace)?.response
                ?: WorkspaceResponse.Failure(WorkspaceIssue.UNAVAILABLE)
        } catch (e: CancellationException) {
            throw e
        } catch (e: CompanionIssue.Refused) {
            WorkspaceResponse.Failure(
                if (e.failure == MobileChatFailure.UNAUTHORIZED) WorkspaceIssue.DISABLED else WorkspaceIssue.UNAVAILABLE
            )
        } catch (_: Throwable) {
            WorkspaceResponse.Failure(WorkspaceIssue.UNAVAILABLE)
        }

        if (!superseded()) {
            when (response) {
                is WorkspaceResponse.Snapshot -> {
                    acceptedWorkspaceOrder = order
                    applyWorkspaceSnapshot(response.snapshot)
                }
                is WorkspaceResponse.Created -> {
                    acceptedWorkspaceOrder = order
                    applyWorkspaceSnapshot(response.snapshot)
                }
                is WorkspaceResponse.Failure -> applyWorkspaceFailure(response.issue, fromSnapshot = request is WorkspaceRequest.Snapshot)
                else -> Unit
            }
        }
        if (request.mutatesWorkspaces() && response !is WorkspaceResponse.Snapshot &&
            response !is WorkspaceResponse.Created && !_state.value.streaming
        ) {
            // The push stream would carry the change; without it, fetch it now instead of waiting for the poll.
            scope.launch { refreshWorkspaces() }
        }
        return response
    }

    suspend fun createWorkspace(spec: WorkspaceCreateSpec) = workspace(WorkspaceRequest.Create(spec))
    suspend fun inspectGitHubRepo(slug: String) = workspace(WorkspaceRequest.InspectGitHubRepo(slug))
    suspend fun cloneAndCreate(spec: WorkspaceCloneSpec) = workspace(WorkspaceRequest.CloneAndCreate(spec))
    suspend fun renameWorkspace(workspaceID: String, title: String) =
        workspace(WorkspaceRequest.Rename(workspaceID, title))
    suspend fun closeWorkspace(workspaceID: String) = workspace(WorkspaceRequest.Close(workspaceID))
    suspend fun createPane(spec: WorkspacePaneCreateSpec) = workspace(WorkspaceRequest.CreatePane(spec))
    suspend fun closePane(workspaceID: String, surfaceID: String) =
        workspace(WorkspaceRequest.ClosePane(workspaceID, surfaceID))
    suspend fun answerPrompt(promptID: String, allow: Boolean) =
        workspace(WorkspaceRequest.AnswerPrompt(promptID, allow))
    suspend fun pickPrompt(promptID: String, number: Int) = workspace(WorkspaceRequest.PickPrompt(promptID, number))
    suspend fun chooseAsk(cardID: String, option: Int) = workspace(WorkspaceRequest.ChooseAsk(cardID, option))
    suspend fun shipPR(workspaceID: String, headSHA: String) = workspace(WorkspaceRequest.ShipPR(workspaceID, headSHA))
    suspend fun scheduleUsageLimitResume(actionID: String) =
        workspace(WorkspaceRequest.ScheduleUsageLimitResume(actionID))
    suspend fun dismissAttention(id: String) = workspace(WorkspaceRequest.DismissAttention(id))
    suspend fun stopPort(workspaceID: String, pid: Int) = workspace(WorkspaceRequest.StopPort(workspaceID, pid))
    suspend fun searchRepositories(query: String) = workspace(WorkspaceRequest.SearchRepositories(query))

    /**
     * Types into a terminal. A host that answers workspace requests gets `.workspace(.input)`; an older one gets
     * `.global(.terminalInput)`, whose answer is mapped onto the same result.
     */
    suspend fun sendWorkspaceInput(
        workspaceID: String,
        surfaceID: String,
        input: LiveTerminalInput,
        promptID: String? = null
    ): WorkspaceResponse {
        val id = MobileChatWire.newUuid()
        if (_state.value.supportsWorkspaces) {
            return workspace(WorkspaceRequest.Input(workspaceID, surfaceID, input, id, promptID))
        }
        return when (val response = global(GlobalChatRequest.TerminalInput(workspaceID, surfaceID, input, id))) {
            is GlobalChatResponse.Failure -> WorkspaceResponse.Failure(response.issue.asWorkspaceIssue())
            else -> WorkspaceResponse.InputDelivered
        }
    }

    private fun applyWorkspaceSnapshot(snapshot: WorkspaceSnapshot) {
        _state.update {
            it.copy(
                workspaceSnapshot = snapshot,
                workspaceIssue = null,
                supportsPush = it.supportsPush || snapshot.capabilities.supportsPush
            )
        }
        startPushStreamIfSupported()
    }

    private fun applyWorkspaceFailure(issue: WorkspaceIssue, fromSnapshot: Boolean) {
        when {
            // A denial clears what the phone was shown at once; anything else keeps the last-known state.
            issue == WorkspaceIssue.DISABLED -> {
                workspaceGeneration += 1
                _state.update { it.copy(workspaceSnapshot = null, workspaceIssue = issue) }
            }
            fromSnapshot -> _state.update { it.copy(workspaceIssue = issue) }
        }
    }

    private fun startWorkspacePolling() {
        if (pollJob?.isActive == true) return
        val generation = pairingGeneration
        pollJob = scope.launch {
            while (isActive && generation == pairingGeneration) {
                delay(workspacePollMs)
                val current = _state.value
                if (current.supportsWorkspaces && !current.streaming && current.connection.mac != null) {
                    refreshWorkspaces()
                }
            }
        }
    }

    // endregion

    // region Global Chat

    suspend fun refreshGlobalSnapshot() {
        global(GlobalChatRequest.Snapshot)
    }

    // Starting a poll doesn't supersede an in-flight reply. Accepting its snapshot does.
    private var globalRequestOrder = 0L
    private var acceptedSnapshotOrder = 0L

    suspend fun global(command: GlobalChatRequest): GlobalChatResponse {
        if (!_state.value.supportsGlobalChat) {
            val disabled = GlobalChatResponse.Failure(GlobalChatIssue.DISABLED)
            if (command is GlobalChatRequest.Snapshot) applyGlobalCapabilities(disabled)
            return disabled
        }
        val generation = globalGeneration
        val order = ++globalRequestOrder
        fun superseded() = generation != globalGeneration || order < acceptedSnapshotOrder
        return try {
            val response = request(MobileChatRequest.Global(command))
            val globalResp = (response as? MobileChatResponse.Global)?.response
                ?: GlobalChatResponse.Failure(GlobalChatIssue.UNAVAILABLE)
            if (superseded()) {
                val current = _state.value
                val snapshot = current.globalSnapshot
                    ?: return GlobalChatResponse.Failure(current.globalIssue ?: GlobalChatIssue.STALE)
                return when {
                    command is GlobalChatRequest.Snapshot || globalResp is GlobalChatResponse.Snapshot ->
                        GlobalChatResponse.Snapshot(snapshot)
                    globalResp is GlobalChatResponse.Failure && globalResp.issue == GlobalChatIssue.DISABLED ->
                        GlobalChatResponse.Failure(GlobalChatIssue.STALE)
                    else -> globalResp
                }
            }
            if (globalResp is GlobalChatResponse.Snapshot || command is GlobalChatRequest.Snapshot ||
                (globalResp is GlobalChatResponse.Failure && globalResp.issue == GlobalChatIssue.DISABLED)
            ) {
                if (globalResp is GlobalChatResponse.Snapshot) acceptedSnapshotOrder = order
                applyGlobalCapabilities(globalResp)
            }
            globalResp
        } catch (e: CompanionIssue.Refused) {
            val issue = if (e.failure == MobileChatFailure.UNAUTHORIZED) {
                GlobalChatIssue.DISABLED
            } else {
                GlobalChatIssue.UNAVAILABLE
            }
            if (!superseded() && command is GlobalChatRequest.Snapshot) {
                applyGlobalCapabilities(GlobalChatResponse.Failure(issue))
            }
            GlobalChatResponse.Failure(issue)
        } catch (e: CancellationException) {
            throw e
        } catch (_: Throwable) {
            if (!superseded() && command is GlobalChatRequest.Snapshot) {
                applyGlobalCapabilities(GlobalChatResponse.Failure(GlobalChatIssue.UNAVAILABLE))
            }
            GlobalChatResponse.Failure(GlobalChatIssue.UNAVAILABLE)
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
                        supportsPush = current.supportsPush || snapshot.supportsPush == true
                    )
                }
                startPushStreamIfSupported()
            }
            is GlobalChatResponse.Failure -> {
                val denied = response.issue == GlobalChatIssue.DISABLED
                if (denied) globalGeneration += 1
                _state.update {
                    it.copy(globalIssue = response.issue, globalSnapshot = if (denied) null else it.globalSnapshot)
                }
            }
            else -> Unit
        }
    }

    // endregion

    fun liveTerminal(workspaceID: String, surfaceID: String?): Flow<LiveTerminalFrame>? {
        val current = _state.value
        val mac = current.connection.mac ?: return null
        if (!current.supportsLiveTerminal) return null
        return transport.liveTerminal(workspaceID, surfaceID, mac)
    }

    // region Push stream

    private fun startPushStreamIfSupported() {
        val current = _state.value
        if (!current.supportsPush || current.connection.mac == null) return
        if (pushJob?.isActive == true) return
        pushJob = scope.launch { streamPushes() }
    }

    private fun stopBackgroundWork() {
        pollJob?.cancel()
        pollJob = null
        pushJob?.cancel()
        pushJob = null
        _state.update { it.copy(streaming = false) }
    }

    private suspend fun streamPushes() {
        var pauseMs = 1_000L
        val generation = pairingGeneration
        try {
            while (scope.isActive && generation == pairingGeneration) {
                val current = _state.value
                val mac = current.connection.mac
                if (!current.supportsPush || mac == null) break
                try {
                    transport.pushes(pushEpoch, if (pushEpoch != null) pushSequence else null, mac)
                        .collect { push ->
                            currentCoroutineContext().ensureActive()
                            if (generation != pairingGeneration) throw CancellationException()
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
            if (pushJob == currentCoroutineContext()[Job]) _state.update { it.copy(streaming = false) }
        }
    }

    internal fun receivePush(push: MobileChatPush) {
        val known = if (pushEpoch == push.epoch) pushSequence else 0L
        if (pushEpoch != push.epoch) {
            // Sequences restart when the host relaunches.
            globalSequence = -1L
            workspaceSequence = -1L
        }
        pushEpoch = push.epoch
        pushSequence = maxOf(known, push.sequence)

        val response = push.response
        when {
            response is MobileChatResponse.Failure && response.failure == MobileChatFailure.UNAUTHORIZED -> {
                _state.value.connection.mac?.let { denyAccess(it) }
            }
            push.topic == MobileChatPush.Topic.LIST && response is MobileChatResponse.Snapshot -> {
                snapshotGeneration += 1
                applySnapshot(response.snapshot)
                val conn = _state.value.connection
                if (conn is ConnectionState.Offline) {
                    _state.update { it.copy(connection = ConnectionState.Online(conn.mac)) }
                }
            }
            push.topic == MobileChatPush.Topic.GLOBAL && response is MobileChatResponse.Global -> {
                if (push.sequence < globalSequence) return
                globalSequence = push.sequence
                globalGeneration += 1
                applyGlobalCapabilities(response.response)
            }
            push.topic == MobileChatPush.Topic.WORKSPACES && response is MobileChatResponse.Workspace -> {
                if (push.sequence <= workspaceSequence) return
                workspaceSequence = push.sequence
                workspaceGeneration += 1
                when (val workspaceResponse = response.response) {
                    is WorkspaceResponse.Snapshot -> applyWorkspaceSnapshot(workspaceResponse.snapshot)
                    is WorkspaceResponse.Failure -> applyWorkspaceFailure(workspaceResponse.issue, fromSnapshot = true)
                    else -> Unit
                }
            }
        }
    }

    // endregion

    private fun applySnapshot(snapshot: MobileChatSnapshot) {
        val globalSupported = snapshot.supportsGlobalChat == true
        val workspacesSupported = snapshot.supportsWorkspaces == true
        keystore.setBoolean(KEY_SUPPORTS_GLOBAL_CHAT, globalSupported)
        if (!globalSupported) globalGeneration += 1
        if (!workspacesSupported) workspaceGeneration += 1
        _state.update {
            it.copy(
                supportsGlobalChat = globalSupported,
                supportsWorkspaces = workspacesSupported,
                supportsPush = snapshot.supportsPush == true ||
                    it.workspaceSnapshot?.capabilities?.supportsPush == true,
                listSupportsLiveTerminal = snapshot.supportsLiveTerminal == true,
                globalSnapshot = if (globalSupported) it.globalSnapshot else null,
                globalIssue = if (!globalSupported) GlobalChatIssue.DISABLED else it.globalIssue,
                workspaceSnapshot = if (workspacesSupported) it.workspaceSnapshot else null,
                workspaceIssue = if (workspacesSupported) it.workspaceIssue else null
            )
        }
    }

    private fun denyAccess(mac: PairedMac) {
        pairingGeneration = MobileChatWire.newUuid()
        globalGeneration += 1
        workspaceGeneration += 1
        snapshotGeneration += 1
        stopBackgroundWork()
        resetPushCursors()
        _state.value = CompanionUiState(
            connection = ConnectionState.Offline(mac, CompanionIssue.Refused(MobileChatFailure.UNAUTHORIZED)),
            supportsGlobalChat = _state.value.supportsGlobalChat,
            supportsWorkspaces = _state.value.supportsWorkspaces,
            globalIssue = GlobalChatIssue.DISABLED,
            workspaceIssue = WorkspaceIssue.DISABLED
        )
    }

    private fun resetPushCursors() {
        pushEpoch = null
        pushSequence = 0L
        globalSequence = -1L
        workspaceSequence = -1L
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
                    if (issue.failure == MobileChatFailure.UNAUTHORIZED) denyAccess(mac)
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

        /** How often the phone refreshes workspaces while foregrounded and no push stream carries them. */
        const val WORKSPACE_POLL_MS = 5_000L
    }
}

/** Whether a request changes host state, so the phone should fetch a fresh snapshot after it. */
private fun WorkspaceRequest.mutatesWorkspaces(): Boolean = when (this) {
    WorkspaceRequest.Snapshot,
    is WorkspaceRequest.InspectGitHubRepo,
    is WorkspaceRequest.Terminal,
    is WorkspaceRequest.Input,
    is WorkspaceRequest.Diff,
    is WorkspaceRequest.SearchRepositories -> false
    is WorkspaceRequest.Create,
    is WorkspaceRequest.CloneAndCreate,
    is WorkspaceRequest.Rename,
    is WorkspaceRequest.Close,
    is WorkspaceRequest.CreatePane,
    is WorkspaceRequest.ClosePane,
    is WorkspaceRequest.AnswerPrompt,
    is WorkspaceRequest.PickPrompt,
    is WorkspaceRequest.ChooseAsk,
    is WorkspaceRequest.ShipPR,
    is WorkspaceRequest.ScheduleUsageLimitResume,
    is WorkspaceRequest.DismissAttention,
    is WorkspaceRequest.ReviewComment,
    is WorkspaceRequest.ReviewRemoveComment,
    is WorkspaceRequest.ReviewSend,
    is WorkspaceRequest.AskToFix,
    is WorkspaceRequest.RevertFile,
    is WorkspaceRequest.StopPort -> true
}

private fun GlobalChatIssue.asWorkspaceIssue(): WorkspaceIssue = when (this) {
    GlobalChatIssue.DISABLED -> WorkspaceIssue.READ_ONLY
    GlobalChatIssue.INVALID -> WorkspaceIssue.INVALID
    GlobalChatIssue.BUSY -> WorkspaceIssue.BUSY
    GlobalChatIssue.STALE -> WorkspaceIssue.STALE
    GlobalChatIssue.STORAGE -> WorkspaceIssue.STORAGE
    GlobalChatIssue.UNAVAILABLE, GlobalChatIssue.PROVIDER_UNAVAILABLE, GlobalChatIssue.SIGN_IN_REQUIRED ->
        WorkspaceIssue.UNAVAILABLE
}
