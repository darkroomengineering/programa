@file:OptIn(ExperimentalSerializationApi::class)

package com.darkroom.programa.wire

import kotlinx.serialization.EncodeDefault
import kotlinx.serialization.ExperimentalSerializationApi
import kotlinx.serialization.KSerializer
import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import kotlinx.serialization.SerializationException
import kotlinx.serialization.builtins.ListSerializer
import kotlinx.serialization.descriptors.PrimitiveKind
import kotlinx.serialization.descriptors.PrimitiveSerialDescriptor
import kotlinx.serialization.descriptors.SerialDescriptor
import kotlinx.serialization.descriptors.buildClassSerialDescriptor
import kotlinx.serialization.encoding.Decoder
import kotlinx.serialization.encoding.Encoder
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonDecoder
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonEncoder
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.put

/*
 * First-class workspace management wire contract, mirroring `MobileChat/WorkspaceWire.swift`.
 * Every enum uses Swift's synthesized `Codable` layout: `{"case":{labeled fields}}`, or
 * `{"case":{"_0":payload}}` for a single unlabeled payload. Non-optional Swift fields that carry a
 * default (`isWorktree`, `ports`, ...) are always encoded by Swift, so they are always encoded here too.
 */

/** A string-backed enum whose unknown values decode as [fallback] instead of failing the whole frame. */
internal open class FallbackEnumSerializer<E : Enum<E>>(
    serialName: String,
    private val entries: List<E>,
    private val wireValue: (E) -> String,
    private val fallback: E
) : KSerializer<E> {
    override val descriptor: SerialDescriptor = PrimitiveSerialDescriptor(serialName, PrimitiveKind.STRING)
    override fun serialize(encoder: Encoder, value: E) = encoder.encodeString(wireValue(value))
    override fun deserialize(decoder: Decoder): E {
        val raw = decoder.decodeString()
        return entries.firstOrNull { wireValue(it) == raw } ?: fallback
    }
}

/** A list that drops elements this build cannot decode (a new attention kind, say) instead of failing. */
internal open class LenientListSerializer<T>(private val element: KSerializer<T>) : KSerializer<List<T>> {
    private val strict = ListSerializer(element)
    override val descriptor: SerialDescriptor = strict.descriptor
    override fun serialize(encoder: Encoder, value: List<T>) = strict.serialize(encoder, value)
    override fun deserialize(decoder: Decoder): List<T> {
        val json = decoder as? JsonDecoder ?: return strict.deserialize(decoder)
        val array = json.decodeJsonElement() as? JsonArray ?: throw SerializationException("Expected array")
        return array.mapNotNull { runCatching { json.json.decodeFromJsonElement(element, it) }.getOrNull() }
    }
}

@Serializable(with = RemoteHostPlatformSerializer::class)
enum class RemoteHostPlatform(val wireValue: String, val title: String) {
    MACOS("macos", "macOS"),
    WINDOWS("windows", "Windows")
}

internal object RemoteHostPlatformSerializer : FallbackEnumSerializer<RemoteHostPlatform>(
    "RemoteHostPlatform", RemoteHostPlatform.entries, { it.wireValue }, RemoteHostPlatform.MACOS
)

@Serializable
data class WorkspaceCapabilities(
    val canView: Boolean,
    val canControl: Boolean,
    val canCreate: Boolean,
    val canCloneGitHub: Boolean,
    val canUseGlobalChat: Boolean,
    val canDiff: Boolean,
    val canDiffActions: Boolean,
    val canManagePanes: Boolean,
    val canManagePorts: Boolean,
    val supportsPush: Boolean,
    val supportsLiveTerminal: Boolean
) {
    companion object {
        val NONE = WorkspaceCapabilities(
            canView = false, canControl = false, canCreate = false, canCloneGitHub = false,
            canUseGlobalChat = false, canDiff = false, canDiffActions = false, canManagePanes = false,
            canManagePorts = false, supportsPush = false, supportsLiveTerminal = false
        )
    }
}

@Serializable
data class RemotePort(
    val port: Int,
    val pid: Int,
    val process: String
) {
    val id: String get() = "$port:$pid"
}

@Serializable
data class RemotePullRequest(
    val number: Int,
    val label: String,
    val status: Status,
    val checks: Checks,
    val headSHA: String? = null,
    val url: String? = null,
    val surfaceID: String? = null,
    @EncodeDefault val canShip: Boolean = false
) {
    @Serializable(with = StatusSerializer::class)
    enum class Status(val wireValue: String) { OPEN("open"), DRAFT("draft"), MERGED("merged"), CLOSED("closed") }

    @Serializable(with = ChecksSerializer::class)
    enum class Checks(val wireValue: String) { PENDING("pending"), PASS("pass"), FAIL("fail"), UNKNOWN("unknown") }

    internal object StatusSerializer : FallbackEnumSerializer<Status>(
        "RemotePullRequest.Status", Status.entries, { it.wireValue }, Status.OPEN
    )

    internal object ChecksSerializer : FallbackEnumSerializer<Checks>(
        "RemotePullRequest.Checks", Checks.entries, { it.wireValue }, Checks.UNKNOWN
    )
}

@Serializable
data class RemoteSurface(
    val id: String,
    val paneID: String? = null,
    val title: String,
    val provider: GlobalChatProvider? = null,
    val activity: MobileChatWorkspace.Activity? = null,
    val prompt: GlobalChatPrompt? = null,
    val seatName: String? = null,
    val seatRole: String? = null,
    @EncodeDefault val isFocused: Boolean = false
)

@Serializable
data class RemoteWorkspace(
    val id: String,
    val referenceID: String? = null,
    val title: String,
    val directory: String? = null,
    val repoRoot: String? = null,
    val gitBranch: String? = null,
    @EncodeDefault val isWorktree: Boolean = false,
    @EncodeDefault val isPinned: Boolean = false,
    @EncodeDefault val unreadCount: Int = 0,
    val pullRequest: RemotePullRequest? = null,
    @EncodeDefault val ports: List<RemotePort> = emptyList(),
    val surfaces: List<RemoteSurface>
)

@Serializable
data class RemoteRepository(
    val id: String,
    val name: String,
    val displayPath: String,
    val source: Source,
    val defaultBranch: String? = null
) {
    @Serializable(with = SourceSerializer::class)
    enum class Source(val wireValue: String) {
        CONFIGURED("configured"),
        OPEN_WORKSPACE("openWorkspace"),
        DISCOVERED("discovered")
    }

    internal object SourceSerializer : FallbackEnumSerializer<Source>(
        "RemoteRepository.Source", Source.entries, { it.wireValue }, Source.DISCOVERED
    )
}

@Serializable
data class WorkspaceAttentionItem(
    val id: String,
    val kind: Kind,
    val workspaceID: String,
    val surfaceID: String? = null,
    val workspaceTitle: String,
    val surfaceTitle: String? = null,
    val date: Double,
    val prompt: GlobalChatPrompt? = null,
    val ask: GlobalChatAsk? = null,
    val usageLimit: GlobalChatUsageLimit? = null,
    val pullRequest: RemotePullRequest? = null
) {
    /** Strict: an attention kind this build does not know drops the item (see [AttentionListSerializer]). */
    @Serializable
    enum class Kind {
        @SerialName("prompt") PROMPT,
        @SerialName("ask") ASK,
        @SerialName("usageLimit") USAGE_LIMIT,
        @SerialName("readyPR") READY_PR
    }
}

internal object AttentionListSerializer : LenientListSerializer<WorkspaceAttentionItem>(WorkspaceAttentionItem.serializer())
internal object RemoteWorkspaceListSerializer : LenientListSerializer<RemoteWorkspace>(RemoteWorkspace.serializer())
internal object RemoteRepositoryListSerializer : LenientListSerializer<RemoteRepository>(RemoteRepository.serializer())

@Serializable
data class WorkspaceSnapshot(
    val hostName: String,
    val hostPlatform: RemoteHostPlatform,
    val capabilities: WorkspaceCapabilities,
    @Serializable(with = RemoteWorkspaceListSerializer::class) val workspaces: List<RemoteWorkspace>,
    @Serializable(with = RemoteRepositoryListSerializer::class) val repositories: List<RemoteRepository>,
    val layouts: List<String>,
    @Serializable(with = AttentionListSerializer::class) val attention: List<WorkspaceAttentionItem>,
    @EncodeDefault val artifacts: List<GlobalChatArtifactSummary> = emptyList()
)

@Serializable
enum class WorkspaceCreateMode {
    @SerialName("terminal") TERMINAL,
    @SerialName("agent") AGENT,
    @SerialName("worktreeTerminal") WORKTREE_TERMINAL,
    @SerialName("worktreeAgent") WORKTREE_AGENT;

    val usesWorktree: Boolean get() = this == WORKTREE_TERMINAL || this == WORKTREE_AGENT
    val launchesAgent: Boolean get() = this == AGENT || this == WORKTREE_AGENT

    companion object {
        fun of(agent: Boolean, worktree: Boolean): WorkspaceCreateMode = when {
            agent && worktree -> WORKTREE_AGENT
            agent -> AGENT
            worktree -> WORKTREE_TERMINAL
            else -> TERMINAL
        }
    }
}

@Serializable(with = WorkspaceTargetSerializer::class)
sealed interface WorkspaceTarget {
    data class Repository(val id: String) : WorkspaceTarget
    data class WorkspaceRepo(val workspaceID: String) : WorkspaceTarget
    data class Path(val path: String) : WorkspaceTarget
}

object WorkspaceTargetSerializer : KSerializer<WorkspaceTarget> {
    override val descriptor: SerialDescriptor = buildClassSerialDescriptor("WorkspaceTarget")

    override fun serialize(encoder: Encoder, value: WorkspaceTarget) {
        val json = encoder as? JsonEncoder ?: throw SerializationException("WorkspaceTarget only supports JSON")
        when (value) {
            is WorkspaceTarget.Repository -> json.encodeSwiftEnum("repository", buildJsonObject { put("id", value.id) })
            is WorkspaceTarget.WorkspaceRepo ->
                json.encodeSwiftEnum("workspaceRepo", buildJsonObject { put("workspaceID", value.workspaceID) })
            is WorkspaceTarget.Path -> json.encodeSwiftUnlabeledEnum("path", JsonPrimitive(value.path))
        }
    }

    override fun deserialize(decoder: Decoder): WorkspaceTarget {
        val json = decoder as? JsonDecoder ?: throw SerializationException("WorkspaceTarget only supports JSON")
        val (key, body) = json.decodeSwiftEnumEntry()
        return when (key) {
            "repository" -> WorkspaceTarget.Repository(body.requireString("id"))
            "workspaceRepo" -> WorkspaceTarget.WorkspaceRepo(body.requireString("workspaceID"))
            "path" -> WorkspaceTarget.Path((body.requireUnlabeled() as JsonPrimitive).content)
            else -> throw SerializationException("Unknown WorkspaceTarget case '$key'")
        }
    }
}

@Serializable
data class WorkspaceCreateSpec(
    val id: String,
    val mode: WorkspaceCreateMode,
    val target: WorkspaceTarget,
    val title: String? = null,
    val branch: String? = null,
    val baseBranch: String? = null,
    val layout: String? = null,
    val command: String? = null,
    val provider: GlobalChatProvider? = null,
    val prompt: String? = null
)

@Serializable
data class GitHubRepoPreview(
    val slug: String,
    val visibility: GlobalChatTaskProposal.Visibility,
    val isFork: Boolean,
    val existingPath: String? = null,
    val cloneDestination: String
)

@Serializable
data class WorkspaceCloneSpec(
    val id: String,
    val slug: String,
    val destination: String,
    val mode: WorkspaceCreateMode,
    val title: String? = null,
    val layout: String? = null,
    val command: String? = null,
    val provider: GlobalChatProvider? = null,
    val prompt: String? = null
)

@Serializable
enum class PaneSplitDirection {
    @SerialName("tab") TAB,
    @SerialName("right") RIGHT,
    @SerialName("down") DOWN
}

@Serializable
data class WorkspacePaneCreateSpec(
    val id: String,
    val workspaceID: String,
    val direction: PaneSplitDirection,
    val command: String? = null,
    val provider: GlobalChatProvider? = null,
    val prompt: String? = null
)

@Serializable(with = WorkspaceRequestSerializer::class)
sealed interface WorkspaceRequest {
    data object Snapshot : WorkspaceRequest
    data class Create(val spec: WorkspaceCreateSpec) : WorkspaceRequest
    data class InspectGitHubRepo(val slug: String) : WorkspaceRequest
    data class CloneAndCreate(val spec: WorkspaceCloneSpec) : WorkspaceRequest
    data class Rename(val workspaceID: String, val title: String) : WorkspaceRequest
    data class Close(val workspaceID: String) : WorkspaceRequest
    data class CreatePane(val spec: WorkspacePaneCreateSpec) : WorkspaceRequest
    data class ClosePane(val workspaceID: String, val surfaceID: String) : WorkspaceRequest
    data class Terminal(val workspaceID: String, val surfaceID: String, val promptID: String? = null) : WorkspaceRequest
    data class Input(
        val workspaceID: String,
        val surfaceID: String,
        val input: LiveTerminalInput,
        val id: String,
        val promptID: String? = null
    ) : WorkspaceRequest
    data class AnswerPrompt(val promptID: String, val allow: Boolean) : WorkspaceRequest
    data class PickPrompt(val promptID: String, val number: Int) : WorkspaceRequest
    data class ChooseAsk(val cardID: String, val option: Int) : WorkspaceRequest
    data class ShipPR(val workspaceID: String, val headSHA: String) : WorkspaceRequest
    data class ScheduleUsageLimitResume(val actionID: String) : WorkspaceRequest
    data class DismissAttention(val id: String) : WorkspaceRequest
    data class Diff(val workspaceID: String, val surfaceID: String) : WorkspaceRequest
    data class ReviewComment(
        val workspaceID: String,
        val surfaceID: String,
        val filePath: String,
        val startLine: Int,
        val endLine: Int,
        val text: String,
        val worktree: String? = null
    ) : WorkspaceRequest
    data class ReviewRemoveComment(
        val workspaceID: String,
        val surfaceID: String,
        val commentID: String,
        val worktree: String? = null
    ) : WorkspaceRequest
    data class ReviewSend(
        val workspaceID: String,
        val surfaceID: String,
        val worktree: String? = null
    ) : WorkspaceRequest
    data class AskToFix(
        val workspaceID: String,
        val surfaceID: String,
        val filePath: String,
        val worktree: String? = null
    ) : WorkspaceRequest
    data class RevertFile(
        val workspaceID: String,
        val surfaceID: String,
        val filePath: String,
        val revision: String,
        val worktree: String? = null
    ) : WorkspaceRequest
    data class StopPort(val workspaceID: String, val pid: Int) : WorkspaceRequest
    data class SearchRepositories(val query: String) : WorkspaceRequest
}

object WorkspaceRequestSerializer : KSerializer<WorkspaceRequest> {
    override val descriptor: SerialDescriptor = buildClassSerialDescriptor("WorkspaceRequest")

    override fun serialize(encoder: Encoder, value: WorkspaceRequest) {
        val enc = encoder as? JsonEncoder ?: throw SerializationException("WorkspaceRequest only supports JSON")
        val json = enc.json
        fun unlabeled(case: String, payload: JsonElement) = enc.encodeSwiftUnlabeledEnum(case, payload)
        fun labeled(case: String, body: JsonObject) = enc.encodeSwiftEnum(case, body)
        when (value) {
            WorkspaceRequest.Snapshot -> labeled("snapshot", JsonObject(emptyMap()))
            is WorkspaceRequest.Create ->
                unlabeled("create", json.encodeToJsonElement(WorkspaceCreateSpec.serializer(), value.spec))
            is WorkspaceRequest.InspectGitHubRepo -> labeled("inspectGitHubRepo", buildJsonObject { put("slug", value.slug) })
            is WorkspaceRequest.CloneAndCreate ->
                unlabeled("cloneAndCreate", json.encodeToJsonElement(WorkspaceCloneSpec.serializer(), value.spec))
            is WorkspaceRequest.Rename -> labeled("rename", buildJsonObject {
                put("workspaceID", value.workspaceID)
                put("title", value.title)
            })
            is WorkspaceRequest.Close -> labeled("close", buildJsonObject { put("workspaceID", value.workspaceID) })
            is WorkspaceRequest.CreatePane ->
                unlabeled("createPane", json.encodeToJsonElement(WorkspacePaneCreateSpec.serializer(), value.spec))
            is WorkspaceRequest.ClosePane -> labeled("closePane", buildJsonObject {
                put("workspaceID", value.workspaceID)
                put("surfaceID", value.surfaceID)
            })
            is WorkspaceRequest.Terminal -> labeled("terminal", buildJsonObject {
                put("workspaceID", value.workspaceID)
                put("surfaceID", value.surfaceID)
                value.promptID?.let { put("promptID", it) }
            })
            is WorkspaceRequest.Input -> labeled("input", buildJsonObject {
                put("workspaceID", value.workspaceID)
                put("surfaceID", value.surfaceID)
                put("input", json.encodeToJsonElement(LiveTerminalInput.serializer(), value.input))
                put("id", value.id)
                value.promptID?.let { put("promptID", it) }
            })
            is WorkspaceRequest.AnswerPrompt -> labeled("answerPrompt", buildJsonObject {
                put("promptID", value.promptID)
                put("allow", value.allow)
            })
            is WorkspaceRequest.PickPrompt -> labeled("pickPrompt", buildJsonObject {
                put("promptID", value.promptID)
                put("number", value.number)
            })
            is WorkspaceRequest.ChooseAsk -> labeled("chooseAsk", buildJsonObject {
                put("cardID", value.cardID)
                put("option", value.option)
            })
            is WorkspaceRequest.ShipPR -> labeled("shipPR", buildJsonObject {
                put("workspaceID", value.workspaceID)
                put("headSHA", value.headSHA)
            })
            is WorkspaceRequest.ScheduleUsageLimitResume ->
                labeled("scheduleUsageLimitResume", buildJsonObject { put("actionID", value.actionID) })
            is WorkspaceRequest.DismissAttention -> labeled("dismissAttention", buildJsonObject { put("id", value.id) })
            is WorkspaceRequest.Diff -> labeled("diff", buildJsonObject {
                put("workspaceID", value.workspaceID)
                put("surfaceID", value.surfaceID)
            })
            is WorkspaceRequest.ReviewComment -> labeled("reviewComment", buildJsonObject {
                put("workspaceID", value.workspaceID)
                put("surfaceID", value.surfaceID)
                put("filePath", value.filePath)
                put("startLine", value.startLine)
                put("endLine", value.endLine)
                put("text", value.text)
                value.worktree?.let { put("worktree", it) }
            })
            is WorkspaceRequest.ReviewRemoveComment -> labeled("reviewRemoveComment", buildJsonObject {
                put("workspaceID", value.workspaceID)
                put("surfaceID", value.surfaceID)
                put("commentID", value.commentID)
                value.worktree?.let { put("worktree", it) }
            })
            is WorkspaceRequest.ReviewSend -> labeled("reviewSend", buildJsonObject {
                put("workspaceID", value.workspaceID)
                put("surfaceID", value.surfaceID)
                value.worktree?.let { put("worktree", it) }
            })
            is WorkspaceRequest.AskToFix -> labeled("askToFix", buildJsonObject {
                put("workspaceID", value.workspaceID)
                put("surfaceID", value.surfaceID)
                put("filePath", value.filePath)
                value.worktree?.let { put("worktree", it) }
            })
            is WorkspaceRequest.RevertFile -> labeled("revertFile", buildJsonObject {
                put("workspaceID", value.workspaceID)
                put("surfaceID", value.surfaceID)
                put("filePath", value.filePath)
                put("revision", value.revision)
                value.worktree?.let { put("worktree", it) }
            })
            is WorkspaceRequest.StopPort -> labeled("stopPort", buildJsonObject {
                put("workspaceID", value.workspaceID)
                put("pid", value.pid)
            })
            is WorkspaceRequest.SearchRepositories ->
                labeled("searchRepositories", buildJsonObject { put("query", value.query) })
        }
    }

    override fun deserialize(decoder: Decoder): WorkspaceRequest {
        val dec = decoder as? JsonDecoder ?: throw SerializationException("WorkspaceRequest only supports JSON")
        val json = dec.json
        val (key, b) = dec.decodeSwiftEnumEntry()
        return when (key) {
            "snapshot" -> WorkspaceRequest.Snapshot
            "create" -> WorkspaceRequest.Create(json.decodeFromJsonElement(WorkspaceCreateSpec.serializer(), b.requireUnlabeled()))
            "inspectGitHubRepo" -> WorkspaceRequest.InspectGitHubRepo(b.requireString("slug"))
            "cloneAndCreate" ->
                WorkspaceRequest.CloneAndCreate(json.decodeFromJsonElement(WorkspaceCloneSpec.serializer(), b.requireUnlabeled()))
            "rename" -> WorkspaceRequest.Rename(b.requireString("workspaceID"), b.requireString("title"))
            "close" -> WorkspaceRequest.Close(b.requireString("workspaceID"))
            "createPane" ->
                WorkspaceRequest.CreatePane(json.decodeFromJsonElement(WorkspacePaneCreateSpec.serializer(), b.requireUnlabeled()))
            "closePane" -> WorkspaceRequest.ClosePane(b.requireString("workspaceID"), b.requireString("surfaceID"))
            "terminal" -> WorkspaceRequest.Terminal(
                b.requireString("workspaceID"), b.requireString("surfaceID"), b.optionalString("promptID")
            )
            "input" -> WorkspaceRequest.Input(
                workspaceID = b.requireString("workspaceID"),
                surfaceID = b.requireString("surfaceID"),
                input = json.decodeFromJsonElement(
                    LiveTerminalInput.serializer(),
                    b["input"] ?: throw SerializationException("Missing 'input'")
                ),
                id = b.requireString("id"),
                promptID = b.optionalString("promptID")
            )
            "answerPrompt" -> WorkspaceRequest.AnswerPrompt(b.requireString("promptID"), b.requireBoolean("allow"))
            "pickPrompt" -> WorkspaceRequest.PickPrompt(b.requireString("promptID"), b.requireInt("number"))
            "chooseAsk" -> WorkspaceRequest.ChooseAsk(b.requireString("cardID"), b.requireInt("option"))
            "shipPR" -> WorkspaceRequest.ShipPR(b.requireString("workspaceID"), b.requireString("headSHA"))
            "scheduleUsageLimitResume" -> WorkspaceRequest.ScheduleUsageLimitResume(b.requireString("actionID"))
            "dismissAttention" -> WorkspaceRequest.DismissAttention(b.requireString("id"))
            "diff" -> WorkspaceRequest.Diff(b.requireString("workspaceID"), b.requireString("surfaceID"))
            "reviewComment" -> WorkspaceRequest.ReviewComment(
                workspaceID = b.requireString("workspaceID"),
                surfaceID = b.requireString("surfaceID"),
                filePath = b.requireString("filePath"),
                startLine = b.requireInt("startLine"),
                endLine = b.requireInt("endLine"),
                text = b.requireString("text"),
                worktree = b.optionalString("worktree")
            )
            "reviewRemoveComment" -> WorkspaceRequest.ReviewRemoveComment(
                b.requireString("workspaceID"), b.requireString("surfaceID"), b.requireString("commentID"), b.optionalString("worktree")
            )
            "reviewSend" -> WorkspaceRequest.ReviewSend(
                b.requireString("workspaceID"), b.requireString("surfaceID"), b.optionalString("worktree")
            )
            "askToFix" -> WorkspaceRequest.AskToFix(
                b.requireString("workspaceID"), b.requireString("surfaceID"), b.requireString("filePath"), b.optionalString("worktree")
            )
            "revertFile" -> WorkspaceRequest.RevertFile(
                b.requireString("workspaceID"), b.requireString("surfaceID"),
                b.requireString("filePath"), b.requireString("revision"), b.optionalString("worktree")
            )
            "stopPort" -> WorkspaceRequest.StopPort(b.requireString("workspaceID"), b.requireInt("pid"))
            "searchRepositories" -> WorkspaceRequest.SearchRepositories(b.requireString("query"))
            else -> throw SerializationException("Unknown WorkspaceRequest case '$key'")
        }
    }
}

@Serializable(with = WorkspaceIssueSerializer::class)
enum class WorkspaceIssue(val wireValue: String) {
    DISABLED("disabled"),
    READ_ONLY("readOnly"),
    INVALID("invalid"),
    NOT_FOUND("notFound"),
    PINNED("pinned"),
    LAST_WORKSPACE("lastWorkspace"),
    BUSY("busy"),
    STALE("stale"),
    AUTH_PROMPT("authPrompt"),
    DESTINATION_TAKEN("destinationTaken"),
    GH_UNAVAILABLE("ghUnavailable"),
    CLONE_FAILED("cloneFailed"),
    UNAVAILABLE("unavailable"),
    STORAGE("storage");

    val label: String
        get() = when (this) {
            DISABLED -> "Workspace access is off. On your computer, turn on View Workspaces under Mobile Access."
            READ_ONLY -> "This device can view workspaces but not change them. Turn on Control Workspaces under Mobile Access."
            INVALID -> "The computer couldn’t accept that request."
            NOT_FOUND -> "That workspace or terminal is gone."
            PINNED -> "Pinned workspaces can’t be closed from the phone."
            LAST_WORKSPACE -> "The last workspace in a window can’t be closed."
            BUSY -> "The computer is busy. Try again in a moment."
            STALE -> "This changed since you opened it. Look again and retry."
            AUTH_PROMPT -> "A sign-in prompt is open in this terminal. Finish it on your computer."
            DESTINATION_TAKEN -> "Something already exists at the clone destination."
            GH_UNAVAILABLE -> "GitHub CLI (gh) isn’t available or signed in on your computer."
            CLONE_FAILED -> "The clone failed. Check the repository name and your access."
            UNAVAILABLE -> "Programa couldn’t do that right now."
            STORAGE -> "Programa couldn’t read or save state on your computer."
        }
}

internal object WorkspaceIssueSerializer : FallbackEnumSerializer<WorkspaceIssue>(
    "WorkspaceIssue", WorkspaceIssue.entries, { it.wireValue }, WorkspaceIssue.UNAVAILABLE
)

@Serializable(with = WorkspaceResponseSerializer::class)
sealed interface WorkspaceResponse {
    data class Snapshot(val snapshot: WorkspaceSnapshot) : WorkspaceResponse
    data class Created(val workspaceID: String, val snapshot: WorkspaceSnapshot) : WorkspaceResponse
    data class GithubPreview(val preview: GitHubRepoPreview) : WorkspaceResponse
    data class Repositories(val repositories: List<RemoteRepository>) : WorkspaceResponse
    data class Terminal(val terminal: GlobalChatTerminal) : WorkspaceResponse
    data class Diff(val diff: GlobalChatDiff) : WorkspaceResponse
    data object InputDelivered : WorkspaceResponse
    data class Failure(val issue: WorkspaceIssue) : WorkspaceResponse
}

object WorkspaceResponseSerializer : KSerializer<WorkspaceResponse> {
    override val descriptor: SerialDescriptor = buildClassSerialDescriptor("WorkspaceResponse")

    override fun serialize(encoder: Encoder, value: WorkspaceResponse) {
        val enc = encoder as? JsonEncoder ?: throw SerializationException("WorkspaceResponse only supports JSON")
        val json = enc.json
        when (value) {
            is WorkspaceResponse.Snapshot ->
                enc.encodeSwiftUnlabeledEnum("snapshot", json.encodeToJsonElement(WorkspaceSnapshot.serializer(), value.snapshot))
            is WorkspaceResponse.Created -> enc.encodeSwiftEnum("created", buildJsonObject {
                put("workspaceID", value.workspaceID)
                put("snapshot", json.encodeToJsonElement(WorkspaceSnapshot.serializer(), value.snapshot))
            })
            is WorkspaceResponse.GithubPreview ->
                enc.encodeSwiftUnlabeledEnum("githubPreview", json.encodeToJsonElement(GitHubRepoPreview.serializer(), value.preview))
            is WorkspaceResponse.Repositories -> enc.encodeSwiftUnlabeledEnum(
                "repositories",
                json.encodeToJsonElement(ListSerializer(RemoteRepository.serializer()), value.repositories)
            )
            is WorkspaceResponse.Terminal ->
                enc.encodeSwiftUnlabeledEnum("terminal", json.encodeToJsonElement(GlobalChatTerminal.serializer(), value.terminal))
            is WorkspaceResponse.Diff ->
                enc.encodeSwiftUnlabeledEnum("diff", json.encodeToJsonElement(GlobalChatDiff.serializer(), value.diff))
            WorkspaceResponse.InputDelivered -> enc.encodeSwiftEnum("inputDelivered")
            is WorkspaceResponse.Failure ->
                enc.encodeSwiftUnlabeledEnum("failure", JsonPrimitive(value.issue.wireValue))
        }
    }

    override fun deserialize(decoder: Decoder): WorkspaceResponse {
        val dec = decoder as? JsonDecoder ?: throw SerializationException("WorkspaceResponse only supports JSON")
        val json = dec.json
        val (key, b) = dec.decodeSwiftEnumEntry()
        return when (key) {
            "snapshot" -> WorkspaceResponse.Snapshot(json.decodeFromJsonElement(WorkspaceSnapshot.serializer(), b.requireUnlabeled()))
            "created" -> WorkspaceResponse.Created(
                workspaceID = b.requireString("workspaceID"),
                snapshot = json.decodeFromJsonElement(
                    WorkspaceSnapshot.serializer(),
                    b["snapshot"] ?: throw SerializationException("Missing 'snapshot'")
                )
            )
            "githubPreview" ->
                WorkspaceResponse.GithubPreview(json.decodeFromJsonElement(GitHubRepoPreview.serializer(), b.requireUnlabeled()))
            "repositories" -> WorkspaceResponse.Repositories(
                json.decodeFromJsonElement(RemoteRepositoryListSerializer, b.requireUnlabeled().jsonArray)
            )
            "terminal" -> WorkspaceResponse.Terminal(json.decodeFromJsonElement(GlobalChatTerminal.serializer(), b.requireUnlabeled()))
            "diff" -> WorkspaceResponse.Diff(json.decodeFromJsonElement(GlobalChatDiff.serializer(), b.requireUnlabeled()))
            "inputDelivered" -> WorkspaceResponse.InputDelivered
            "failure" -> WorkspaceResponse.Failure(json.decodeFromJsonElement(WorkspaceIssueSerializer, b.requireUnlabeled()))
            // A response kind a newer host adds reads as a failure the UI can show, never as a dropped connection.
            else -> WorkspaceResponse.Failure(WorkspaceIssue.UNAVAILABLE)
        }
    }
}
