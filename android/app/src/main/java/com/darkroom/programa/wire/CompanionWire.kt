package com.darkroom.programa.wire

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
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonDecoder
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonEncoder
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.boolean
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.decodeFromJsonElement
import kotlinx.serialization.json.encodeToJsonElement
import kotlinx.serialization.json.int
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.long
import kotlinx.serialization.json.longOrNull
import kotlinx.serialization.json.put
import java.net.URI
import java.net.URLDecoder
import java.net.URLEncoder
import java.nio.charset.StandardCharsets
import java.util.UUID

object MobileChatWire {
    const val ALPN = "programa/agent-companion/1"
    val alpnBytes: ByteArray = ALPN.toByteArray(StandardCharsets.UTF_8)
    const val MAXIMUM_REQUEST_BYTES = 40 * 1024
    const val MAXIMUM_RESPONSE_BYTES = 256 * 1024
    const val MAXIMUM_PROMPT_BYTES = 16 * 1024
    const val MAXIMUM_FRAME_BYTES = MAXIMUM_RESPONSE_BYTES
    const val HEARTBEAT_SECONDS = 10

    /**
     * Swift's default JSONEncoder encodes `Date` as seconds since 2001-01-01T00:00:00Z.
     */
    const val APPLE_REFERENCE_EPOCH_OFFSET_SECONDS = 978_307_200.0

    @OptIn(ExperimentalSerializationApi::class)
    val json: Json = Json {
        ignoreUnknownKeys = true
        // An enum value a newer host adds decodes as the field's default (null for optional fields).
        coerceInputValues = true
        encodeDefaults = false
        explicitNulls = false
    }

    /** A pushed frame is its length as four big-endian bytes, then that many bytes of JSON. */
    fun frame(body: ByteArray): ByteArray {
        val len = body.size
        val framed = ByteArray(4 + len)
        framed[0] = ((len ushr 24) and 0xFF).toByte()
        framed[1] = ((len ushr 16) and 0xFF).toByte()
        framed[2] = ((len ushr 8) and 0xFF).toByte()
        framed[3] = (len and 0xFF).toByte()
        System.arraycopy(body, 0, framed, 4, len)
        return framed
    }

    fun frameLength(header: ByteArray): Int {
        require(header.size == 4) { "Frame header must be 4 bytes" }
        return ((header[0].toInt() and 0xFF) shl 24) or
            ((header[1].toInt() and 0xFF) shl 16) or
            ((header[2].toInt() and 0xFF) shl 8) or
            (header[3].toInt() and 0xFF)
    }

    fun newUuid(): String = UUID.randomUUID().toString().uppercase()
}

internal fun JsonEncoder.encodeSwiftEnum(caseName: String, body: JsonObject = JsonObject(emptyMap())) {
    encodeJsonElement(JsonObject(mapOf(caseName to body)))
}

internal fun JsonEncoder.encodeSwiftUnlabeledEnum(caseName: String, value: JsonElement) {
    encodeSwiftEnum(caseName, JsonObject(mapOf("_0" to value)))
}

internal fun JsonDecoder.decodeSwiftEnumEntry(): Pair<String, JsonObject> {
    val root = decodeJsonElement().jsonObject
    if (root.size != 1) {
        throw SerializationException("Expected single-key Swift enum object, got keys=${root.keys}")
    }
    val entry = root.entries.first()
    return entry.key to entry.value.jsonObject
}

internal fun JsonObject.requireUnlabeled(): JsonElement =
    this["_0"] ?: throw SerializationException("Missing Swift unlabeled payload key '_0'")

internal fun JsonObject.requireString(key: String): String =
    this[key]?.jsonPrimitive?.contentOrNull
        ?: throw SerializationException("Missing required string field '$key'")

internal fun JsonObject.optionalString(key: String): String? =
    this[key]?.jsonPrimitive?.contentOrNull

internal fun JsonObject.requireBoolean(key: String): Boolean =
    this[key]?.jsonPrimitive?.boolean
        ?: throw SerializationException("Missing required boolean field '$key'")

internal fun JsonObject.requireInt(key: String): Int =
    this[key]?.jsonPrimitive?.int
        ?: throw SerializationException("Missing required int field '$key'")

private fun JsonObject.requireLong(key: String): Long =
    this[key]?.jsonPrimitive?.long
        ?: throw SerializationException("Missing required long field '$key'")

@Serializable(with = MobileChatRequestSerializer::class)
sealed interface MobileChatRequest {
    data class Pair(val code: String, val deviceName: String) : MobileChatRequest
    data object List : MobileChatRequest
    data class Start(
        val jobID: String,
        val messageID: String,
        val repositoryID: String? = null,
        val prompt: String
    ) : MobileChatRequest

    data class Reply(val jobID: String, val messageID: String, val prompt: String) : MobileChatRequest
    data class History(val jobID: String, val before: String? = null) : MobileChatRequest
    data class CloseWorkspace(val jobID: String, val referenceID: String) : MobileChatRequest
    data class Global(val request: GlobalChatRequest) : MobileChatRequest
    data class Subscribe(val epoch: String? = null, val after: Long? = null) : MobileChatRequest
    data class RegisterPush(val token: String, val sandbox: Boolean) : MobileChatRequest
    data class LiveTerminal(val workspaceID: String, val surfaceID: String? = null) : MobileChatRequest
    data class Workspace(val request: WorkspaceRequest) : MobileChatRequest
}

object MobileChatRequestSerializer : KSerializer<MobileChatRequest> {
    override val descriptor: SerialDescriptor = buildClassSerialDescriptor("MobileChatRequest")

    override fun serialize(encoder: Encoder, value: MobileChatRequest) {
        val jsonEncoder = encoder as? JsonEncoder
            ?: throw SerializationException("MobileChatRequest only supports JSON")
        when (value) {
            is MobileChatRequest.Pair -> jsonEncoder.encodeSwiftEnum(
                "pair",
                buildJsonObject {
                    put("code", value.code)
                    put("deviceName", value.deviceName)
                }
            )
            MobileChatRequest.List -> jsonEncoder.encodeSwiftEnum("list")
            is MobileChatRequest.Start -> jsonEncoder.encodeSwiftEnum(
                "start",
                buildJsonObject {
                    put("jobID", value.jobID)
                    put("messageID", value.messageID)
                    value.repositoryID?.let { put("repositoryID", it) }
                    put("prompt", value.prompt)
                }
            )
            is MobileChatRequest.Reply -> jsonEncoder.encodeSwiftEnum(
                "reply",
                buildJsonObject {
                    put("jobID", value.jobID)
                    put("messageID", value.messageID)
                    put("prompt", value.prompt)
                }
            )
            is MobileChatRequest.History -> jsonEncoder.encodeSwiftEnum(
                "history",
                buildJsonObject {
                    put("jobID", value.jobID)
                    value.before?.let { put("before", it) }
                }
            )
            is MobileChatRequest.CloseWorkspace -> jsonEncoder.encodeSwiftEnum(
                "closeWorkspace",
                buildJsonObject {
                    put("jobID", value.jobID)
                    put("referenceID", value.referenceID)
                }
            )
            is MobileChatRequest.Global -> jsonEncoder.encodeSwiftUnlabeledEnum(
                "global",
                jsonEncoder.json.encodeToJsonElement(GlobalChatRequest.serializer(), value.request)
            )
            is MobileChatRequest.Subscribe -> jsonEncoder.encodeSwiftEnum(
                "subscribe",
                buildJsonObject {
                    value.epoch?.let { put("epoch", it) }
                    value.after?.let { put("after", it) }
                }
            )
            is MobileChatRequest.RegisterPush -> jsonEncoder.encodeSwiftEnum(
                "registerPush",
                buildJsonObject {
                    put("token", value.token)
                    put("sandbox", value.sandbox)
                }
            )
            is MobileChatRequest.LiveTerminal -> jsonEncoder.encodeSwiftEnum(
                "liveTerminal",
                buildJsonObject {
                    put("workspaceID", value.workspaceID)
                    value.surfaceID?.let { put("surfaceID", it) }
                }
            )
            is MobileChatRequest.Workspace -> jsonEncoder.encodeSwiftUnlabeledEnum(
                "workspace",
                jsonEncoder.json.encodeToJsonElement(WorkspaceRequest.serializer(), value.request)
            )
        }
    }

    override fun deserialize(decoder: Decoder): MobileChatRequest {
        val jsonDecoder = decoder as? JsonDecoder
            ?: throw SerializationException("MobileChatRequest only supports JSON")
        val (key, body) = jsonDecoder.decodeSwiftEnumEntry()
        return when (key) {
            "pair" -> MobileChatRequest.Pair(
                code = body.requireString("code"),
                deviceName = body.requireString("deviceName")
            )
            "list" -> MobileChatRequest.List
            "start" -> MobileChatRequest.Start(
                jobID = body.requireString("jobID"),
                messageID = body.requireString("messageID"),
                repositoryID = body.optionalString("repositoryID"),
                prompt = body.requireString("prompt")
            )
            "reply" -> MobileChatRequest.Reply(
                jobID = body.requireString("jobID"),
                messageID = body.requireString("messageID"),
                prompt = body.requireString("prompt")
            )
            "history" -> MobileChatRequest.History(
                jobID = body.requireString("jobID"),
                before = body.optionalString("before")
            )
            "closeWorkspace" -> MobileChatRequest.CloseWorkspace(
                jobID = body.requireString("jobID"),
                referenceID = body.requireString("referenceID")
            )
            "global" -> MobileChatRequest.Global(
                jsonDecoder.json.decodeFromJsonElement(
                    GlobalChatRequest.serializer(),
                    body.requireUnlabeled()
                )
            )
            "subscribe" -> MobileChatRequest.Subscribe(
                epoch = body.optionalString("epoch"),
                after = body["after"]?.jsonPrimitive?.longOrNull
            )
            "registerPush" -> MobileChatRequest.RegisterPush(
                token = body.requireString("token"),
                sandbox = body.requireBoolean("sandbox")
            )
            "liveTerminal" -> MobileChatRequest.LiveTerminal(
                workspaceID = body.requireString("workspaceID"),
                surfaceID = body.optionalString("surfaceID")
            )
            "workspace" -> MobileChatRequest.Workspace(
                jsonDecoder.json.decodeFromJsonElement(WorkspaceRequest.serializer(), body.requireUnlabeled())
            )
            else -> throw SerializationException("Unknown MobileChatRequest case '$key'")
        }
    }
}

@Serializable(with = MobileChatResponseSerializer::class)
sealed interface MobileChatResponse {
    data object Paired : MobileChatResponse
    data class Snapshot(val snapshot: MobileChatSnapshot) : MobileChatResponse
    data class Job(val job: MobileChatJob) : MobileChatResponse
    data class Conversation(val conversation: MobileChatConversation) : MobileChatResponse
    data object WorkspaceClosed : MobileChatResponse
    data class Global(val response: GlobalChatResponse) : MobileChatResponse
    data class Failure(val failure: MobileChatFailure) : MobileChatResponse
    data object PushRegistered : MobileChatResponse
    data class Workspace(val response: WorkspaceResponse) : MobileChatResponse
}

object MobileChatResponseSerializer : KSerializer<MobileChatResponse> {
    override val descriptor: SerialDescriptor = buildClassSerialDescriptor("MobileChatResponse")

    override fun serialize(encoder: Encoder, value: MobileChatResponse) {
        val jsonEncoder = encoder as? JsonEncoder
            ?: throw SerializationException("MobileChatResponse only supports JSON")
        when (value) {
            MobileChatResponse.Paired -> jsonEncoder.encodeSwiftEnum("paired")
            is MobileChatResponse.Snapshot -> jsonEncoder.encodeSwiftUnlabeledEnum(
                "snapshot",
                jsonEncoder.json.encodeToJsonElement(MobileChatSnapshot.serializer(), value.snapshot)
            )
            is MobileChatResponse.Job -> jsonEncoder.encodeSwiftUnlabeledEnum(
                "job",
                jsonEncoder.json.encodeToJsonElement(MobileChatJob.serializer(), value.job)
            )
            is MobileChatResponse.Conversation -> jsonEncoder.encodeSwiftUnlabeledEnum(
                "conversation",
                jsonEncoder.json.encodeToJsonElement(MobileChatConversation.serializer(), value.conversation)
            )
            MobileChatResponse.WorkspaceClosed -> jsonEncoder.encodeSwiftEnum("workspaceClosed")
            is MobileChatResponse.Global -> jsonEncoder.encodeSwiftUnlabeledEnum(
                "global",
                jsonEncoder.json.encodeToJsonElement(GlobalChatResponse.serializer(), value.response)
            )
            is MobileChatResponse.Failure -> jsonEncoder.encodeSwiftUnlabeledEnum(
                "failure",
                jsonEncoder.json.encodeToJsonElement(MobileChatFailure.serializer(), value.failure)
            )
            MobileChatResponse.PushRegistered -> jsonEncoder.encodeSwiftEnum("pushRegistered")
            is MobileChatResponse.Workspace -> jsonEncoder.encodeSwiftUnlabeledEnum(
                "workspace",
                jsonEncoder.json.encodeToJsonElement(WorkspaceResponse.serializer(), value.response)
            )
        }
    }

    override fun deserialize(decoder: Decoder): MobileChatResponse {
        val jsonDecoder = decoder as? JsonDecoder
            ?: throw SerializationException("MobileChatResponse only supports JSON")
        val (key, body) = jsonDecoder.decodeSwiftEnumEntry()
        return when (key) {
            "paired" -> MobileChatResponse.Paired
            "snapshot" -> MobileChatResponse.Snapshot(
                jsonDecoder.json.decodeFromJsonElement(MobileChatSnapshot.serializer(), body.requireUnlabeled())
            )
            "job" -> MobileChatResponse.Job(
                jsonDecoder.json.decodeFromJsonElement(MobileChatJob.serializer(), body.requireUnlabeled())
            )
            "conversation" -> MobileChatResponse.Conversation(
                jsonDecoder.json.decodeFromJsonElement(MobileChatConversation.serializer(), body.requireUnlabeled())
            )
            "workspaceClosed" -> MobileChatResponse.WorkspaceClosed
            "global" -> MobileChatResponse.Global(
                jsonDecoder.json.decodeFromJsonElement(GlobalChatResponse.serializer(), body.requireUnlabeled())
            )
            "failure" -> MobileChatResponse.Failure(
                jsonDecoder.json.decodeFromJsonElement(MobileChatFailure.serializer(), body.requireUnlabeled())
            )
            "pushRegistered" -> MobileChatResponse.PushRegistered
            "workspace" -> MobileChatResponse.Workspace(
                jsonDecoder.json.decodeFromJsonElement(WorkspaceResponse.serializer(), body.requireUnlabeled())
            )
            else -> throw SerializationException("Unknown MobileChatResponse case '$key'")
        }
    }
}

@Serializable
enum class MobileChatFailure {
    @SerialName("unauthorized") UNAUTHORIZED,
    @SerialName("invalidRequest") INVALID_REQUEST,
    @SerialName("notFound") NOT_FOUND,
    @SerialName("busy") BUSY,
    @SerialName("unavailable") UNAVAILABLE,
    @SerialName("storage") STORAGE
}

@Serializable
data class MobileChatSnapshot(
    val repositories: List<MobileChatRepository>,
    val jobs: List<MobileChatJob>,
    val openWorkspaces: MobileChatOpenWorkspaces? = null,
    val supportsWorkspaceTasks: Boolean? = null,
    val supportsClosingWorkspaces: Boolean? = null,
    val supportsGlobalChat: Boolean? = null,
    val supportsPush: Boolean? = null,
    val supportsLiveTerminal: Boolean? = null,
    val supportsWorkspaces: Boolean? = null
)

/** A topic this build does not know decodes as null, so the frame reads as a heartbeat instead of failing. */
@Serializable
data class MobileChatPush(
    val epoch: String,
    val sequence: Long,
    val topic: Topic? = null,
    val response: MobileChatResponse? = null
) {
    @Serializable
    enum class Topic {
        @SerialName("list") LIST,
        @SerialName("global") GLOBAL,
        @SerialName("workspaces") WORKSPACES
    }
}

@Serializable
enum class GlobalChatProvider {
    @SerialName("codex") CODEX,
    @SerialName("claude") CLAUDE;

    val title: String
        get() = when (this) {
            CODEX -> "Codex"
            CLAUDE -> "Claude Code"
        }
}

@Serializable
enum class GlobalChatPersona {
    @SerialName("neutral") NEUTRAL,
    @SerialName("kawaii") KAWAII,
    @SerialName("overseer") OVERSEER;

    fun composerPlaceholder(name: String): String = when (this) {
        NEUTRAL -> "Message $name"
        KAWAII -> "What shall we check?"
        OVERSEER -> "State your objective"
    }

    fun emptyTitle(name: String): String = when (this) {
        NEUTRAL -> "Hi, I'm $name"
        KAWAII -> "$name Is Here!"
        OVERSEER -> "$name Is Watching"
    }

    val emptySubtitle: String
        get() = when (this) {
            NEUTRAL -> "Ask about any workspace, agent, or terminal."
            KAWAII -> "Let's check on your workspaces together."
            OVERSEER -> "Every workspace. Every agent. Nothing escapes notice."
        }
}

@Serializable
data class GlobalChatIdentity(
    val name: String = DEFAULT_NAME,
    val emoji: String = DEFAULT_EMOJI
) {
    companion object {
        const val DEFAULT_NAME = "Ultra"
        const val DEFAULT_EMOJI = ""
        val STANDARD = GlobalChatIdentity()
    }
}

@Serializable
data class GlobalChatExcerpt(
    val offset: Int,
    val length: Int
)

@Serializable(with = GlobalChatRequestSerializer::class)
sealed interface GlobalChatRequest {
    data object Snapshot : GlobalChatRequest
    data class History(val before: String) : GlobalChatRequest
    data class Send(
        val id: String,
        val text: String,
        val workspaceID: String? = null,
        val providerRevision: String,
        val excerpt: GlobalChatExcerpt? = null
    ) : GlobalChatRequest

    data class SwitchProvider(
        val id: String,
        val provider: GlobalChatProvider,
        val handoff: String,
        val providerRevision: String
    ) : GlobalChatRequest

    data class MarkSeen(val through: Long, val ids: List<Long>? = null) : GlobalChatRequest
    data class Terminal(
        val workspaceID: String,
        val surfaceID: String,
        val promptID: String? = null
    ) : GlobalChatRequest

    data class Deliver(val actionID: String) : GlobalChatRequest
    data class StartTask(val actionID: String, val source: GlobalChatTaskProposal.Source) : GlobalChatRequest
    data class Dismiss(val actionID: String) : GlobalChatRequest
    data class Answer(val promptID: String, val allow: Boolean) : GlobalChatRequest
    data class Stop(val turnID: String) : GlobalChatRequest
    data class Choose(val cardID: String, val option: Int) : GlobalChatRequest
    data class Pick(val promptID: String, val number: Int) : GlobalChatRequest
    data class Clear(val id: String) : GlobalChatRequest
    data class Diff(val workspaceID: String, val surfaceID: String) : GlobalChatRequest
    data class ReviewComment(
        val workspaceID: String,
        val surfaceID: String,
        val filePath: String,
        val startLine: Int,
        val endLine: Int,
        val text: String,
        val worktree: String? = null
    ) : GlobalChatRequest

    data class ReviewRemoveComment(
        val workspaceID: String,
        val surfaceID: String,
        val commentID: String,
        val worktree: String? = null
    ) : GlobalChatRequest

    data class ReviewSend(val workspaceID: String, val surfaceID: String, val worktree: String? = null) : GlobalChatRequest
    data class AskToFix(
        val workspaceID: String,
        val surfaceID: String,
        val filePath: String,
        val worktree: String? = null
    ) : GlobalChatRequest

    data class RevertFile(
        val workspaceID: String,
        val surfaceID: String,
        val filePath: String,
        val revision: String,
        val worktree: String? = null
    ) : GlobalChatRequest

    data class Input(
        val workspaceID: String,
        val surfaceID: String,
        val text: String? = null,
        val key: String? = null,
        val promptID: String? = null
    ) : GlobalChatRequest

    data class TerminalInput(
        val workspaceID: String,
        val surfaceID: String,
        val input: LiveTerminalInput,
        val id: String
    ) : GlobalChatRequest

    data class LiveScreen(val workspaceID: String, val surfaceID: String? = null) : GlobalChatRequest
    data class LaunchTask(
        val id: String,
        val repositoryID: String,
        val title: String,
        val prompt: String,
        val provider: GlobalChatProvider? = null
    ) : GlobalChatRequest

    data class ArtifactDiff(
        val workspaceID: String,
        val surfaceID: String,
        val slug: String,
        val fromVersion: Int? = null,
        val toVersion: Int? = null
    ) : GlobalChatRequest
}

object GlobalChatRequestSerializer : KSerializer<GlobalChatRequest> {
    override val descriptor: SerialDescriptor = buildClassSerialDescriptor("GlobalChatRequest")

    override fun serialize(encoder: Encoder, value: GlobalChatRequest) {
        val jsonEncoder = encoder as? JsonEncoder
            ?: throw SerializationException("GlobalChatRequest only supports JSON")
        when (value) {
            GlobalChatRequest.Snapshot -> jsonEncoder.encodeSwiftEnum("snapshot")
            is GlobalChatRequest.History -> jsonEncoder.encodeSwiftEnum(
                "history",
                buildJsonObject { put("before", value.before) }
            )
            is GlobalChatRequest.Send -> jsonEncoder.encodeSwiftEnum(
                "send",
                buildJsonObject {
                    put("id", value.id)
                    put("text", value.text)
                    value.workspaceID?.let { put("workspaceID", it) }
                    put("providerRevision", value.providerRevision)
                    value.excerpt?.let {
                        put("excerpt", jsonEncoder.json.encodeToJsonElement(GlobalChatExcerpt.serializer(), it))
                    }
                }
            )
            is GlobalChatRequest.SwitchProvider -> jsonEncoder.encodeSwiftEnum(
                "switchProvider",
                buildJsonObject {
                    put("id", value.id)
                    put("provider", jsonEncoder.json.encodeToJsonElement(GlobalChatProvider.serializer(), value.provider))
                    put("handoff", value.handoff)
                    put("providerRevision", value.providerRevision)
                }
            )
            is GlobalChatRequest.MarkSeen -> jsonEncoder.encodeSwiftEnum(
                "markSeen",
                buildJsonObject {
                    put("through", value.through)
                    value.ids?.let { ids ->
                        put("ids", jsonEncoder.json.encodeToJsonElement(ids))
                    }
                }
            )
            is GlobalChatRequest.Terminal -> jsonEncoder.encodeSwiftEnum(
                "terminal",
                buildJsonObject {
                    put("workspaceID", value.workspaceID)
                    put("surfaceID", value.surfaceID)
                    value.promptID?.let { put("promptID", it) }
                }
            )
            is GlobalChatRequest.Deliver -> jsonEncoder.encodeSwiftEnum(
                "deliver",
                buildJsonObject { put("actionID", value.actionID) }
            )
            is GlobalChatRequest.StartTask -> jsonEncoder.encodeSwiftEnum(
                "startTask",
                buildJsonObject {
                    put("actionID", value.actionID)
                    put(
                        "source",
                        jsonEncoder.json.encodeToJsonElement(GlobalChatTaskProposal.Source.serializer(), value.source)
                    )
                }
            )
            is GlobalChatRequest.Dismiss -> jsonEncoder.encodeSwiftEnum(
                "dismiss",
                buildJsonObject { put("actionID", value.actionID) }
            )
            is GlobalChatRequest.Answer -> jsonEncoder.encodeSwiftEnum(
                "answer",
                buildJsonObject {
                    put("promptID", value.promptID)
                    put("allow", value.allow)
                }
            )
            is GlobalChatRequest.Stop -> jsonEncoder.encodeSwiftEnum(
                "stop",
                buildJsonObject { put("turnID", value.turnID) }
            )
            is GlobalChatRequest.Choose -> jsonEncoder.encodeSwiftEnum(
                "choose",
                buildJsonObject {
                    put("cardID", value.cardID)
                    put("option", value.option)
                }
            )
            is GlobalChatRequest.Pick -> jsonEncoder.encodeSwiftEnum(
                "pick",
                buildJsonObject {
                    put("promptID", value.promptID)
                    put("number", value.number)
                }
            )
            is GlobalChatRequest.Clear -> jsonEncoder.encodeSwiftEnum(
                "clear",
                buildJsonObject { put("id", value.id) }
            )
            is GlobalChatRequest.Diff -> jsonEncoder.encodeSwiftEnum(
                "diff",
                buildJsonObject {
                    put("workspaceID", value.workspaceID)
                    put("surfaceID", value.surfaceID)
                }
            )
            is GlobalChatRequest.ReviewComment -> jsonEncoder.encodeSwiftEnum(
                "reviewComment",
                buildJsonObject {
                    put("workspaceID", value.workspaceID)
                    put("surfaceID", value.surfaceID)
                    put("filePath", value.filePath)
                    put("startLine", value.startLine)
                    put("endLine", value.endLine)
                    put("text", value.text)
                    value.worktree?.let { put("worktree", it) }
                }
            )
            is GlobalChatRequest.ReviewRemoveComment -> jsonEncoder.encodeSwiftEnum(
                "reviewRemoveComment",
                buildJsonObject {
                    put("workspaceID", value.workspaceID)
                    put("surfaceID", value.surfaceID)
                    put("commentID", value.commentID)
                    value.worktree?.let { put("worktree", it) }
                }
            )
            is GlobalChatRequest.ReviewSend -> jsonEncoder.encodeSwiftEnum(
                "reviewSend",
                buildJsonObject {
                    put("workspaceID", value.workspaceID)
                    put("surfaceID", value.surfaceID)
                    value.worktree?.let { put("worktree", it) }
                }
            )
            is GlobalChatRequest.AskToFix -> jsonEncoder.encodeSwiftEnum(
                "askToFix",
                buildJsonObject {
                    put("workspaceID", value.workspaceID)
                    put("surfaceID", value.surfaceID)
                    put("filePath", value.filePath)
                    value.worktree?.let { put("worktree", it) }
                }
            )
            is GlobalChatRequest.RevertFile -> jsonEncoder.encodeSwiftEnum(
                "revertFile",
                buildJsonObject {
                    put("workspaceID", value.workspaceID)
                    put("surfaceID", value.surfaceID)
                    put("filePath", value.filePath)
                    put("revision", value.revision)
                    value.worktree?.let { put("worktree", it) }
                }
            )
            is GlobalChatRequest.Input -> jsonEncoder.encodeSwiftEnum(
                "input",
                buildJsonObject {
                    put("workspaceID", value.workspaceID)
                    put("surfaceID", value.surfaceID)
                    value.text?.let { put("text", it) }
                    value.key?.let { put("key", it) }
                    value.promptID?.let { put("promptID", it) }
                }
            )
            is GlobalChatRequest.TerminalInput -> jsonEncoder.encodeSwiftEnum(
                "terminalInput",
                buildJsonObject {
                    put("workspaceID", value.workspaceID)
                    put("surfaceID", value.surfaceID)
                    put("input", jsonEncoder.json.encodeToJsonElement(LiveTerminalInput.serializer(), value.input))
                    put("id", value.id)
                }
            )
            is GlobalChatRequest.LiveScreen -> jsonEncoder.encodeSwiftEnum(
                "liveScreen",
                buildJsonObject {
                    put("workspaceID", value.workspaceID)
                    value.surfaceID?.let { put("surfaceID", it) }
                }
            )
            is GlobalChatRequest.LaunchTask -> jsonEncoder.encodeSwiftEnum(
                "launchTask",
                buildJsonObject {
                    put("id", value.id)
                    put("repositoryID", value.repositoryID)
                    put("title", value.title)
                    put("prompt", value.prompt)
                    value.provider?.let {
                        put("provider", jsonEncoder.json.encodeToJsonElement(GlobalChatProvider.serializer(), it))
                    }
                }
            )
            is GlobalChatRequest.ArtifactDiff -> jsonEncoder.encodeSwiftEnum(
                "artifactDiff",
                buildJsonObject {
                    put("workspaceID", value.workspaceID)
                    put("surfaceID", value.surfaceID)
                    put("slug", value.slug)
                    value.fromVersion?.let { put("fromVersion", it) }
                    value.toVersion?.let { put("toVersion", it) }
                }
            )
        }
    }

    override fun deserialize(decoder: Decoder): GlobalChatRequest {
        val jsonDecoder = decoder as? JsonDecoder
            ?: throw SerializationException("GlobalChatRequest only supports JSON")
        val (key, body) = jsonDecoder.decodeSwiftEnumEntry()
        return when (key) {
            "snapshot" -> GlobalChatRequest.Snapshot
            "history" -> GlobalChatRequest.History(before = body.requireString("before"))
            "send" -> GlobalChatRequest.Send(
                id = body.requireString("id"),
                text = body.requireString("text"),
                workspaceID = body.optionalString("workspaceID"),
                providerRevision = body.requireString("providerRevision"),
                excerpt = body["excerpt"]?.let {
                    jsonDecoder.json.decodeFromJsonElement(GlobalChatExcerpt.serializer(), it)
                }
            )
            "switchProvider" -> GlobalChatRequest.SwitchProvider(
                id = body.requireString("id"),
                provider = jsonDecoder.json.decodeFromJsonElement(
                    GlobalChatProvider.serializer(),
                    body["provider"] ?: throw SerializationException("Missing 'provider'")
                ),
                handoff = body.requireString("handoff"),
                providerRevision = body.requireString("providerRevision")
            )
            "markSeen" -> GlobalChatRequest.MarkSeen(
                through = body.requireLong("through"),
                ids = body["ids"]?.let { jsonDecoder.json.decodeFromJsonElement<List<Long>>(it) }
            )
            "terminal" -> GlobalChatRequest.Terminal(
                workspaceID = body.requireString("workspaceID"),
                surfaceID = body.requireString("surfaceID"),
                promptID = body.optionalString("promptID")
            )
            "deliver" -> GlobalChatRequest.Deliver(actionID = body.requireString("actionID"))
            "startTask" -> GlobalChatRequest.StartTask(
                actionID = body.requireString("actionID"),
                source = jsonDecoder.json.decodeFromJsonElement(
                    GlobalChatTaskProposal.Source.serializer(),
                    body["source"] ?: throw SerializationException("Missing 'source'")
                )
            )
            "dismiss" -> GlobalChatRequest.Dismiss(actionID = body.requireString("actionID"))
            "answer" -> GlobalChatRequest.Answer(
                promptID = body.requireString("promptID"),
                allow = body.requireBoolean("allow")
            )
            "stop" -> GlobalChatRequest.Stop(turnID = body.requireString("turnID"))
            "choose" -> GlobalChatRequest.Choose(
                cardID = body.requireString("cardID"),
                option = body.requireInt("option")
            )
            "pick" -> GlobalChatRequest.Pick(
                promptID = body.requireString("promptID"),
                number = body.requireInt("number")
            )
            "clear" -> GlobalChatRequest.Clear(id = body.requireString("id"))
            "diff" -> GlobalChatRequest.Diff(
                workspaceID = body.requireString("workspaceID"),
                surfaceID = body.requireString("surfaceID")
            )
            "reviewComment" -> GlobalChatRequest.ReviewComment(
                workspaceID = body.requireString("workspaceID"),
                surfaceID = body.requireString("surfaceID"),
                filePath = body.requireString("filePath"),
                startLine = body.requireInt("startLine"),
                endLine = body.requireInt("endLine"),
                text = body.requireString("text"),
                worktree = body.optionalString("worktree")
            )
            "reviewRemoveComment" -> GlobalChatRequest.ReviewRemoveComment(
                workspaceID = body.requireString("workspaceID"),
                surfaceID = body.requireString("surfaceID"),
                commentID = body.requireString("commentID"),
                worktree = body.optionalString("worktree")
            )
            "reviewSend" -> GlobalChatRequest.ReviewSend(
                workspaceID = body.requireString("workspaceID"),
                surfaceID = body.requireString("surfaceID"),
                worktree = body.optionalString("worktree")
            )
            "askToFix" -> GlobalChatRequest.AskToFix(
                workspaceID = body.requireString("workspaceID"),
                surfaceID = body.requireString("surfaceID"),
                filePath = body.requireString("filePath"),
                worktree = body.optionalString("worktree")
            )
            "revertFile" -> GlobalChatRequest.RevertFile(
                workspaceID = body.requireString("workspaceID"),
                surfaceID = body.requireString("surfaceID"),
                filePath = body.requireString("filePath"),
                revision = body.requireString("revision"),
                worktree = body.optionalString("worktree")
            )
            "input" -> GlobalChatRequest.Input(
                workspaceID = body.requireString("workspaceID"),
                surfaceID = body.requireString("surfaceID"),
                text = body.optionalString("text"),
                key = body.optionalString("key"),
                promptID = body.optionalString("promptID")
            )
            "terminalInput" -> GlobalChatRequest.TerminalInput(
                workspaceID = body.requireString("workspaceID"),
                surfaceID = body.requireString("surfaceID"),
                input = jsonDecoder.json.decodeFromJsonElement(
                    LiveTerminalInput.serializer(),
                    body["input"] ?: throw SerializationException("Missing 'input'")
                ),
                id = body.requireString("id")
            )
            "liveScreen" -> GlobalChatRequest.LiveScreen(
                workspaceID = body.requireString("workspaceID"),
                surfaceID = body.optionalString("surfaceID")
            )
            "launchTask" -> GlobalChatRequest.LaunchTask(
                id = body.requireString("id"),
                repositoryID = body.requireString("repositoryID"),
                title = body.requireString("title"),
                prompt = body.requireString("prompt"),
                provider = body["provider"]?.let {
                    jsonDecoder.json.decodeFromJsonElement(GlobalChatProvider.serializer(), it)
                }
            )
            "artifactDiff" -> GlobalChatRequest.ArtifactDiff(
                workspaceID = body.requireString("workspaceID"),
                surfaceID = body.requireString("surfaceID"),
                slug = body.requireString("slug"),
                fromVersion = body["fromVersion"]?.jsonPrimitive?.intOrNull,
                toVersion = body["toVersion"]?.jsonPrimitive?.intOrNull
            )
            else -> throw SerializationException("Unknown GlobalChatRequest case '$key'")
        }
    }
}

@Serializable(with = GlobalChatResponseSerializer::class)
sealed interface GlobalChatResponse {
    data class Snapshot(val snapshot: GlobalChatSnapshot) : GlobalChatResponse
    data class Messages(val messages: List<GlobalChatMessage>) : GlobalChatResponse
    data class Terminal(val terminal: GlobalChatTerminal) : GlobalChatResponse
    data class Diff(val diff: GlobalChatDiff) : GlobalChatResponse
    data class LiveTerminal(val frame: LiveTerminalFrame) : GlobalChatResponse
    data class Failure(val issue: GlobalChatIssue) : GlobalChatResponse
}

object GlobalChatResponseSerializer : KSerializer<GlobalChatResponse> {
    override val descriptor: SerialDescriptor = buildClassSerialDescriptor("GlobalChatResponse")

    override fun serialize(encoder: Encoder, value: GlobalChatResponse) {
        val jsonEncoder = encoder as? JsonEncoder
            ?: throw SerializationException("GlobalChatResponse only supports JSON")
        when (value) {
            is GlobalChatResponse.Snapshot -> jsonEncoder.encodeSwiftUnlabeledEnum(
                "snapshot",
                jsonEncoder.json.encodeToJsonElement(GlobalChatSnapshot.serializer(), value.snapshot)
            )
            is GlobalChatResponse.Messages -> jsonEncoder.encodeSwiftUnlabeledEnum(
                "messages",
                jsonEncoder.json.encodeToJsonElement(ListSerializer(GlobalChatMessage.serializer()), value.messages)
            )
            is GlobalChatResponse.Terminal -> jsonEncoder.encodeSwiftUnlabeledEnum(
                "terminal",
                jsonEncoder.json.encodeToJsonElement(GlobalChatTerminal.serializer(), value.terminal)
            )
            is GlobalChatResponse.Diff -> jsonEncoder.encodeSwiftUnlabeledEnum(
                "diff",
                jsonEncoder.json.encodeToJsonElement(GlobalChatDiff.serializer(), value.diff)
            )
            is GlobalChatResponse.LiveTerminal -> jsonEncoder.encodeSwiftUnlabeledEnum(
                "liveTerminal",
                jsonEncoder.json.encodeToJsonElement(LiveTerminalFrame.serializer(), value.frame)
            )
            is GlobalChatResponse.Failure -> jsonEncoder.encodeSwiftUnlabeledEnum(
                "failure",
                jsonEncoder.json.encodeToJsonElement(GlobalChatIssue.serializer(), value.issue)
            )
        }
    }

    override fun deserialize(decoder: Decoder): GlobalChatResponse {
        val jsonDecoder = decoder as? JsonDecoder
            ?: throw SerializationException("GlobalChatResponse only supports JSON")
        val (key, body) = jsonDecoder.decodeSwiftEnumEntry()
        return when (key) {
            "snapshot" -> GlobalChatResponse.Snapshot(
                jsonDecoder.json.decodeFromJsonElement(GlobalChatSnapshot.serializer(), body.requireUnlabeled())
            )
            "messages" -> GlobalChatResponse.Messages(
                jsonDecoder.json.decodeFromJsonElement(
                    ListSerializer(GlobalChatMessage.serializer()),
                    body.requireUnlabeled()
                )
            )
            "terminal" -> GlobalChatResponse.Terminal(
                jsonDecoder.json.decodeFromJsonElement(GlobalChatTerminal.serializer(), body.requireUnlabeled())
            )
            "diff" -> GlobalChatResponse.Diff(
                jsonDecoder.json.decodeFromJsonElement(GlobalChatDiff.serializer(), body.requireUnlabeled())
            )
            "liveTerminal" -> GlobalChatResponse.LiveTerminal(
                jsonDecoder.json.decodeFromJsonElement(LiveTerminalFrame.serializer(), body.requireUnlabeled())
            )
            "failure" -> GlobalChatResponse.Failure(
                jsonDecoder.json.decodeFromJsonElement(GlobalChatIssue.serializer(), body.requireUnlabeled())
            )
            else -> throw SerializationException("Unknown GlobalChatResponse case '$key'")
        }
    }
}

@Serializable
enum class GlobalChatIssue {
    @SerialName("disabled") DISABLED,
    @SerialName("invalid") INVALID,
    @SerialName("busy") BUSY,
    @SerialName("stale") STALE,
    @SerialName("unavailable") UNAVAILABLE,
    @SerialName("providerUnavailable") PROVIDER_UNAVAILABLE,
    @SerialName("signInRequired") SIGN_IN_REQUIRED,
    @SerialName("storage") STORAGE
}

@Serializable
data class GlobalChatTerminal(
    val workspaceID: String,
    val surfaceID: String,
    val title: String,
    val text: String,
    val cutOff: Boolean? = null
) {
    companion object {
        const val VISIBLE_LINES = 120
        private val TRAILING_WS = Regex("\\s+$")

        fun recent(text: String): String {
            val lines = text.split('\n').toMutableList()
            while (lines.isNotEmpty() && lines.last().all { it.isWhitespace() }) {
                lines.removeAt(lines.lastIndex)
            }
            val start = (lines.size - VISIBLE_LINES).coerceAtLeast(0)
            return lines.subList(start, lines.size).joinToString("\n") { line ->
                TRAILING_WS.replace(line, "")
            }
        }
    }
}

@Serializable
data class GlobalChatWorkspace(
    val id: String,
    val title: String,
    val surfaces: List<GlobalChatSurface>,
    val readyPullRequest: GlobalChatPullRequest? = null
)

@Serializable
data class GlobalChatPullRequest(
    val number: Int,
    val label: String,
    val surfaceID: String? = null
)

@Serializable
data class GlobalChatSurface(
    val id: String,
    val title: String,
    val provider: GlobalChatProvider? = null,
    val activity: MobileChatWorkspace.Activity? = null,
    val prompt: GlobalChatPrompt? = null,
    val seatName: String? = null,
    val seatRole: String? = null
)

@Serializable
data class ApprovalRequest(
    val tool: String,
    val command: String? = null,
    val path: String? = null,
    val arguments: List<Argument>? = null
) {
    @Serializable
    data class Argument(
        val name: String,
        val value: String
    )
}

@Serializable
data class GlobalChatPrompt(
    val id: String,
    val kind: Kind,
    val text: String,
    val date: Double? = null,
    val optionCount: Int? = null,
    val optionLabels: List<String>? = null,
    val request: ApprovalRequest? = null
) {
    @Serializable
    enum class Kind {
        @SerialName("question") QUESTION,
        @SerialName("permission") PERMISSION
    }

    val command: String?
        get() = if (kind == Kind.PERMISSION && text.startsWith(RUN_PREFIX)) {
            text.removePrefix(RUN_PREFIX)
        } else {
            null
        }

    val reportsWholeCommand: Boolean
        get() = command?.let { cmd ->
            cmd.trim().isNotEmpty() && !cmd.contains("…") && !cmd.contains("⟨U+")
        } ?: false

    companion object {
        const val RUN_PREFIX = "Permission to run: "
    }
}

@Serializable
data class GlobalChatAction(
    val id: String,
    val workspaceID: String,
    val surfaceID: String,
    val workspaceTitle: String,
    val surfaceTitle: String,
    val text: String,
    val usageLimit: GlobalChatUsageLimit? = null
)

@Serializable
data class GlobalChatUsageLimit(
    val resetsAt: Double? = null,
    val provider: GlobalChatProvider,
    val notice: String,
    val resumeAt: Double? = null
)

@Serializable
data class GlobalChatEvent(
    val id: Long,
    val kind: Kind,
    val date: Double,
    val workspaceID: String,
    val surfaceID: String,
    val workspaceTitle: String,
    val surfaceTitle: String,
    val text: String? = null
) {
    @Serializable
    enum class Kind {
        @SerialName("needsInput") NEEDS_INPUT,
        @SerialName("working") WORKING,
        @SerialName("idle") IDLE,
        @SerialName("completed") COMPLETED,
        @SerialName("failed") FAILED
    }
}

@Serializable
data class GlobalChatMessage(
    val id: String,
    val role: Role,
    val text: String,
    val date: Double,
    val provider: GlobalChatProvider? = null,
    val workspaceID: String? = null,
    val surfaceID: String? = null,
    val routedBy: String? = null,
    val reroutedFromWorkspaceID: String? = null,
    val hasAttachedOutput: Boolean? = null
) {
    @Serializable
    enum class Role {
        @SerialName("user") USER,
        @SerialName("assistant") ASSISTANT,
        @SerialName("activity") ACTIVITY
    }
}

@Serializable(with = UltronProofVerdictSerializer::class)
enum class UltronProofVerdict(val wireValue: String) {
    @SerialName("pass") PASS("pass"),
    @SerialName("fail") FAIL("fail"),
    @SerialName("cannot_tell") CANNOT_TELL("cannot_tell");

    companion object {
        fun fromWireValue(value: String): UltronProofVerdict = when (value) {
            "pass" -> PASS
            "fail" -> FAIL
            "cannot_tell" -> CANNOT_TELL
            else -> CANNOT_TELL
        }
    }
}

object UltronProofVerdictSerializer : KSerializer<UltronProofVerdict> {
    override val descriptor: SerialDescriptor =
        PrimitiveSerialDescriptor("UltronProofVerdict", PrimitiveKind.STRING)

    override fun serialize(encoder: Encoder, value: UltronProofVerdict) {
        encoder.encodeString(value.wireValue)
    }

    override fun deserialize(decoder: Decoder): UltronProofVerdict =
        UltronProofVerdict.fromWireValue(decoder.decodeString())
}

@Serializable(with = UltronProofKindSerializer::class)
enum class UltronProofKind(val wireValue: String) {
    @SerialName("build") BUILD("build"),
    @SerialName("test") TEST("test"),
    @SerialName("browsee") BROWSEE("browsee"),
    @SerialName("ax") AX("ax"),
    @SerialName("ci") CI("ci"),
    @SerialName("command") COMMAND("command");

    companion object {
        fun fromWireValue(value: String): UltronProofKind = when (value) {
            "build" -> BUILD
            "test" -> TEST
            "browsee" -> BROWSEE
            "ax" -> AX
            "ci" -> CI
            "command" -> COMMAND
            else -> COMMAND
        }
    }
}

object UltronProofKindSerializer : KSerializer<UltronProofKind> {
    override val descriptor: SerialDescriptor =
        PrimitiveSerialDescriptor("UltronProofKind", PrimitiveKind.STRING)

    override fun serialize(encoder: Encoder, value: UltronProofKind) {
        encoder.encodeString(value.wireValue)
    }

    override fun deserialize(decoder: Decoder): UltronProofKind =
        UltronProofKind.fromWireValue(decoder.decodeString())
}

@Serializable
data class UltronProofReceipt(
    val id: String,
    val kind: UltronProofKind,
    val verdict: UltronProofVerdict,
    val summary: String,
    val command: String? = null,
    val exitCode: Int? = null,
    val artifactPath: String? = null,
    val recordedAt: Double
)

@Serializable
data class GlobalChatDigestEntry(
    val id: String,
    val workspaceID: String,
    val surfaceID: String? = null,
    val title: String,
    val detail: String? = null,
    val seatName: String? = null,
    val proofVerdict: UltronProofVerdict? = null,
    val proofReceipts: List<UltronProofReceipt>? = null
)

@Serializable
data class GlobalChatDigest(
    val headline: String,
    val needsYou: Int,
    val inProgress: Int,
    val done: Int,
    val needsYouItems: List<String> = emptyList(),
    val inProgressItems: List<String> = emptyList(),
    val needsYouEntries: List<GlobalChatDigestEntry>? = null,
    val inProgressEntries: List<GlobalChatDigestEntry>? = null,
    val doneEntries: List<GlobalChatDigestEntry>? = null,
    val unverifiedDone: Int? = null,
    val failedProofs: Int? = null
)

@Serializable
data class GlobalChatResolvedDecision(
    val id: String,
    val kind: String,
    val workspaceID: String? = null,
    val surfaceID: String? = null,
    val workspaceTitle: String,
    val surfaceTitle: String? = null,
    val summary: String,
    val outcome: String,
    val resolvedBy: String,
    val resolvedAt: Double
)

@Serializable
data class GlobalChatArtifactSummary(
    val workspaceID: String,
    val surfaceID: String,
    val workspaceTitle: String,
    val slug: String,
    val title: String,
    val latestVersion: Int,
    val versions: List<Int> = emptyList(),
    val summary: String? = null,
    val updatedAt: Double
)

@Serializable
data class GlobalChatSnapshot(
    val messages: List<GlobalChatMessage>,
    val hasEarlier: Boolean,
    val workspaces: List<GlobalChatWorkspace>,
    val events: List<GlobalChatEvent>,
    val seenThrough: Long,
    val seenIDs: List<Long>? = null,
    val provider: GlobalChatProvider,
    val providerChoice: Boolean? = null,
    val providerRevision: String,
    val persona: GlobalChatPersona? = null,
    val identity: GlobalChatIdentity? = null,
    val busy: Boolean,
    val pendingAction: GlobalChatAction? = null,
    val issue: GlobalChatIssue? = null,
    val usageLimits: List<GlobalChatAction>? = null,
    val pendingTask: GlobalChatTaskProposal? = null,
    val runningTurn: String? = null,
    val cards: List<GlobalChatCard>? = null,
    val supportsPick: Boolean? = null,
    val supportsClear: Boolean? = null,
    val supportsDiff: Boolean? = null,
    val supportsDiffActions: Boolean? = null,
    val supportsInput: Boolean? = null,
    val supportsPush: Boolean? = null,
    val supportsLiveTerminal: Boolean? = null,
    val supportsDirectTaskLaunch: Boolean? = null,
    val allowsTerminalControl: Boolean? = null,
    val clearedThrough: String? = null,
    val digest: GlobalChatDigest? = null,
    val resolvedDecisions: List<GlobalChatResolvedDecision>? = null,
    val supportsArtifacts: Boolean? = null,
    val artifacts: List<GlobalChatArtifactSummary>? = null
)

@Serializable(with = GlobalChatCardStateSerializer::class)
sealed interface GlobalChatCardState {
    data object Pending : GlobalChatCardState
    data class Answered(val choice: String) : GlobalChatCardState
    data object Replaced : GlobalChatCardState
    data object Superseded : GlobalChatCardState
    data object Closed : GlobalChatCardState
    data object Shipped : GlobalChatCardState
    data object Dismissed : GlobalChatCardState
    data class Failed(val failure: GlobalChatCardFailure) : GlobalChatCardState

    val isPending: Boolean get() = this === Pending
}

object GlobalChatCardStateSerializer : KSerializer<GlobalChatCardState> {
    override val descriptor: SerialDescriptor = buildClassSerialDescriptor("GlobalChatCardState")

    override fun serialize(encoder: Encoder, value: GlobalChatCardState) {
        val jsonEncoder = encoder as? JsonEncoder
            ?: throw SerializationException("GlobalChatCardState only supports JSON")
        when (value) {
            GlobalChatCardState.Pending -> jsonEncoder.encodeSwiftEnum("pending")
            is GlobalChatCardState.Answered -> jsonEncoder.encodeSwiftEnum(
                "answered",
                buildJsonObject { put("choice", value.choice) }
            )
            GlobalChatCardState.Replaced -> jsonEncoder.encodeSwiftEnum("replaced")
            GlobalChatCardState.Superseded -> jsonEncoder.encodeSwiftEnum("superseded")
            GlobalChatCardState.Closed -> jsonEncoder.encodeSwiftEnum("closed")
            GlobalChatCardState.Shipped -> jsonEncoder.encodeSwiftEnum("shipped")
            GlobalChatCardState.Dismissed -> jsonEncoder.encodeSwiftEnum("dismissed")
            is GlobalChatCardState.Failed -> jsonEncoder.encodeSwiftUnlabeledEnum(
                "failed",
                jsonEncoder.json.encodeToJsonElement(GlobalChatCardFailure.serializer(), value.failure)
            )
        }
    }

    override fun deserialize(decoder: Decoder): GlobalChatCardState {
        val jsonDecoder = decoder as? JsonDecoder
            ?: throw SerializationException("GlobalChatCardState only supports JSON")
        val (key, body) = jsonDecoder.decodeSwiftEnumEntry()
        return when (key) {
            "pending" -> GlobalChatCardState.Pending
            "answered" -> GlobalChatCardState.Answered(choice = body.requireString("choice"))
            "replaced" -> GlobalChatCardState.Replaced
            "superseded" -> GlobalChatCardState.Superseded
            "closed" -> GlobalChatCardState.Closed
            "shipped" -> GlobalChatCardState.Shipped
            "dismissed" -> GlobalChatCardState.Dismissed
            "failed" -> GlobalChatCardState.Failed(
                jsonDecoder.json.decodeFromJsonElement(GlobalChatCardFailure.serializer(), body.requireUnlabeled())
            )
            else -> GlobalChatCardState.Superseded
        }
    }
}

@Serializable
enum class GlobalChatCardFailure {
    @SerialName("terminalClosed") TERMINAL_CLOSED,
    @SerialName("agentChanged") AGENT_CHANGED,
    @SerialName("notWaiting") NOT_WAITING,
    @SerialName("pullRequestChanged") PULL_REQUEST_CHANGED,
    @SerialName("checksNotPassing") CHECKS_NOT_PASSING,
    @SerialName("unverified") UNVERIFIED
}

@Serializable(with = GlobalChatCardSerializer::class)
data class GlobalChatCard(
    val id: String,
    val date: Double,
    val state: GlobalChatCardState = GlobalChatCardState.Pending,
    val content: Content
) {
    @Serializable(with = GlobalChatCardContentSerializer::class)
    sealed interface Content {
        data class FollowUp(val action: GlobalChatAction) : Content
        data class Task(val proposal: GlobalChatTaskProposal) : Content
        data class Ship(val ship: GlobalChatShip) : Content
        data class Ask(val ask: GlobalChatAsk) : Content
        data object Unsupported : Content
    }
}

object GlobalChatCardContentSerializer : KSerializer<GlobalChatCard.Content> {
    override val descriptor: SerialDescriptor = buildClassSerialDescriptor("GlobalChatCard.Content")

    override fun serialize(encoder: Encoder, value: GlobalChatCard.Content) {
        val jsonEncoder = encoder as? JsonEncoder
            ?: throw SerializationException("GlobalChatCard.Content only supports JSON")
        when (value) {
            is GlobalChatCard.Content.FollowUp -> jsonEncoder.encodeSwiftUnlabeledEnum(
                "followUp",
                jsonEncoder.json.encodeToJsonElement(GlobalChatAction.serializer(), value.action)
            )
            is GlobalChatCard.Content.Task -> jsonEncoder.encodeSwiftUnlabeledEnum(
                "task",
                jsonEncoder.json.encodeToJsonElement(GlobalChatTaskProposal.serializer(), value.proposal)
            )
            is GlobalChatCard.Content.Ship -> jsonEncoder.encodeSwiftUnlabeledEnum(
                "ship",
                jsonEncoder.json.encodeToJsonElement(GlobalChatShip.serializer(), value.ship)
            )
            is GlobalChatCard.Content.Ask -> jsonEncoder.encodeSwiftUnlabeledEnum(
                "ask",
                jsonEncoder.json.encodeToJsonElement(GlobalChatAsk.serializer(), value.ask)
            )
            GlobalChatCard.Content.Unsupported -> jsonEncoder.encodeSwiftEnum("unsupported")
        }
    }

    override fun deserialize(decoder: Decoder): GlobalChatCard.Content {
        val jsonDecoder = decoder as? JsonDecoder
            ?: throw SerializationException("GlobalChatCard.Content only supports JSON")
        val (key, body) = try {
            jsonDecoder.decodeSwiftEnumEntry()
        } catch (_: Exception) {
            return GlobalChatCard.Content.Unsupported
        }
        return try {
            when (key) {
                "followUp" -> GlobalChatCard.Content.FollowUp(
                    jsonDecoder.json.decodeFromJsonElement(GlobalChatAction.serializer(), body.requireUnlabeled())
                )
                "task" -> GlobalChatCard.Content.Task(
                    jsonDecoder.json.decodeFromJsonElement(GlobalChatTaskProposal.serializer(), body.requireUnlabeled())
                )
                "ship" -> GlobalChatCard.Content.Ship(
                    jsonDecoder.json.decodeFromJsonElement(GlobalChatShip.serializer(), body.requireUnlabeled())
                )
                "ask" -> GlobalChatCard.Content.Ask(
                    jsonDecoder.json.decodeFromJsonElement(GlobalChatAsk.serializer(), body.requireUnlabeled())
                )
                else -> GlobalChatCard.Content.Unsupported
            }
        } catch (_: Exception) {
            GlobalChatCard.Content.Unsupported
        }
    }
}

object GlobalChatCardSerializer : KSerializer<GlobalChatCard> {
    override val descriptor: SerialDescriptor = buildClassSerialDescriptor("GlobalChatCard")

    override fun serialize(encoder: Encoder, value: GlobalChatCard) {
        val jsonEncoder = encoder as? JsonEncoder
            ?: throw SerializationException("GlobalChatCard only supports JSON")
        jsonEncoder.encodeJsonElement(
            buildJsonObject {
                put("id", value.id)
                put("date", value.date)
                put("state", jsonEncoder.json.encodeToJsonElement(GlobalChatCardState.serializer(), value.state))
                put("content", jsonEncoder.json.encodeToJsonElement(GlobalChatCard.Content.serializer(), value.content))
            }
        )
    }

    override fun deserialize(decoder: Decoder): GlobalChatCard {
        val jsonDecoder = decoder as? JsonDecoder
            ?: throw SerializationException("GlobalChatCard only supports JSON")
        val obj = jsonDecoder.decodeJsonElement().jsonObject
        val id = obj.requireString("id")
        val date = obj["date"]?.jsonPrimitive?.content?.toDouble()
            ?: throw SerializationException("Missing 'date' in GlobalChatCard")
        val content = obj["content"]?.let {
            runCatching {
                jsonDecoder.json.decodeFromJsonElement(GlobalChatCard.Content.serializer(), it)
            }.getOrDefault(GlobalChatCard.Content.Unsupported)
        } ?: GlobalChatCard.Content.Unsupported
        val state = if (content is GlobalChatCard.Content.Unsupported) {
            GlobalChatCardState.Superseded
        } else {
            obj["state"]?.let {
                runCatching {
                    jsonDecoder.json.decodeFromJsonElement(GlobalChatCardState.serializer(), it)
                }.getOrDefault(GlobalChatCardState.Superseded)
            } ?: GlobalChatCardState.Superseded
        }
        return GlobalChatCard(id = id, date = date, state = state, content = content)
    }
}

@Serializable
data class GlobalChatShip(
    val workspaceID: String,
    val surfaceID: String,
    val workspaceTitle: String,
    val number: Int,
    val label: String,
    val headSHA: String
)

@Serializable
data class GlobalChatAsk(
    val workspaceID: String,
    val surfaceID: String,
    val workspaceTitle: String,
    val surfaceTitle: String,
    val provider: GlobalChatProvider? = null,
    val question: String,
    val options: List<String>
)

@Serializable(with = GlobalChatTaskProposalSerializer::class)
data class GlobalChatTaskProposal(
    val id: String,
    val source: Source,
    val repositoryName: String,
    val title: String,
    val prompt: String
) {
    @Serializable(with = SourceSerializer::class)
    sealed interface Source {
        data class Granted(val repositoryID: String) : Source
        data class GrantedCheckout(val repositoryID: String, val path: String) : Source
        data class Checkout(val path: String) : Source
        data class Clone(
            val slug: String,
            val destination: String,
            val isFork: Boolean,
            val visibility: Visibility
        ) : Source

        data object Unsupported : Source
    }

    @Serializable
    enum class Visibility {
        @SerialName("PUBLIC") PUBLIC,
        @SerialName("PRIVATE") PRIVATE,
        @SerialName("INTERNAL") INTERNAL
    }

    object SourceSerializer : KSerializer<Source> {
        override val descriptor: SerialDescriptor = buildClassSerialDescriptor("GlobalChatTaskProposal.Source")

        override fun serialize(encoder: Encoder, value: Source) {
            val jsonEncoder = encoder as? JsonEncoder
                ?: throw SerializationException("GlobalChatTaskProposal.Source only supports JSON")
            when (value) {
                is Source.Granted -> jsonEncoder.encodeSwiftEnum(
                    "granted",
                    buildJsonObject { put("repositoryID", value.repositoryID) }
                )
                is Source.GrantedCheckout -> jsonEncoder.encodeSwiftEnum(
                    "grantedCheckout",
                    buildJsonObject {
                        put("repositoryID", value.repositoryID)
                        put("path", value.path)
                    }
                )
                is Source.Checkout -> jsonEncoder.encodeSwiftEnum(
                    "checkout",
                    buildJsonObject { put("path", value.path) }
                )
                is Source.Clone -> jsonEncoder.encodeSwiftEnum(
                    "clone",
                    buildJsonObject {
                        put("slug", value.slug)
                        put("destination", value.destination)
                        put("isFork", value.isFork)
                        put(
                            "visibility",
                            jsonEncoder.json.encodeToJsonElement(Visibility.serializer(), value.visibility)
                        )
                    }
                )
                Source.Unsupported -> jsonEncoder.encodeJsonElement(JsonObject(emptyMap()))
            }
        }

        override fun deserialize(decoder: Decoder): Source {
            val jsonDecoder = decoder as? JsonDecoder
                ?: throw SerializationException("GlobalChatTaskProposal.Source only supports JSON")
            val root = runCatching { jsonDecoder.decodeJsonElement().jsonObject }.getOrNull()
                ?: return Source.Unsupported
            if (root.size != 1) return Source.Unsupported
            val (key, rawBody) = root.entries.first()
            val body = runCatching { rawBody.jsonObject }.getOrNull() ?: return Source.Unsupported
            return runCatching {
                when (key) {
                    "granted" -> Source.Granted(repositoryID = body.requireString("repositoryID"))
                    "grantedCheckout" -> Source.GrantedCheckout(
                        repositoryID = body.requireString("repositoryID"),
                        path = body.requireString("path")
                    )
                    "checkout" -> Source.Checkout(path = body.requireString("path"))
                    "clone" -> Source.Clone(
                        slug = body.requireString("slug"),
                        destination = body.requireString("destination"),
                        isFork = body.requireBoolean("isFork"),
                        visibility = jsonDecoder.json.decodeFromJsonElement(
                            Visibility.serializer(),
                            body["visibility"] ?: throw SerializationException("Missing 'visibility'")
                        )
                    )
                    else -> Source.Unsupported
                }
            }.getOrDefault(Source.Unsupported)
        }
    }
}

object GlobalChatTaskProposalSerializer : KSerializer<GlobalChatTaskProposal> {
    override val descriptor: SerialDescriptor = buildClassSerialDescriptor("GlobalChatTaskProposal")

    override fun serialize(encoder: Encoder, value: GlobalChatTaskProposal) {
        val jsonEncoder = encoder as? JsonEncoder
            ?: throw SerializationException("GlobalChatTaskProposal only supports JSON")
        val repositoryID = when (val s = value.source) {
            is GlobalChatTaskProposal.Source.Granted -> s.repositoryID
            else -> value.id
        }
        jsonEncoder.encodeJsonElement(
            buildJsonObject {
                put("id", value.id)
                put("source", jsonEncoder.json.encodeToJsonElement(GlobalChatTaskProposal.Source.serializer(), value.source))
                put("repositoryID", repositoryID)
                put("repositoryName", value.repositoryName)
                put("title", value.title)
                put("prompt", value.prompt)
            }
        )
    }

    override fun deserialize(decoder: Decoder): GlobalChatTaskProposal {
        val jsonDecoder = decoder as? JsonDecoder
            ?: throw SerializationException("GlobalChatTaskProposal only supports JSON")
        val obj = jsonDecoder.decodeJsonElement().jsonObject
        val id = obj.requireString("id")
        val repositoryID = obj.requireString("repositoryID")
        val source = if (obj.containsKey("source")) {
            runCatching {
                jsonDecoder.json.decodeFromJsonElement(
                    GlobalChatTaskProposal.Source.serializer(),
                    obj.getValue("source")
                )
            }.getOrDefault(GlobalChatTaskProposal.Source.Unsupported)
        } else {
            GlobalChatTaskProposal.Source.Granted(repositoryID = repositoryID)
        }
        return GlobalChatTaskProposal(
            id = id,
            source = source,
            repositoryName = obj.requireString("repositoryName"),
            title = obj.requireString("title"),
            prompt = obj.requireString("prompt")
        )
    }
}

@Serializable
data class GlobalChatDiff(
    val workspaceID: String,
    val surfaceID: String,
    val files: List<File>,
    val omittedFiles: Int,
    val note: Note? = null,
    val comments: List<Comment>? = null,
    val worktree: String? = null
) {
    @Serializable
    enum class Note {
        @SerialName("notRepository") NOT_REPOSITORY,
        @SerialName("failed") FAILED
    }

    @Serializable
    enum class Status {
        @SerialName("added") ADDED,
        @SerialName("modified") MODIFIED,
        @SerialName("deleted") DELETED,
        @SerialName("renamed") RENAMED
    }

    @Serializable
    enum class Skip {
        @SerialName("binary") BINARY,
        @SerialName("tooLarge") TOO_LARGE,
        @SerialName("untracked") UNTRACKED,
        @SerialName("truncated") TRUNCATED
    }

    @Serializable
    data class Hunk(
        val header: String,
        val lines: List<String>
    ) {
        fun newLineNumbers(): List<Int> {
            val plus = header.split(' ').firstOrNull { it.startsWith("+") } ?: return emptyList()
            val start = plus.drop(1).split(',').firstOrNull()?.toIntOrNull() ?: return emptyList()
            var next = start
            return lines.map { line ->
                if (line.startsWith("-")) {
                    maxOf(next - 1, 1)
                } else {
                    val current = maxOf(next, 1)
                    next += 1
                    current
                }
            }
        }
    }

    @Serializable
    data class File(
        val path: String,
        val oldPath: String? = null,
        val status: Status,
        val additions: Int,
        val deletions: Int,
        val hunks: List<Hunk>,
        val skip: Skip? = null,
        val revision: String? = null
    )

    @Serializable
    data class Comment(
        val id: String,
        val filePath: String,
        val startLine: Int,
        val endLine: Int,
        val text: String,
        val isStale: Boolean
    )
}

@Serializable(with = LiveTerminalFrameSerializer::class)
sealed interface LiveTerminalFrame {
    data class Screen(val screen: LiveTerminalScreen) : LiveTerminalFrame
    data object Heartbeat : LiveTerminalFrame
    data class End(val reason: LiveTerminalEnd) : LiveTerminalFrame
}

object LiveTerminalFrameSerializer : KSerializer<LiveTerminalFrame> {
    override val descriptor: SerialDescriptor = buildClassSerialDescriptor("LiveTerminalFrame")

    override fun serialize(encoder: Encoder, value: LiveTerminalFrame) {
        val jsonEncoder = encoder as? JsonEncoder
            ?: throw SerializationException("LiveTerminalFrame only supports JSON")
        when (value) {
            is LiveTerminalFrame.Screen -> jsonEncoder.encodeSwiftUnlabeledEnum(
                "screen",
                jsonEncoder.json.encodeToJsonElement(LiveTerminalScreen.serializer(), value.screen)
            )
            LiveTerminalFrame.Heartbeat -> jsonEncoder.encodeSwiftEnum("heartbeat")
            is LiveTerminalFrame.End -> jsonEncoder.encodeSwiftUnlabeledEnum(
                "end",
                jsonEncoder.json.encodeToJsonElement(LiveTerminalEnd.serializer(), value.reason)
            )
        }
    }

    override fun deserialize(decoder: Decoder): LiveTerminalFrame {
        val jsonDecoder = decoder as? JsonDecoder
            ?: throw SerializationException("LiveTerminalFrame only supports JSON")
        val (key, body) = jsonDecoder.decodeSwiftEnumEntry()
        return when (key) {
            "screen" -> LiveTerminalFrame.Screen(
                jsonDecoder.json.decodeFromJsonElement(LiveTerminalScreen.serializer(), body.requireUnlabeled())
            )
            "heartbeat" -> LiveTerminalFrame.Heartbeat
            "end" -> LiveTerminalFrame.End(
                jsonDecoder.json.decodeFromJsonElement(LiveTerminalEnd.serializer(), body.requireUnlabeled())
            )
            else -> throw SerializationException("Unknown LiveTerminalFrame case '$key'")
        }
    }
}

@Serializable
data class LiveTerminalStyledScreen(
    val fg: String? = null,
    val bg: String? = null,
    val altScreen: Boolean? = null,
    val cursor: Cursor? = null,
    val palette: List<Style> = emptyList(),
    val lines: List<List<Run>> = emptyList()
) {
    @Serializable
    data class Style(
        val fg: String? = null,
        val bg: String? = null,
        val flags: Int = 0
    ) {
        companion object {
            const val BOLD = 1 shl 0
            const val FAINT = 1 shl 1
            const val ITALIC = 1 shl 2
            const val UNDERLINE = 1 shl 3
            const val INVERSE = 1 shl 4
            const val STRIKETHROUGH = 1 shl 5
        }
    }

    @Serializable
    data class Run(
        val t: String,
        val s: Int = 0,
        val c: Int? = null,
        val w: Int? = null
    )

    @Serializable
    data class Cursor(
        val row: Int,
        val column: Int,
        val visible: Boolean
    )
}

@Serializable
data class LiveTerminalScreen(
    val surfaceID: String,
    val title: String,
    val text: String,
    val columns: Int? = null,
    val rows: Int? = null,
    val styled: LiveTerminalStyledScreen? = null
)

@Serializable
enum class LiveTerminalEnd {
    @SerialName("unavailable") UNAVAILABLE,
    @SerialName("authPrompt") AUTH_PROMPT
}

@Serializable(with = LiveTerminalInputSerializer::class)
sealed interface LiveTerminalInput {
    data class Text(val value: String) : LiveTerminalInput
    data class Paste(val value: String) : LiveTerminalInput
    data class Key(val key: LiveTerminalKey) : LiveTerminalInput
    data class Control(val letter: String) : LiveTerminalInput

    val isAcceptable: Boolean
        get() = when (this) {
            is Text -> value.isNotEmpty() && value.toByteArray(StandardCharsets.UTF_8).size <= MAXIMUM_TEXT_BYTES
            is Paste -> value.isNotEmpty() && value.toByteArray(StandardCharsets.UTF_8).size <= MAXIMUM_PASTE_BYTES
            is Key -> true
            is Control -> letter.length == 1 && letter[0] in 'a'..'z'
        }

    companion object {
        const val MAXIMUM_TEXT_BYTES = 4 * 1024
        const val MAXIMUM_PASTE_BYTES = 6 * 1024
    }
}

object LiveTerminalInputSerializer : KSerializer<LiveTerminalInput> {
    override val descriptor: SerialDescriptor = buildClassSerialDescriptor("LiveTerminalInput")

    override fun serialize(encoder: Encoder, value: LiveTerminalInput) {
        val jsonEncoder = encoder as? JsonEncoder
            ?: throw SerializationException("LiveTerminalInput only supports JSON")
        when (value) {
            is LiveTerminalInput.Text -> jsonEncoder.encodeSwiftUnlabeledEnum("text", JsonPrimitive(value.value))
            is LiveTerminalInput.Paste -> jsonEncoder.encodeSwiftUnlabeledEnum("paste", JsonPrimitive(value.value))
            is LiveTerminalInput.Key -> jsonEncoder.encodeSwiftUnlabeledEnum(
                "key",
                jsonEncoder.json.encodeToJsonElement(LiveTerminalKey.serializer(), value.key)
            )
            is LiveTerminalInput.Control -> jsonEncoder.encodeSwiftUnlabeledEnum(
                "control",
                JsonPrimitive(value.letter)
            )
        }
    }

    override fun deserialize(decoder: Decoder): LiveTerminalInput {
        val jsonDecoder = decoder as? JsonDecoder
            ?: throw SerializationException("LiveTerminalInput only supports JSON")
        val (key, body) = jsonDecoder.decodeSwiftEnumEntry()
        val payload = body.requireUnlabeled()
        return when (key) {
            "text" -> LiveTerminalInput.Text(payload.jsonPrimitive.content)
            "paste" -> LiveTerminalInput.Paste(payload.jsonPrimitive.content)
            "key" -> LiveTerminalInput.Key(
                jsonDecoder.json.decodeFromJsonElement(LiveTerminalKey.serializer(), payload)
            )
            "control" -> LiveTerminalInput.Control(payload.jsonPrimitive.content)
            else -> throw SerializationException("Unknown LiveTerminalInput case '$key'")
        }
    }
}

@Serializable
enum class LiveTerminalKey {
    @SerialName("enter") ENTER,
    @SerialName("tab") TAB,
    @SerialName("escape") ESCAPE,
    @SerialName("backspace") BACKSPACE,
    @SerialName("up") UP,
    @SerialName("down") DOWN,
    @SerialName("left") LEFT,
    @SerialName("right") RIGHT,
    @SerialName("ctrlC") CTRL_C,
    @SerialName("ctrlD") CTRL_D
}

@Serializable
data class MobileChatOpenWorkspaces(
    val items: List<MobileChatWorkspace>,
    val hasMore: Boolean
)

@Serializable
data class MobileChatWorkspace(
    val id: String,
    val title: String,
    val activity: Activity? = null,
    val referenceID: String? = null
) {
    @Serializable
    enum class Activity {
        @SerialName("working") WORKING,
        @SerialName("blocked") BLOCKED,
        @SerialName("idle") IDLE
    }
}

@Serializable
data class MobileChatRepository(
    val id: String,
    val name: String
)

@Serializable
data class MobileChatJob(
    val id: String,
    val repositoryID: String,
    val title: String,
    val state: MobileChatJobState,
    val updatedAt: Double,
    val workspaceReference: String? = null,
    val workspaceScoped: Boolean? = null
)

@Serializable
enum class MobileChatJobState {
    @SerialName("queued") QUEUED,
    @SerialName("running") RUNNING,
    @SerialName("ready") READY,
    @SerialName("interrupted") INTERRUPTED,
    @SerialName("failed") FAILED;

    val isActive: Boolean
        get() = this == QUEUED || this == RUNNING
}

@Serializable
data class MobileChatConversation(
    val job: MobileChatJob,
    val messages: List<MobileChatMessage>,
    val hasEarlier: Boolean
)

@Serializable
data class MobileChatMessage(
    val id: String,
    val role: MobileChatRole,
    val text: String,
    val createdAt: Double
)

@Serializable
enum class MobileChatRole {
    @SerialName("user") USER,
    @SerialName("assistant") ASSISTANT,
    @SerialName("system") SYSTEM
}

data class MobileChatPairingCode(
    val ticket: String,
    val token: String,
    val macName: String
) {
    fun toUrl(): String {
        val enc = { s: String -> URLEncoder.encode(s, StandardCharsets.UTF_8.name()).replace("+", "%20") }
        return "programa-pair://pair?v=1&t=${enc(ticket)}&k=${enc(token)}&n=${enc(macName)}"
    }

    companion object {
        private const val MAX_CODE_BYTES = 4096
        private const val MAX_NAME_BYTES = 256
        private const val TOKEN_HEX_LENGTH = 64

        fun parse(raw: String): MobileChatPairingCode? {
            val text = raw.trim()
            if (text.isEmpty() || text.toByteArray(StandardCharsets.UTF_8).size > MAX_CODE_BYTES) return null

            val uri = try {
                URI(text)
            } catch (_: Exception) {
                return null
            }

            if (uri.scheme != "programa-pair") return null
            if (uri.host != "pair") return null
            if (!uri.rawPath.isNullOrEmpty()) return null
            if (uri.rawUserInfo != null) return null
            if (uri.port != -1) return null
            if (uri.rawFragment != null) return null

            val rawQuery = uri.rawQuery ?: return null
            val pairs = rawQuery.split('&')
            if (pairs.size != 4) return null

            val values = LinkedHashMap<String, String>(4)
            for (pair in pairs) {
                val eq = pair.indexOf('=')
                if (eq <= 0) return null
                val rawKey = pair.substring(0, eq)
                val rawValue = pair.substring(eq + 1)
                if (rawValue.isEmpty()) return null
                val key = decodeQueryComponent(rawKey) ?: return null
                val value = decodeQueryComponent(rawValue) ?: return null
                if (value.isEmpty() || values.containsKey(key)) return null
                values[key] = value
            }

            if (values["v"] != "1") return null
            val ticket = values["t"] ?: return null
            val token = values["k"] ?: return null
            val macName = values["n"] ?: return null

            val tokenBytes = token.toByteArray(StandardCharsets.UTF_8)
            if (tokenBytes.size != TOKEN_HEX_LENGTH) return null
            if (!tokenBytes.all { b -> (b in 48..57) || (b in 97..102) }) return null
            if (macName.toByteArray(StandardCharsets.UTF_8).size > MAX_NAME_BYTES) return null

            return MobileChatPairingCode(ticket = ticket, token = token, macName = macName)
        }

        private fun decodeQueryComponent(component: String): String? = try {
            // Preserve '+' literally (RFC 3986 / Swift URLComponents behavior) while decoding %XX.
            URLDecoder.decode(component.replace("+", "%2B"), StandardCharsets.UTF_8.name())
        } catch (_: Exception) {
            null
        }
    }
}
