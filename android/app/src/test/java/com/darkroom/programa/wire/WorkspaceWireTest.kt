package com.darkroom.programa.wire

import kotlinx.serialization.KSerializer
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Every JSON literal here is what Swift's synthesized `Codable` writes for the same value in
 * `MobileChat/WorkspaceWire.swift` (Swift escapes "/" as "\/"; fixtures that compare bytes avoid slashes).
 */
class WorkspaceWireTest {
    private val json = MobileChatWire.json

    private fun <T> assertWire(serializer: KSerializer<T>, value: T, expected: String) {
        assertEquals(expected, json.encodeToString(serializer, value))
        assertEquals(value, json.decodeFromString(serializer, expected))
    }

    private fun assertRequest(value: WorkspaceRequest, expected: String) =
        assertWire(WorkspaceRequest.serializer(), value, expected)

    @Test
    fun workspaceRequest_everyCaseMatchesSwiftCodable() {
        assertRequest(WorkspaceRequest.Snapshot, """{"snapshot":{}}""")
        assertRequest(
            WorkspaceRequest.Create(
                WorkspaceCreateSpec(
                    id = U1,
                    mode = WorkspaceCreateMode.WORKTREE_AGENT,
                    target = WorkspaceTarget.Repository(U2),
                    title = "Fix",
                    branch = "fix-x",
                    baseBranch = "main",
                    provider = GlobalChatProvider.CLAUDE,
                    prompt = "Go"
                )
            ),
            """{"create":{"_0":{"id":"$U1","mode":"worktreeAgent","target":{"repository":{"id":"$U2"}},""" +
                """"title":"Fix","branch":"fix-x","baseBranch":"main","provider":"claude","prompt":"Go"}}}"""
        )
        assertRequest(
            WorkspaceRequest.Create(
                WorkspaceCreateSpec(U1, WorkspaceCreateMode.TERMINAL, WorkspaceTarget.WorkspaceRepo(U2), layout = "dev", command = "ls")
            ),
            """{"create":{"_0":{"id":"$U1","mode":"terminal","target":{"workspaceRepo":{"workspaceID":"$U2"}},""" +
                """"layout":"dev","command":"ls"}}}"""
        )
        assertRequest(
            WorkspaceRequest.Create(WorkspaceCreateSpec(U1, WorkspaceCreateMode.AGENT, WorkspaceTarget.Path("code"))),
            """{"create":{"_0":{"id":"$U1","mode":"agent","target":{"path":{"_0":"code"}}}}}"""
        )
        assertRequest(WorkspaceRequest.InspectGitHubRepo("darkroom.programa"), """{"inspectGitHubRepo":{"slug":"darkroom.programa"}}""")
        assertRequest(
            WorkspaceRequest.CloneAndCreate(
                WorkspaceCloneSpec(U1, slug = "o-n", destination = "n", mode = WorkspaceCreateMode.WORKTREE_TERMINAL, command = "ls")
            ),
            """{"cloneAndCreate":{"_0":{"id":"$U1","slug":"o-n","destination":"n","mode":"worktreeTerminal","command":"ls"}}}"""
        )
        assertRequest(WorkspaceRequest.Rename(U2, "New"), """{"rename":{"workspaceID":"$U2","title":"New"}}""")
        assertRequest(WorkspaceRequest.Close(U2), """{"close":{"workspaceID":"$U2"}}""")
        assertRequest(
            WorkspaceRequest.CreatePane(WorkspacePaneCreateSpec(U1, U2, PaneSplitDirection.RIGHT, provider = GlobalChatProvider.CODEX)),
            """{"createPane":{"_0":{"id":"$U1","workspaceID":"$U2","direction":"right","provider":"codex"}}}"""
        )
        assertRequest(
            WorkspaceRequest.CreatePane(WorkspacePaneCreateSpec(U1, U2, PaneSplitDirection.TAB, command = "top")),
            """{"createPane":{"_0":{"id":"$U1","workspaceID":"$U2","direction":"tab","command":"top"}}}"""
        )
        assertRequest(WorkspaceRequest.ClosePane(U2, U3), """{"closePane":{"workspaceID":"$U2","surfaceID":"$U3"}}""")
        assertRequest(WorkspaceRequest.Terminal(U2, U3), """{"terminal":{"workspaceID":"$U2","surfaceID":"$U3"}}""")
        assertRequest(
            WorkspaceRequest.Terminal(U2, U3, promptID = U4),
            """{"terminal":{"workspaceID":"$U2","surfaceID":"$U3","promptID":"$U4"}}"""
        )
        assertRequest(
            WorkspaceRequest.Input(U2, U3, LiveTerminalInput.Key(LiveTerminalKey.ENTER), U1, promptID = U4),
            """{"input":{"workspaceID":"$U2","surfaceID":"$U3","input":{"key":{"_0":"enter"}},"id":"$U1","promptID":"$U4"}}"""
        )
        assertRequest(
            WorkspaceRequest.Input(U2, U3, LiveTerminalInput.Text("ls\r"), U1),
            """{"input":{"workspaceID":"$U2","surfaceID":"$U3","input":{"text":{"_0":"ls\r"}},"id":"$U1"}}"""
        )
        assertRequest(WorkspaceRequest.AnswerPrompt(U4, true), """{"answerPrompt":{"promptID":"$U4","allow":true}}""")
        assertRequest(WorkspaceRequest.PickPrompt(U4, 2), """{"pickPrompt":{"promptID":"$U4","number":2}}""")
        assertRequest(WorkspaceRequest.ChooseAsk(U5, 1), """{"chooseAsk":{"cardID":"$U5","option":1}}""")
        assertRequest(WorkspaceRequest.ShipPR(U2, "abc123"), """{"shipPR":{"workspaceID":"$U2","headSHA":"abc123"}}""")
        assertRequest(WorkspaceRequest.ScheduleUsageLimitResume(U5), """{"scheduleUsageLimitResume":{"actionID":"$U5"}}""")
        assertRequest(WorkspaceRequest.DismissAttention(U5), """{"dismissAttention":{"id":"$U5"}}""")
        assertRequest(WorkspaceRequest.Diff(U2, U3), """{"diff":{"workspaceID":"$U2","surfaceID":"$U3"}}""")
        assertRequest(
            WorkspaceRequest.ReviewComment(U2, U3, "a.kt", 3, 4, "hi"),
            """{"reviewComment":{"workspaceID":"$U2","surfaceID":"$U3","filePath":"a.kt","startLine":3,"endLine":4,"text":"hi"}}"""
        )
        assertRequest(
            WorkspaceRequest.ReviewRemoveComment(U2, U3, U5),
            """{"reviewRemoveComment":{"workspaceID":"$U2","surfaceID":"$U3","commentID":"$U5"}}"""
        )
        assertRequest(WorkspaceRequest.ReviewSend(U2, U3), """{"reviewSend":{"workspaceID":"$U2","surfaceID":"$U3"}}""")
        assertRequest(
            WorkspaceRequest.AskToFix(U2, U3, "a.kt"),
            """{"askToFix":{"workspaceID":"$U2","surfaceID":"$U3","filePath":"a.kt"}}"""
        )
        assertRequest(
            WorkspaceRequest.RevertFile(U2, U3, "a.kt", "r1"),
            """{"revertFile":{"workspaceID":"$U2","surfaceID":"$U3","filePath":"a.kt","revision":"r1"}}"""
        )
        assertRequest(WorkspaceRequest.StopPort(U2, 4242), """{"stopPort":{"workspaceID":"$U2","pid":4242}}""")
        assertRequest(WorkspaceRequest.SearchRepositories("pro"), """{"searchRepositories":{"query":"pro"}}""")
    }

    @Test
    fun reviewActionsReturnTheWorktreeOfTheDisplayedDiff() {
        val id = "0123456789abcdef0123456789abcdef"
        val response = json.decodeFromString(
            WorkspaceResponse.serializer(),
            """{"diff":{"_0":{"workspaceID":"$U2","surfaceID":"$U3","files":[],"omittedFiles":0,"worktree":"$id"}}}"""
        ) as WorkspaceResponse.Diff
        val tree = response.diff.worktree
        assertEquals(id, tree)
        assertRequest(
            WorkspaceRequest.ReviewComment(U2, U3, "a.kt", 3, 4, "hi", tree),
            """{"reviewComment":{"workspaceID":"$U2","surfaceID":"$U3","filePath":"a.kt","startLine":3,"endLine":4,"text":"hi","worktree":"$id"}}"""
        )
        assertRequest(
            WorkspaceRequest.ReviewRemoveComment(U2, U3, U5, tree),
            """{"reviewRemoveComment":{"workspaceID":"$U2","surfaceID":"$U3","commentID":"$U5","worktree":"$id"}}"""
        )
        assertRequest(
            WorkspaceRequest.ReviewSend(U2, U3, tree),
            """{"reviewSend":{"workspaceID":"$U2","surfaceID":"$U3","worktree":"$id"}}"""
        )
        assertRequest(
            WorkspaceRequest.AskToFix(U2, U3, "a.kt", tree),
            """{"askToFix":{"workspaceID":"$U2","surfaceID":"$U3","filePath":"a.kt","worktree":"$id"}}"""
        )
        assertRequest(
            WorkspaceRequest.RevertFile(U2, U3, "a.kt", "r1", tree),
            """{"revertFile":{"workspaceID":"$U2","surfaceID":"$U3","filePath":"a.kt","revision":"r1","worktree":"$id"}}"""
        )
    }

    @Test
    fun mobileChatEnvelope_wrapsWorkspaceRequestsAndResponses() {
        assertWire(
            MobileChatRequest.serializer(),
            MobileChatRequest.Workspace(WorkspaceRequest.Snapshot),
            """{"workspace":{"_0":{"snapshot":{}}}}"""
        )
        assertWire(
            MobileChatResponse.serializer(),
            MobileChatResponse.Workspace(WorkspaceResponse.InputDelivered),
            """{"workspace":{"_0":{"inputDelivered":{}}}}"""
        )
        assertWire(
            MobileChatResponse.serializer(),
            MobileChatResponse.Workspace(WorkspaceResponse.Failure(WorkspaceIssue.READ_ONLY)),
            """{"workspace":{"_0":{"failure":{"_0":"readOnly"}}}}"""
        )
        assertWire(
            MobileChatPush.serializer(),
            MobileChatPush(U1, 7, MobileChatPush.Topic.WORKSPACES, MobileChatResponse.Workspace(WorkspaceResponse.Snapshot(SNAPSHOT))),
            """{"epoch":"$U1","sequence":7,"topic":"workspaces","response":{"workspace":{"_0":{"snapshot":{"_0":$SNAPSHOT_JSON}}}}}"""
        )
    }

    @Test
    fun workspaceResponse_everyCaseMatchesSwiftCodable() {
        val serializer = WorkspaceResponse.serializer()
        assertWire(serializer, WorkspaceResponse.Snapshot(SNAPSHOT), """{"snapshot":{"_0":$SNAPSHOT_JSON}}""")
        assertWire(
            serializer,
            WorkspaceResponse.Created(U2, SNAPSHOT),
            """{"created":{"workspaceID":"$U2","snapshot":$SNAPSHOT_JSON}}"""
        )
        assertWire(
            serializer,
            WorkspaceResponse.GithubPreview(
                GitHubRepoPreview("o-n", GlobalChatTaskProposal.Visibility.PRIVATE, isFork = true, existingPath = "n", cloneDestination = "n2")
            ),
            """{"githubPreview":{"_0":{"slug":"o-n","visibility":"PRIVATE","isFork":true,"existingPath":"n","cloneDestination":"n2"}}}"""
        )
        assertWire(
            serializer,
            WorkspaceResponse.Repositories(listOf(REPOSITORY)),
            """{"repositories":{"_0":[$REPOSITORY_JSON]}}"""
        )
        assertWire(
            serializer,
            WorkspaceResponse.Terminal(GlobalChatTerminal(U2, U3, "zsh", "ok", cutOff = false)),
            """{"terminal":{"_0":{"workspaceID":"$U2","surfaceID":"$U3","title":"zsh","text":"ok","cutOff":false}}}"""
        )
        assertWire(
            serializer,
            WorkspaceResponse.Diff(GlobalChatDiff(U2, U3, files = emptyList(), omittedFiles = 0)),
            """{"diff":{"_0":{"workspaceID":"$U2","surfaceID":"$U3","files":[],"omittedFiles":0}}}"""
        )
        assertWire(serializer, WorkspaceResponse.InputDelivered, """{"inputDelivered":{}}""")
        WorkspaceIssue.entries.forEach { issue ->
            assertWire(serializer, WorkspaceResponse.Failure(issue), """{"failure":{"_0":"${issue.wireValue}"}}""")
        }
    }

    @Test
    fun workspaceSnapshot_decodesSwiftPayloadWithEscapedSlashesAndOmittedOptionals() {
        val swift = """
            {"hostName":"Studio","hostPlatform":"windows","capabilities":$CAPABILITIES_JSON,
             "workspaces":[{"id":"W1","title":"Docs","directory":"\/Users\/me\/docs","isWorktree":false,
               "isPinned":true,"unreadCount":0,"pullRequest":{"number":3,"label":"#3","status":"draft",
               "checks":"pending","url":"https:\/\/github.com\/o\/n\/pull\/3","canShip":false},"ports":[],"surfaces":[]}],
             "repositories":[],"layouts":[],"attention":[],"artifacts":[]}
        """.trimIndent()
        val snapshot = json.decodeFromString(WorkspaceSnapshot.serializer(), swift)
        assertEquals(RemoteHostPlatform.WINDOWS, snapshot.hostPlatform)
        val workspace = snapshot.workspaces.single()
        assertEquals("/Users/me/docs", workspace.directory)
        assertTrue(workspace.isPinned)
        assertNull(workspace.gitBranch)
        assertEquals("https://github.com/o/n/pull/3", workspace.pullRequest?.url)
        assertEquals(RemotePullRequest.Status.DRAFT, workspace.pullRequest?.status)
    }

    @Test
    fun workspaceSnapshot_unknownFutureValuesDegradeInsteadOfFailing() {
        val future = SNAPSHOT_JSON
            .replace("\"hostPlatform\":\"macos\"", "\"hostPlatform\":\"linux\"")
            .replace("\"checks\":\"pass\"", "\"checks\":\"neutral\"")
            .replace("\"source\":\"configured\"", "\"source\":\"cloud\"")
            .replace("\"activity\":\"blocked\"", "\"activity\":\"sleeping\"")
            .replace("\"attention\":[", """"attention":[{"id":"A9","kind":"deploy","workspaceID":"W1","workspaceTitle":"x","date":1.5},""")
        val snapshot = json.decodeFromString(WorkspaceSnapshot.serializer(), future)
        assertEquals(RemoteHostPlatform.MACOS, snapshot.hostPlatform)
        assertEquals(RemotePullRequest.Checks.UNKNOWN, snapshot.workspaces.single().pullRequest?.checks)
        assertEquals(RemoteRepository.Source.DISCOVERED, snapshot.repositories.single().source)
        assertNull(snapshot.workspaces.single().surfaces.single().activity)
        assertEquals(listOf("A1"), snapshot.attention.map { it.id })

        val unknownIssue = json.decodeFromString(WorkspaceResponse.serializer(), """{"failure":{"_0":"quota"}}""")
        assertEquals(WorkspaceResponse.Failure(WorkspaceIssue.UNAVAILABLE), unknownIssue)
        val unknownCase = json.decodeFromString(WorkspaceResponse.serializer(), """{"teleport":{}}""")
        assertEquals(WorkspaceResponse.Failure(WorkspaceIssue.UNAVAILABLE), unknownCase)
        val unknownTopic = json.decodeFromString(MobileChatPush.serializer(), """{"epoch":"E","sequence":3,"topic":"calendar"}""")
        assertNull(unknownTopic.topic)
    }

    @Test
    fun mobileChatSnapshot_supportsWorkspacesIsOptional() {
        val legacy = json.decodeFromString(MobileChatSnapshot.serializer(), """{"repositories":[],"jobs":[]}""")
        assertNull(legacy.supportsWorkspaces)
        val current = json.decodeFromString(
            MobileChatSnapshot.serializer(),
            """{"repositories":[],"jobs":[],"supportsGlobalChat":false,"supportsWorkspaces":true}"""
        )
        assertEquals(true, current.supportsWorkspaces)
        assertEquals(
            """{"repositories":[],"jobs":[],"supportsWorkspaces":true}""",
            json.encodeToString(MobileChatSnapshot.serializer(), MobileChatSnapshot(emptyList(), emptyList(), supportsWorkspaces = true))
        )
    }

    @Test
    fun createMode_mapsAgentAndIsolationChoices() {
        assertEquals(WorkspaceCreateMode.WORKTREE_AGENT, WorkspaceCreateMode.of(agent = true, worktree = true))
        assertEquals(WorkspaceCreateMode.AGENT, WorkspaceCreateMode.of(agent = true, worktree = false))
        assertEquals(WorkspaceCreateMode.WORKTREE_TERMINAL, WorkspaceCreateMode.of(agent = false, worktree = true))
        assertEquals(WorkspaceCreateMode.TERMINAL, WorkspaceCreateMode.of(agent = false, worktree = false))
        assertTrue(WorkspaceCreateMode.WORKTREE_TERMINAL.usesWorktree)
        assertFalse(WorkspaceCreateMode.WORKTREE_TERMINAL.launchesAgent)
        assertEquals("3000:42", PORT.id)
    }

    companion object {
        const val U1 = "11111111-1111-1111-1111-111111111111"
        const val U2 = "22222222-2222-2222-2222-222222222222"
        const val U3 = "33333333-3333-3333-3333-333333333333"
        const val U4 = "44444444-4444-4444-4444-444444444444"
        const val U5 = "55555555-5555-5555-5555-555555555555"

        val CAPABILITIES = WorkspaceCapabilities(
            canView = true, canControl = true, canCreate = true, canCloneGitHub = false,
            canUseGlobalChat = false, canDiff = true, canDiffActions = true, canManagePanes = true,
            canManagePorts = true, supportsPush = true, supportsLiveTerminal = true
        )
        const val CAPABILITIES_JSON =
            """{"canView":true,"canControl":true,"canCreate":true,"canCloneGitHub":false,"canUseGlobalChat":false,""" +
                """"canDiff":true,"canDiffActions":true,"canManagePanes":true,"canManagePorts":true,"supportsPush":true,""" +
                """"supportsLiveTerminal":true}"""

        val PROMPT = GlobalChatPrompt("PR1", GlobalChatPrompt.Kind.PERMISSION, "Permission to run: ls", date = 1.5)
        const val PROMPT_JSON = """{"id":"PR1","kind":"permission","text":"Permission to run: ls","date":1.5}"""
        val PORT = RemotePort(3000, 42, "node")
        val PULL_REQUEST = RemotePullRequest(
            12, "#12", RemotePullRequest.Status.OPEN, RemotePullRequest.Checks.PASS,
            headSHA = "abc", surfaceID = "S1", canShip = true
        )
        val REPOSITORY = RemoteRepository("RP1", "programa", "code", RemoteRepository.Source.CONFIGURED, "main")
        const val REPOSITORY_JSON =
            """{"id":"RP1","name":"programa","displayPath":"code","source":"configured","defaultBranch":"main"}"""

        val SNAPSHOT = WorkspaceSnapshot(
            hostName = "Studio",
            hostPlatform = RemoteHostPlatform.MACOS,
            capabilities = CAPABILITIES,
            workspaces = listOf(
                RemoteWorkspace(
                    id = "W1", referenceID = "R9", title = "Programa", directory = "programa", repoRoot = "programa",
                    gitBranch = "feat-x", isWorktree = true, unreadCount = 2, pullRequest = PULL_REQUEST,
                    ports = listOf(PORT),
                    surfaces = listOf(
                        RemoteSurface(
                            "S1", paneID = "P1", title = "claude", provider = GlobalChatProvider.CLAUDE,
                            activity = MobileChatWorkspace.Activity.BLOCKED, prompt = PROMPT, seatName = "lead", isFocused = true
                        )
                    )
                )
            ),
            repositories = listOf(REPOSITORY),
            layouts = listOf("dev"),
            attention = listOf(
                WorkspaceAttentionItem(
                    "A1", WorkspaceAttentionItem.Kind.PROMPT, "W1", surfaceID = "S1", workspaceTitle = "Programa",
                    surfaceTitle = "claude", date = 2.5, prompt = PROMPT
                )
            )
        )
        const val SNAPSHOT_JSON =
            """{"hostName":"Studio","hostPlatform":"macos","capabilities":$CAPABILITIES_JSON,"workspaces":[""" +
                """{"id":"W1","referenceID":"R9","title":"Programa","directory":"programa","repoRoot":"programa",""" +
                """"gitBranch":"feat-x","isWorktree":true,"isPinned":false,"unreadCount":2,"pullRequest":{"number":12,""" +
                """"label":"#12","status":"open","checks":"pass","headSHA":"abc","surfaceID":"S1","canShip":true},""" +
                """"ports":[{"port":3000,"pid":42,"process":"node"}],"surfaces":[{"id":"S1","paneID":"P1","title":"claude",""" +
                """"provider":"claude","activity":"blocked","prompt":$PROMPT_JSON,"seatName":"lead","isFocused":true}]}],""" +
                """"repositories":[$REPOSITORY_JSON],"layouts":["dev"],"attention":[{"id":"A1","kind":"prompt",""" +
                """"workspaceID":"W1","surfaceID":"S1","workspaceTitle":"Programa","surfaceTitle":"claude","date":2.5,""" +
                """"prompt":$PROMPT_JSON}],"artifacts":[]}"""
    }
}
