package com.darkroom.programa.store

import com.darkroom.programa.transport.CompanionTransport
import com.darkroom.programa.transport.PairedMac
import com.darkroom.programa.wire.GlobalChatIssue
import com.darkroom.programa.wire.GlobalChatRequest
import com.darkroom.programa.wire.GlobalChatResponse
import com.darkroom.programa.wire.LiveTerminalFrame
import com.darkroom.programa.wire.LiveTerminalInput
import com.darkroom.programa.wire.LiveTerminalKey
import com.darkroom.programa.wire.MobileChatPush
import com.darkroom.programa.wire.MobileChatRequest
import com.darkroom.programa.wire.MobileChatResponse
import com.darkroom.programa.wire.MobileChatSnapshot
import com.darkroom.programa.wire.WorkspaceCreateMode
import com.darkroom.programa.wire.WorkspaceCreateSpec
import com.darkroom.programa.wire.WorkspaceIssue
import com.darkroom.programa.wire.WorkspaceRequest
import com.darkroom.programa.wire.WorkspaceResponse
import com.darkroom.programa.wire.WorkspaceTarget
import com.darkroom.programa.wire.WorkspaceWireTest
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.emptyFlow
import kotlinx.coroutines.flow.receiveAsFlow
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class CompanionStoreWorkspaceTest {
    private val mac = PairedMac(ticket = "ticket-1", name = "Studio Mac")
    private val snapshot = WorkspaceWireTest.SNAPSHOT

    /** A host that records every request and answers workspace requests with [workspaceAnswer]. */
    private inner class FakeHost(
        var supportsWorkspaces: Boolean = true,
        var supportsPush: Boolean = false,
        var supportsGlobalChat: Boolean = true
    ) : CompanionTransport {
        val requests = mutableListOf<MobileChatRequest>()
        val pushes = Channel<MobileChatPush>()
        var workspaceAnswer: (WorkspaceRequest) -> WorkspaceResponse = { WorkspaceResponse.Snapshot(snapshot) }
        var globalAnswer: GlobalChatResponse = GlobalChatResponse.Failure(GlobalChatIssue.UNAVAILABLE)

        val workspaceRequests: List<WorkspaceRequest>
            get() = requests.filterIsInstance<MobileChatRequest.Workspace>().map { it.request }

        override suspend fun savedMac(): PairedMac = mac
        override suspend fun pair(code: String, deviceName: String): PairedMac = mac
        override suspend fun forget() = Unit
        override suspend fun request(request: MobileChatRequest, mac: PairedMac): MobileChatResponse {
            requests += request
            return when (request) {
                MobileChatRequest.List -> MobileChatResponse.Snapshot(
                    MobileChatSnapshot(
                        repositories = emptyList(),
                        jobs = emptyList(),
                        supportsGlobalChat = supportsGlobalChat,
                        supportsPush = supportsPush,
                        supportsWorkspaces = supportsWorkspaces
                    )
                )
                is MobileChatRequest.Workspace -> MobileChatResponse.Workspace(workspaceAnswer(request.request))
                is MobileChatRequest.Global -> MobileChatResponse.Global(globalAnswer)
                else -> MobileChatResponse.Paired
            }
        }
        override fun pushes(epoch: String?, after: Long?, mac: PairedMac): Flow<MobileChatPush> = pushes.receiveAsFlow()
        override fun liveTerminal(workspaceID: String, surfaceID: String?, mac: PairedMac): Flow<LiveTerminalFrame> =
            emptyFlow()
        override suspend fun disconnect() = Unit
    }

    private fun TestScope.store(host: FakeHost) = CompanionStore(host, InMemoryKeystoreStorage(), backgroundScope)

    @Test
    fun launch_fetchesWorkspacesAndDerivesCapabilities() = runTest {
        val host = FakeHost()
        val store = store(host)
        store.launch()

        val state = store.state.value
        assertEquals(snapshot, state.workspaceSnapshot)
        assertTrue(state.canViewWorkspaces)
        assertTrue(state.canControlWorkspaces)
        assertTrue(state.canCreateWorkspaces)
        assertFalse(state.canCloneGitHub)
        assertTrue(state.canDiff)
        assertTrue(state.canDiffActions)
        assertTrue(state.canManagePanes)
        assertTrue(state.canManagePorts)
        assertTrue(state.supportsLiveTerminal)
        assertEquals(1, state.attentionCount)
        // The host shares Global Chat in the list but turned it off for workspaces' owner.
        assertTrue(state.supportsGlobalChat)
        assertFalse(state.canUseGlobalChat)
        assertTrue(store.state.value.copy(workspaceSnapshot = null).canUseGlobalChat)

        // View-only access withholds every mutating capability.
        val viewOnly = state.copy(
            workspaceSnapshot = snapshot.copy(capabilities = snapshot.capabilities.copy(canControl = false))
        )
        assertTrue(viewOnly.canViewWorkspaces)
        assertFalse(viewOnly.canControlWorkspaces)
        assertFalse(viewOnly.canCreateWorkspaces)
        assertFalse(viewOnly.canDiffActions)
        assertFalse(viewOnly.canManagePanes)
        assertFalse(viewOnly.canManagePorts)
        assertTrue(viewOnly.canDiff)
    }

    @Test
    fun olderHost_neverGetsWorkspaceRequests() = runTest {
        val host = FakeHost(supportsWorkspaces = false)
        val store = store(host)
        store.launch()

        assertTrue(host.workspaceRequests.isEmpty())
        assertNull(store.state.value.workspaceSnapshot)
        assertFalse(store.state.value.canViewWorkspaces)
        assertEquals(WorkspaceResponse.Failure(WorkspaceIssue.UNAVAILABLE), store.renameWorkspace("W1", "x"))
        assertTrue(host.workspaceRequests.isEmpty())
    }

    @Test
    fun workspaceAndGlobalSlices_areIndependent() = runTest {
        val host = FakeHost()
        host.globalAnswer = GlobalChatResponse.Failure(GlobalChatIssue.DISABLED)
        val store = store(host)
        store.launch()

        assertEquals(GlobalChatIssue.DISABLED, store.state.value.globalIssue)
        assertEquals(snapshot, store.state.value.workspaceSnapshot)

        // A failed action keeps the last-known workspaces; a denial clears them at once.
        host.workspaceAnswer = { WorkspaceResponse.Failure(WorkspaceIssue.READ_ONLY) }
        assertEquals(WorkspaceResponse.Failure(WorkspaceIssue.READ_ONLY), store.closeWorkspace("W1"))
        assertEquals(snapshot, store.state.value.workspaceSnapshot)
        assertNull(store.state.value.workspaceIssue)

        host.workspaceAnswer = { WorkspaceResponse.Failure(WorkspaceIssue.BUSY) }
        store.refreshWorkspaces()
        assertEquals(WorkspaceIssue.BUSY, store.state.value.workspaceIssue)
        assertEquals(snapshot, store.state.value.workspaceSnapshot)

        host.workspaceAnswer = { WorkspaceResponse.Failure(WorkspaceIssue.DISABLED) }
        store.refreshWorkspaces()
        assertEquals(WorkspaceIssue.DISABLED, store.state.value.workspaceIssue)
        assertNull(store.state.value.workspaceSnapshot)
        assertFalse(store.state.value.canViewWorkspaces)

        host.workspaceAnswer = { WorkspaceResponse.Snapshot(snapshot) }
        store.refreshWorkspaces()
        assertEquals(snapshot, store.state.value.workspaceSnapshot)
        assertNull(store.state.value.workspaceIssue)
    }

    @Test
    fun created_appliesItsSnapshotAndMutationsRefreshWithoutPush() = runTest {
        val host = FakeHost()
        val store = store(host)
        store.launch()

        val renamed = snapshot.copy(hostName = "Renamed")
        host.workspaceAnswer = { request ->
            when (request) {
                is WorkspaceRequest.Create -> WorkspaceResponse.Created("W2", renamed)
                is WorkspaceRequest.ShipPR -> WorkspaceResponse.InputDelivered
                else -> WorkspaceResponse.Snapshot(snapshot)
            }
        }
        val created = store.createWorkspace(
            WorkspaceCreateSpec(WorkspaceWireTest.U1, WorkspaceCreateMode.AGENT, WorkspaceTarget.Repository("RP1"))
        )
        assertEquals("W2", (created as WorkspaceResponse.Created).workspaceID)
        assertEquals(renamed, store.state.value.workspaceSnapshot)

        val before = host.workspaceRequests.count { it == WorkspaceRequest.Snapshot }
        store.shipPR("W1", "abc")
        runCurrent()
        assertEquals(before + 1, host.workspaceRequests.count { it == WorkspaceRequest.Snapshot })
        assertEquals(snapshot, store.state.value.workspaceSnapshot)
    }

    @Test
    fun workspacesPush_dedupesBySequenceAndResetsOnNewEpoch() = runTest {
        val host = FakeHost(supportsPush = true)
        val store = store(host)
        store.launch()
        runCurrent()

        fun push(epoch: String, sequence: Long, name: String) = MobileChatPush(
            epoch, sequence, MobileChatPush.Topic.WORKSPACES,
            MobileChatResponse.Workspace(WorkspaceResponse.Snapshot(snapshot.copy(hostName = name)))
        )
        suspend fun deliver(push: MobileChatPush) {
            host.pushes.send(push)
            runCurrent()
        }

        deliver(push("E1", 5, "five"))
        assertTrue(store.state.value.streaming)
        assertEquals("five", store.state.value.workspaceSnapshot?.hostName)

        deliver(push("E1", 5, "replayed"))
        assertEquals("five", store.state.value.workspaceSnapshot?.hostName)
        deliver(push("E1", 4, "older"))
        assertEquals("five", store.state.value.workspaceSnapshot?.hostName)
        deliver(push("E1", 6, "six"))
        assertEquals("six", store.state.value.workspaceSnapshot?.hostName)

        // The host relaunched: its sequence restarts.
        deliver(push("E2", 1, "relaunched"))
        assertEquals("relaunched", store.state.value.workspaceSnapshot?.hostName)

        // A heartbeat and a global frame leave workspaces alone.
        deliver(MobileChatPush("E2", 9, null, null))
        assertEquals("relaunched", store.state.value.workspaceSnapshot?.hostName)

        deliver(
            MobileChatPush(
                "E2", 10, MobileChatPush.Topic.WORKSPACES,
                MobileChatResponse.Workspace(WorkspaceResponse.Failure(WorkspaceIssue.DISABLED))
            )
        )
        assertNull(store.state.value.workspaceSnapshot)
        assertEquals(WorkspaceIssue.DISABLED, store.state.value.workspaceIssue)
    }

    @Test
    fun fallbackPoll_refreshesEveryFiveSecondsWithoutPush() = runTest {
        val host = FakeHost(supportsPush = false)
        val store = store(host)
        store.launch()
        val afterLaunch = host.workspaceRequests.size

        advanceTimeBy(CompanionStore.WORKSPACE_POLL_MS + 1)
        assertEquals(afterLaunch + 1, host.workspaceRequests.size)
        advanceTimeBy(CompanionStore.WORKSPACE_POLL_MS)
        assertEquals(afterLaunch + 2, host.workspaceRequests.size)

        val changed = snapshot.copy(hostName = "Polled")
        host.workspaceAnswer = { WorkspaceResponse.Snapshot(changed) }
        advanceTimeBy(CompanionStore.WORKSPACE_POLL_MS)
        assertEquals(changed, store.state.value.workspaceSnapshot)

        // Backgrounding stops the poll.
        store.suspendTransport()
        val suspended = host.workspaceRequests.size
        advanceTimeBy(CompanionStore.WORKSPACE_POLL_MS * 3)
        assertEquals(suspended, host.workspaceRequests.size)
    }

    @Test
    fun fallbackPoll_pausesWhilePushStreamIsLive() = runTest {
        val host = FakeHost(supportsPush = true)
        val store = store(host)
        store.launch()
        runCurrent()
        host.pushes.send(MobileChatPush("E1", 1, null, null))
        runCurrent()
        assertTrue(store.state.value.streaming)

        val before = host.workspaceRequests.size
        advanceTimeBy(CompanionStore.WORKSPACE_POLL_MS * 2 + 1)
        assertEquals(before, host.workspaceRequests.size)
    }

    @Test
    fun terminalInput_routesThroughWorkspacesWhenSupported() = runTest {
        val host = FakeHost()
        host.workspaceAnswer = { WorkspaceResponse.InputDelivered }
        val store = store(host)
        store.launch()

        val key = LiveTerminalInput.Key(LiveTerminalKey.ENTER)
        assertEquals(WorkspaceResponse.InputDelivered, store.sendWorkspaceInput("W1", "S1", key, promptID = "PR1"))
        val sent = host.workspaceRequests.last() as WorkspaceRequest.Input
        assertEquals("W1", sent.workspaceID)
        assertEquals("S1", sent.surfaceID)
        assertEquals(key, sent.input)
        assertEquals("PR1", sent.promptID)
        assertTrue(host.requests.none { it is MobileChatRequest.Global && it.request is GlobalChatRequest.TerminalInput })
    }

    @Test
    fun terminalInput_fallsBackToGlobalChatOnOlderHosts() = runTest {
        val host = FakeHost(supportsWorkspaces = false)
        val store = store(host)
        store.launch()

        host.globalAnswer = GlobalChatResponse.LiveTerminal(LiveTerminalFrame.Heartbeat)
        val text = LiveTerminalInput.Text("ls\r")
        assertEquals(WorkspaceResponse.InputDelivered, store.sendWorkspaceInput("W1", "S1", text))
        val sent = host.requests.filterIsInstance<MobileChatRequest.Global>().last().request
        assertTrue(sent is GlobalChatRequest.TerminalInput)
        assertEquals(text, (sent as GlobalChatRequest.TerminalInput).input)

        host.globalAnswer = GlobalChatResponse.Failure(GlobalChatIssue.STALE)
        assertEquals(WorkspaceResponse.Failure(WorkspaceIssue.STALE), store.sendWorkspaceInput("W1", "S1", text))
        assertTrue(host.workspaceRequests.isEmpty())
    }

    @Test
    fun forget_clearsWorkspaceState() = runTest {
        val host = FakeHost()
        val store = store(host)
        store.launch()
        assertNotNull(store.state.value.workspaceSnapshot)

        store.forgetMac()
        assertNull(store.state.value.workspaceSnapshot)
        assertFalse(store.state.value.supportsWorkspaces)
        assertEquals(ConnectionState.Unpaired(null), store.state.value.connection)
    }

    @Test
    fun searchAndPreview_returnTheirAnswersWithoutTouchingState() = runTest {
        val host = FakeHost()
        val store = store(host)
        store.launch()
        host.workspaceAnswer = { request ->
            when (request) {
                is WorkspaceRequest.SearchRepositories -> WorkspaceResponse.Repositories(listOf(WorkspaceWireTest.REPOSITORY))
                else -> WorkspaceResponse.Failure(WorkspaceIssue.GH_UNAVAILABLE)
            }
        }
        val found = store.searchRepositories("pro") as WorkspaceResponse.Repositories
        assertEquals("RP1", found.repositories.single().id)
        assertEquals(WorkspaceResponse.Failure(WorkspaceIssue.GH_UNAVAILABLE), store.inspectGitHubRepo("o/n"))
        assertEquals(snapshot, store.state.value.workspaceSnapshot)
        assertNull(store.state.value.workspaceIssue)
    }
}
