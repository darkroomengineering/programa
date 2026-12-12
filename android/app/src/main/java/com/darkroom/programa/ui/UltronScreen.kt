package com.darkroom.programa.ui

import androidx.compose.animation.AnimatedVisibility
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.Send
import androidx.compose.material.icons.filled.Check
import androidx.compose.material.icons.filled.Close
import androidx.compose.material.icons.filled.KeyboardArrowDown
import androidx.compose.material.icons.filled.KeyboardArrowUp
import androidx.compose.material.icons.filled.MoreVert
import androidx.compose.material.icons.filled.Refresh
import androidx.compose.material.icons.filled.Stop
import androidx.compose.material.icons.filled.SwapHoriz
import androidx.compose.material.icons.filled.Terminal
import androidx.compose.material.icons.outlined.Settings
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.AssistChip
import androidx.compose.material3.Button
import androidx.compose.material3.Card
import androidx.compose.material3.CardDefaults
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.FilterChip
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBar
import androidx.compose.material3.minimumInteractiveComponentSize
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import com.darkroom.programa.store.CompanionStore
import com.darkroom.programa.store.CompanionUiState
import com.darkroom.programa.store.ConnectionState
import com.darkroom.programa.transport.PairedMac
import com.darkroom.programa.ui.theme.ProgramaColors
import com.darkroom.programa.wire.GlobalChatAction
import com.darkroom.programa.wire.GlobalChatArtifactSummary
import com.darkroom.programa.wire.GlobalChatCard
import com.darkroom.programa.wire.GlobalChatCardState
import com.darkroom.programa.wire.GlobalChatDiff
import com.darkroom.programa.wire.GlobalChatDigestEntry
import com.darkroom.programa.wire.GlobalChatIdentity
import com.darkroom.programa.wire.GlobalChatIssue
import com.darkroom.programa.wire.GlobalChatMessage
import com.darkroom.programa.wire.GlobalChatPersona
import com.darkroom.programa.wire.GlobalChatPrompt
import com.darkroom.programa.wire.GlobalChatProvider
import com.darkroom.programa.wire.GlobalChatRequest
import com.darkroom.programa.wire.GlobalChatResponse
import com.darkroom.programa.wire.GlobalChatSnapshot
import com.darkroom.programa.wire.GlobalChatSurface
import com.darkroom.programa.wire.GlobalChatTaskProposal
import com.darkroom.programa.wire.GlobalChatWorkspace
import com.darkroom.programa.wire.MobileChatWire
import com.darkroom.programa.wire.MobileChatWorkspace
import com.darkroom.programa.wire.UltronProofKind
import com.darkroom.programa.wire.UltronProofReceipt
import com.darkroom.programa.wire.UltronProofVerdict
import kotlinx.coroutines.launch
import java.nio.charset.StandardCharsets
import java.time.Instant
import java.time.ZoneId
import java.time.format.DateTimeFormatter
import java.time.format.FormatStyle

private enum class DigestDrawerTab {
    NEEDS_YOU,
    RESOLVED
}

private data class WaitingPromptItem(
    val workspace: GlobalChatWorkspace,
    val surface: GlobalChatSurface,
    val prompt: GlobalChatPrompt
)

private data class ResolvedHistoryItem(
    val id: String,
    val workspaceID: String?,
    val surfaceID: String?,
    val workspaceTitle: String,
    val surfaceTitle: String?,
    val summary: String,
    val outcome: String,
    val resolvedBy: String?,
    val timestamp: Double
)

private enum class ArtifactViewMode {
    DOCUMENT,
    DIFF
}

private data class ProviderSwitchRequest(
    val targetProvider: GlobalChatProvider,
    val providerRevision: String
)

private data class MentionQuery(
    val startIndex: Int,
    val prefix: String
)

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun UltronScreen(
    store: CompanionStore,
    uiState: CompanionUiState,
    mac: PairedMac,
    onOpenWorkspace: (workspaceID: String, surfaceID: String?) -> Unit,
    onOpenSettings: () -> Unit,
    onForgetMac: () -> Unit
) {
    val scope = rememberCoroutineScope()
    val snapshot = uiState.globalSnapshot
    val identity = snapshot?.identity ?: GlobalChatIdentity.STANDARD
    val persona = snapshot?.persona ?: GlobalChatPersona.OVERSEER
    val listState = rememberLazyListState()

    var draft by remember { mutableStateOf("") }
    var sending by remember { mutableStateOf(false) }
    var retryingSnapshot by remember { mutableStateOf(false) }
    var menuExpanded by remember { mutableStateOf(false) }
    var digestExpanded by remember { mutableStateOf(false) }
    var selectedDigestTab by remember { mutableStateOf(DigestDrawerTab.NEEDS_YOU) }
    var busyPromptIDs by remember { mutableStateOf(emptySet<String>()) }
    var selectedWorkspaceID by remember { mutableStateOf<String?>(null) }
    var mentionPickerOpen by remember { mutableStateOf(false) }
    var selectedArtifact by remember { mutableStateOf<GlobalChatArtifactSummary?>(null) }
    var pendingProviderSwitch by remember { mutableStateOf<ProviderSwitchRequest?>(null) }
    var handoffNotes by remember { mutableStateOf("") }
    var switchingProvider by remember { mutableStateOf(false) }

    var earlierMessages by remember(snapshot?.clearedThrough) { mutableStateOf<List<GlobalChatMessage>>(emptyList()) }
    var loadingEarlier by remember(snapshot?.clearedThrough) { mutableStateOf(false) }
    var earlierExhausted by remember(snapshot?.clearedThrough) { mutableStateOf(false) }

    LaunchedEffect(snapshot == null, uiState.globalIssue == null) {
        if (snapshot == null && uiState.globalIssue == null) {
            store.refreshGlobalSnapshot()
        }
    }

    val snapshotMessages = snapshot?.messages.orEmpty()
    val allMessages = remember(earlierMessages, snapshotMessages) {
        if (earlierMessages.isEmpty()) {
            snapshotMessages
        } else {
            val seen = HashSet<String>(earlierMessages.size + snapshotMessages.size)
            buildList {
                earlierMessages.forEach { msg -> if (seen.add(msg.id)) add(msg) }
                snapshotMessages.forEach { msg -> if (seen.add(msg.id)) add(msg) }
            }
        }
    }
    val canLoadEarlier = snapshot?.hasEarlier == true && !earlierExhausted && allMessages.isNotEmpty()
    val latestUserMessageId = remember(allMessages) {
        allMessages.lastOrNull { it.role == GlobalChatMessage.Role.USER }?.id
    }
    val workspaces = snapshot?.workspaces.orEmpty()
    val workspacesById = remember(workspaces) { workspaces.associateBy { it.id } }

    val pendingCards = remember(snapshot?.cards) {
        snapshot?.cards.orEmpty().filter {
            it.state.isPending && it.content !is GlobalChatCard.Content.Unsupported
        }
    }

    val waitingPrompts = remember(workspaces) {
        workspaces.flatMap { workspace ->
            workspace.surfaces.mapNotNull { surface ->
                surface.prompt?.let { prompt ->
                    WaitingPromptItem(workspace = workspace, surface = surface, prompt = prompt)
                }
            }
        }
    }

    val usageLimits = snapshot?.usageLimits.orEmpty()

    val readyPrWorkspaces = remember(workspaces) {
        workspaces.filter { it.readyPullRequest != null }
    }

    val resolvedHistory = remember(snapshot?.resolvedDecisions, snapshot?.cards) {
        buildResolvedHistory(snapshot)
    }

    val trailingMention = remember(draft, workspaces) {
        extractTrailingMentionQuery(draft, workspaces)
    }

    val matchingMentionWorkspaces = remember(workspaces, trailingMention, mentionPickerOpen) {
        when {
            workspaces.isEmpty() -> emptyList()
            trailingMention != null -> {
                val query = trailingMention.prefix.trim()
                if (query.isEmpty()) {
                    workspaces
                } else {
                    workspaces
                        .filter { it.title.contains(query, ignoreCase = true) }
                        .sortedByDescending { it.title.startsWith(query, ignoreCase = true) }
                }
            }
            mentionPickerOpen -> workspaces
            else -> emptyList()
        }
    }

    val artifacts = remember(snapshot?.supportsArtifacts, snapshot?.artifacts) {
        if (snapshot?.supportsArtifacts == true) snapshot.artifacts.orEmpty() else emptyList()
    }

    val showMentionBar = workspaces.isNotEmpty() && (trailingMention != null || mentionPickerOpen)

    val latestMessageId = snapshotMessages.lastOrNull()?.id
    LaunchedEffect(latestMessageId, pendingCards.size) {
        val headerItems = if (canLoadEarlier) 1 else 0
        val total = headerItems + allMessages.size + pendingCards.size
        if (total > 0) {
            listState.animateScrollToItem(total - 1)
        }
    }

    fun beginProviderSwitch(provider: GlobalChatProvider, currentSnapshot: GlobalChatSnapshot) {
        if (provider == currentSnapshot.provider) {
            scope.launch {
                store.global(
                    GlobalChatRequest.SwitchProvider(
                        id = MobileChatWire.newUuid(),
                        provider = provider,
                        handoff = "",
                        providerRevision = currentSnapshot.providerRevision
                    )
                )
            }
            return
        }
        val parts = buildList {
            currentSnapshot.messages.lastOrNull { it.role == GlobalChatMessage.Role.USER }?.let {
                add("Latest request: ${it.text.take(180)}")
            }
            currentSnapshot.messages.lastOrNull { it.role == GlobalChatMessage.Role.ASSISTANT }?.let {
                add("Latest reply: ${it.text.take(180)}")
            }
        }
        handoffNotes = parts.joinToString("\n\n")
        pendingProviderSwitch = ProviderSwitchRequest(
            targetProvider = provider,
            providerRevision = currentSnapshot.providerRevision
        )
    }

    fun loadEarlierMessages() {
        val beforeId = allMessages.firstOrNull()?.id ?: return
        if (loadingEarlier || earlierExhausted) return
        loadingEarlier = true
        scope.launch {
            val response = store.global(GlobalChatRequest.History(before = beforeId))
            if (response is GlobalChatResponse.Messages) {
                val existingIds = allMessages.mapTo(HashSet()) { it.id }
                val older = response.messages.filter { !existingIds.contains(it.id) }
                if (older.isEmpty()) {
                    earlierExhausted = true
                } else {
                    earlierMessages = older + earlierMessages
                }
            }
            loadingEarlier = false
        }
    }

    fun sendMessage() {
        val text = draft.trim()
        val revision = snapshot?.providerRevision ?: return
        if (text.isEmpty() || sending) return
        val targetWorkspaceID = selectedWorkspaceID
        draft = ""
        selectedWorkspaceID = null
        mentionPickerOpen = false
        sending = true
        scope.launch {
            store.global(
                GlobalChatRequest.Send(
                    id = MobileChatWire.newUuid(),
                    text = text,
                    workspaceID = targetWorkspaceID,
                    providerRevision = revision
                )
            )
            sending = false
        }
    }

    fun selectMentionWorkspace(workspace: GlobalChatWorkspace) {
        val token = "${formatWorkspaceMention(workspace.title)} "
        draft = if (trailingMention != null) {
            draft.substring(0, trailingMention.startIndex) + token
        } else if (draft.isEmpty()) {
            token
        } else if (draft.last().isWhitespace()) {
            draft + token
        } else {
            "$draft $token"
        }
        selectedWorkspaceID = if (draft.trimStart().startsWith("/reroute", ignoreCase = true)) {
            null
        } else {
            workspace.id
        }
        mentionPickerOpen = false
    }

    Scaffold(
        modifier = Modifier.imePadding(),
        topBar = {
            TopAppBar(
                title = {
                    val label = if (identity.emoji.isNotEmpty()) "${identity.emoji} ${identity.name}" else "Ultron"
                    Text(label)
                },
                actions = {
                    IconButton(
                        onClick = onOpenSettings,
                        modifier = Modifier.minimumInteractiveComponentSize()
                    ) {
                        Icon(Icons.Outlined.Settings, contentDescription = "Settings")
                    }
                    Box {
                        IconButton(
                            onClick = { menuExpanded = true },
                            modifier = Modifier.minimumInteractiveComponentSize()
                        ) {
                            Icon(Icons.Default.MoreVert, contentDescription = mac.name)
                        }
                        DropdownMenu(
                            expanded = menuExpanded,
                            onDismissRequest = { menuExpanded = false }
                        ) {
                            DropdownMenuItem(
                                text = { Text("Refresh") },
                                leadingIcon = { Icon(Icons.Default.Refresh, contentDescription = null) },
                                onClick = {
                                    menuExpanded = false
                                    scope.launch {
                                        store.refresh()
                                        store.refreshGlobalSnapshot()
                                    }
                                }
                            )
                            if (snapshot != null) {
                                HorizontalDivider()
                                GlobalChatProvider.entries.forEach { provider ->
                                    val isCurrent = snapshot.provider == provider
                                    val canSelect = !isCurrent || snapshot.providerChoice != true
                                    DropdownMenuItem(
                                        text = {
                                            Text(
                                                if (isCurrent) {
                                                    "Provider: ${provider.title}"
                                                } else {
                                                    "Switch to ${provider.title}…"
                                                }
                                            )
                                        },
                                        leadingIcon = {
                                            if (isCurrent) {
                                                Icon(Icons.Default.Check, contentDescription = null)
                                            } else {
                                                Icon(Icons.Default.SwapHoriz, contentDescription = null)
                                            }
                                        },
                                        enabled = canSelect,
                                        onClick = {
                                            menuExpanded = false
                                            beginProviderSwitch(provider, snapshot)
                                        }
                                    )
                                }
                                HorizontalDivider()
                            }
                            if (snapshot?.supportsClear == true) {
                                DropdownMenuItem(
                                    text = { Text("Clear Chat") },
                                    onClick = {
                                        menuExpanded = false
                                        scope.launch {
                                            store.global(GlobalChatRequest.Clear(id = MobileChatWire.newUuid()))
                                        }
                                    }
                                )
                            }
                            DropdownMenuItem(
                                text = { Text("Forget ${mac.name}…", color = MaterialTheme.colorScheme.error) },
                                onClick = {
                                    menuExpanded = false
                                    onForgetMac()
                                }
                            )
                        }
                    }
                }
            )
        }
    ) { padding ->
        Column(
            modifier = Modifier
                .fillMaxSize()
                .padding(padding)
        ) {
            if (snapshot != null) {
                LiveDigestDecisionCard(
                    snapshot = snapshot,
                    expanded = digestExpanded,
                    selectedTab = selectedDigestTab,
                    waitingPrompts = waitingPrompts,
                    pendingCards = pendingCards,
                    usageLimits = usageLimits,
                    readyPrWorkspaces = readyPrWorkspaces,
                    resolvedHistory = resolvedHistory,
                    busyPromptIDs = busyPromptIDs,
                    onToggleExpanded = { digestExpanded = !digestExpanded },
                    onSelectTab = { selectedDigestTab = it },
                    onAnswerPrompt = { promptID, allow ->
                        busyPromptIDs = busyPromptIDs + promptID
                        scope.launch {
                            store.global(GlobalChatRequest.Answer(promptID = promptID, allow = allow))
                            store.refreshGlobalSnapshot()
                            busyPromptIDs = busyPromptIDs - promptID
                        }
                    },
                    onPickPrompt = { promptID, number ->
                        busyPromptIDs = busyPromptIDs + promptID
                        scope.launch {
                            store.global(GlobalChatRequest.Pick(promptID = promptID, number = number))
                            store.refreshGlobalSnapshot()
                            busyPromptIDs = busyPromptIDs - promptID
                        }
                    },
                    onCardAction = { req ->
                        scope.launch {
                            store.global(req)
                            store.refreshGlobalSnapshot()
                        }
                    },
                    onQuickShipPr = { workspace, prLabel ->
                        draft = "${formatWorkspaceMention(workspace.title)} ship $prLabel"
                        selectedWorkspaceID = workspace.id
                        mentionPickerOpen = false
                        digestExpanded = false
                    },
                    onOpenWorkspace = { workspaceID, surfaceID ->
                        digestExpanded = false
                        onOpenWorkspace(workspaceID, surfaceID)
                    }
                )
            }

            Box(
                modifier = Modifier
                    .weight(1f)
                    .fillMaxWidth()
            ) {
                val offline = uiState.connection as? ConnectionState.Offline
                when {
                    snapshot == null && uiState.globalIssue != null -> {
                        GlobalIssueStateCard(
                            issue = uiState.globalIssue,
                            retrying = retryingSnapshot,
                            onRetry = {
                                retryingSnapshot = true
                                scope.launch {
                                    store.refresh()
                                    store.refreshGlobalSnapshot()
                                    retryingSnapshot = false
                                }
                            },
                            modifier = Modifier
                                .align(Alignment.Center)
                                .padding(horizontal = 24.dp)
                        )
                    }
                    snapshot == null && offline != null -> {
                        GlobalIssueStateCard(
                            issue = GlobalChatIssue.UNAVAILABLE,
                            detailOverride = offline.issue.label,
                            retrying = retryingSnapshot,
                            onRetry = {
                                retryingSnapshot = true
                                scope.launch {
                                    store.refresh()
                                    store.refreshGlobalSnapshot()
                                    retryingSnapshot = false
                                }
                            },
                            modifier = Modifier
                                .align(Alignment.Center)
                                .padding(horizontal = 24.dp)
                        )
                    }
                    snapshot == null -> {
                        CircularProgressIndicator(modifier = Modifier.align(Alignment.Center))
                    }
                    allMessages.isEmpty() && pendingCards.isEmpty() -> {
                        Column(
                            modifier = Modifier
                                .align(Alignment.Center)
                                .padding(horizontal = 32.dp),
                            horizontalAlignment = Alignment.CenterHorizontally,
                            verticalArrangement = Arrangement.spacedBy(8.dp)
                        ) {
                            Text(
                                text = persona.emptyTitle(identity.name),
                                style = MaterialTheme.typography.headlineSmall
                            )
                            Text(
                                text = persona.emptySubtitle,
                                style = MaterialTheme.typography.bodyMedium,
                                color = MaterialTheme.colorScheme.onSurfaceVariant
                            )
                        }
                    }
                    else -> {
                        LazyColumn(
                            state = listState,
                            modifier = Modifier.fillMaxSize(),
                            contentPadding = PaddingValues(horizontal = 16.dp, vertical = 12.dp),
                            verticalArrangement = Arrangement.spacedBy(10.dp)
                        ) {
                            if (canLoadEarlier) {
                                item(key = "load-earlier") {
                                    Box(
                                        modifier = Modifier.fillMaxWidth(),
                                        contentAlignment = Alignment.Center
                                    ) {
                                        OutlinedButton(
                                            onClick = { loadEarlierMessages() },
                                            enabled = !loadingEarlier,
                                            modifier = Modifier.minimumInteractiveComponentSize()
                                        ) {
                                            if (loadingEarlier) {
                                                CircularProgressIndicator(
                                                    modifier = Modifier.size(16.dp),
                                                    strokeWidth = 2.dp
                                                )
                                                Spacer(Modifier.width(8.dp))
                                                Text("Loading…")
                                            } else {
                                                Text("Load earlier messages")
                                            }
                                        }
                                    }
                                }
                            }
                            items(allMessages, key = { it.id }) { message ->
                                ChatMessageBubble(
                                    message = message,
                                    workspacesById = workspacesById,
                                    canReroute = workspaces.isNotEmpty() && message.id == latestUserMessageId,
                                    onReroute = {
                                        draft = "/reroute @"
                                        selectedWorkspaceID = null
                                        mentionPickerOpen = false
                                    },
                                    onOpenWorkspace = onOpenWorkspace
                                )
                            }
                            items(pendingCards, key = { "card-${it.id}" }) { card ->
                                PendingCardView(
                                    card = card,
                                    onAction = { req ->
                                        scope.launch { store.global(req) }
                                    },
                                    onOpenWorkspace = onOpenWorkspace
                                )
                            }
                        }
                    }
                }
            }

            HorizontalDivider()
            Surface(tonalElevation = 2.dp) {
                Column(modifier = Modifier.fillMaxWidth()) {
                    if (showMentionBar) {
                        MentionSuggestionBar(
                            workspaces = matchingMentionWorkspaces,
                            selectedWorkspaceID = selectedWorkspaceID,
                            onSelect = { selectMentionWorkspace(it) }
                        )
                    } else {
                        if (artifacts.isNotEmpty() && selectedWorkspaceID == null) {
                            Row(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .horizontalScroll(rememberScrollState())
                                    .padding(horizontal = 12.dp, vertical = 4.dp),
                                horizontalArrangement = Arrangement.spacedBy(8.dp),
                                verticalAlignment = Alignment.CenterVertically
                            ) {
                                artifacts.forEach { artifact ->
                                    AssistChip(
                                        onClick = { selectedArtifact = artifact },
                                        label = {
                                            Text(
                                                text = "${artifact.title} v${artifact.latestVersion}",
                                                maxLines = 1,
                                                overflow = TextOverflow.Ellipsis
                                            )
                                        },
                                        modifier = Modifier.minimumInteractiveComponentSize()
                                    )
                                }
                            }
                        }
                        val activeWorkspace = selectedWorkspaceID?.let { workspacesById[it] }
                        if (activeWorkspace != null) {
                            Row(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .padding(horizontal = 12.dp, vertical = 2.dp),
                                verticalAlignment = Alignment.CenterVertically
                            ) {
                                FilterChip(
                                    selected = true,
                                    onClick = { selectedWorkspaceID = null },
                                    label = {
                                        Text(
                                            text = "Target: @${activeWorkspace.title}",
                                            maxLines = 1,
                                            overflow = TextOverflow.Ellipsis
                                        )
                                    },
                                    trailingIcon = {
                                        Icon(
                                            imageVector = Icons.Default.Close,
                                            contentDescription = "Clear target workspace",
                                            modifier = Modifier.size(16.dp)
                                        )
                                    },
                                    modifier = Modifier.minimumInteractiveComponentSize()
                                )
                            }
                        }
                    }

                    Row(
                        modifier = Modifier
                            .fillMaxWidth()
                            .padding(horizontal = 12.dp, vertical = 8.dp),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(8.dp)
                    ) {
                        if (workspaces.isNotEmpty()) {
                            IconButton(
                                onClick = { mentionPickerOpen = !mentionPickerOpen },
                                modifier = Modifier
                                    .minimumInteractiveComponentSize()
                                    .semantics { contentDescription = "Mention workspace" }
                            ) {
                                Text(
                                    text = "@",
                                    style = MaterialTheme.typography.titleMedium,
                                    fontWeight = FontWeight.Bold,
                                    color = if (showMentionBar || selectedWorkspaceID != null) {
                                        MaterialTheme.colorScheme.primary
                                    } else {
                                        MaterialTheme.colorScheme.onSurfaceVariant
                                    }
                                )
                            }
                        }
                        OutlinedTextField(
                            value = draft,
                            onValueChange = { updated ->
                                draft = updated
                                if (updated.isEmpty()) {
                                    selectedWorkspaceID = null
                                }
                            },
                            placeholder = { Text(persona.composerPlaceholder(identity.name)) },
                            maxLines = 4,
                            keyboardOptions = KeyboardOptions(imeAction = ImeAction.Send),
                            keyboardActions = KeyboardActions(onSend = { sendMessage() }),
                            modifier = Modifier.weight(1f)
                        )
                        val runningTurn = snapshot?.runningTurn
                        if (runningTurn != null) {
                            IconButton(
                                onClick = {
                                    scope.launch {
                                        store.global(GlobalChatRequest.Stop(turnID = runningTurn))
                                    }
                                },
                                modifier = Modifier.minimumInteractiveComponentSize()
                            ) {
                                Icon(Icons.Default.Stop, contentDescription = "Stop")
                            }
                        } else {
                            IconButton(
                                onClick = { sendMessage() },
                                enabled = !sending && draft.trim().isNotEmpty() && snapshot != null,
                                modifier = Modifier.minimumInteractiveComponentSize()
                            ) {
                                Icon(Icons.AutoMirrored.Filled.Send, contentDescription = "Send")
                            }
                        }
                    }
                }
            }
        }
    }

    val openArtifact = selectedArtifact
    if (openArtifact != null) {
        ArtifactViewerDialog(
            artifact = openArtifact,
            store = store,
            onOpenWorkspace = {
                selectedArtifact = null
                onOpenWorkspace(openArtifact.workspaceID, openArtifact.surfaceID)
            },
            onDismiss = { selectedArtifact = null }
        )
    }

    val switchReq = pendingProviderSwitch
    if (switchReq != null) {
        val maxHandoffBytes = 2_000
        val currentBytes = handoffNotes.toByteArray(StandardCharsets.UTF_8).size
        val overLimit = currentBytes > maxHandoffBytes
        var providerSwitchError by remember(switchReq.targetProvider, switchReq.providerRevision) {
            mutableStateOf<String?>(null)
        }
        AlertDialog(
            onDismissRequest = {
                if (!switchingProvider) pendingProviderSwitch = null
            },
            title = { Text("Hand Off to ${switchReq.targetProvider.title}") },
            text = {
                Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
                    Text(
                        text = "${identity.name} starts a fresh ${switchReq.targetProvider.title} session. Only the notes below carry over.",
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant
                    )
                    OutlinedTextField(
                        value = handoffNotes,
                        onValueChange = {
                            handoffNotes = it
                            providerSwitchError = null
                        },
                        label = { Text("Handoff notes") },
                        placeholder = { Text("Optional context for the next provider") },
                        minLines = 3,
                        maxLines = 6,
                        enabled = !switchingProvider,
                        modifier = Modifier.fillMaxWidth()
                    )
                    Text(
                        text = "$currentBytes / $maxHandoffBytes bytes",
                        style = MaterialTheme.typography.labelSmall,
                        color = if (overLimit) {
                            MaterialTheme.colorScheme.error
                        } else {
                            MaterialTheme.colorScheme.onSurfaceVariant
                        }
                    )
                    providerSwitchError?.let { errorText ->
                        Text(
                            text = errorText,
                            style = MaterialTheme.typography.bodySmall,
                            color = MaterialTheme.colorScheme.error
                        )
                    }
                }
            },
            confirmButton = {
                Button(
                    onClick = {
                        switchingProvider = true
                        providerSwitchError = null
                        val trimmedNotes = handoffNotes.trim()
                        scope.launch {
                            val response = store.global(
                                GlobalChatRequest.SwitchProvider(
                                    id = MobileChatWire.newUuid(),
                                    provider = switchReq.targetProvider,
                                    handoff = trimmedNotes,
                                    providerRevision = switchReq.providerRevision
                                )
                            )
                            switchingProvider = false
                            when (response) {
                                is GlobalChatResponse.Snapshot -> {
                                    handoffNotes = ""
                                    pendingProviderSwitch = null
                                }
                                is GlobalChatResponse.Failure -> {
                                    providerSwitchError = when (response.issue) {
                                        GlobalChatIssue.DISABLED -> "On your computer, open Programa Settings → Integrations → Mobile Access and turn on Share Global Chat."
                                        GlobalChatIssue.BUSY -> "${identity.name} is busy. Try again in a moment."
                                        GlobalChatIssue.SIGN_IN_REQUIRED -> "Sign in to ${switchReq.targetProvider.title} on your Mac first."
                                        GlobalChatIssue.PROVIDER_UNAVAILABLE -> "${switchReq.targetProvider.title} is unavailable on your Mac."
                                        GlobalChatIssue.STALE -> "Provider changed on your Mac. Refresh and try again."
                                        else -> "Could not switch provider on your Mac. Try again."
                                    }
                                }
                                else -> {
                                    providerSwitchError = "Could not switch provider on your Mac. Try again."
                                }
                            }
                        }
                    },
                    enabled = !switchingProvider && !overLimit
                ) {
                    Text(if (switchingProvider) "Switching…" else "Switch to ${switchReq.targetProvider.title}")
                }
            },
            dismissButton = {
                TextButton(
                    onClick = { pendingProviderSwitch = null },
                    enabled = !switchingProvider
                ) {
                    Text("Cancel")
                }
            }
        )
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun ArtifactViewerDialog(
    artifact: GlobalChatArtifactSummary,
    store: CompanionStore,
    onOpenWorkspace: () -> Unit,
    onDismiss: () -> Unit
) {
    val versions = remember(artifact) {
        val list = artifact.versions.ifEmpty {
            (1..artifact.latestVersion.coerceAtLeast(1)).toList()
        }
        list.distinct().sorted()
    }
    var selectedVersion by remember(artifact) {
        mutableStateOf(artifact.latestVersion.coerceAtLeast(versions.lastOrNull() ?: 1))
    }
    var viewMode by remember(artifact) {
        mutableStateOf(
            if (artifact.latestVersion > 1) ArtifactViewMode.DIFF else ArtifactViewMode.DOCUMENT
        )
    }
    var compareFromVersion by remember(artifact, selectedVersion) {
        val previous = versions.lastOrNull { it < selectedVersion } ?: 0
        mutableStateOf(previous)
    }
    var diff by remember { mutableStateOf<GlobalChatDiff?>(null) }
    var loading by remember { mutableStateOf(true) }
    var loadFailed by remember { mutableStateOf(false) }

    val availableBaseVersions = remember(versions, selectedVersion) {
        listOf(0) + versions.filter { it < selectedVersion }
    }

    LaunchedEffect(artifact, selectedVersion, compareFromVersion, viewMode) {
        loading = true
        loadFailed = false
        val fromVersion = when (viewMode) {
            ArtifactViewMode.DOCUMENT -> 0
            ArtifactViewMode.DIFF -> compareFromVersion.coerceIn(0, selectedVersion)
        }
        val response = store.global(
            GlobalChatRequest.ArtifactDiff(
                workspaceID = artifact.workspaceID,
                surfaceID = artifact.surfaceID,
                slug = artifact.slug,
                fromVersion = fromVersion,
                toVersion = selectedVersion
            )
        )
        if (response is GlobalChatResponse.Diff) {
            diff = response.diff
            loadFailed = false
        } else {
            diff = null
            loadFailed = true
        }
        loading = false
    }

    Dialog(
        onDismissRequest = onDismiss,
        properties = DialogProperties(usePlatformDefaultWidth = false)
    ) {
        Scaffold(
            topBar = {
                TopAppBar(
                    title = {
                        Column {
                            Text(
                                text = "${artifact.title} v$selectedVersion",
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis
                            )
                            Text(
                                text = artifact.workspaceTitle,
                                style = MaterialTheme.typography.labelSmall,
                                color = MaterialTheme.colorScheme.onSurfaceVariant,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis
                            )
                        }
                    },
                    navigationIcon = {
                        IconButton(
                            onClick = onDismiss,
                            modifier = Modifier.minimumInteractiveComponentSize()
                        ) {
                            Icon(Icons.Default.Close, contentDescription = "Close")
                        }
                    },
                    actions = {
                        TextButton(
                            onClick = onOpenWorkspace,
                            modifier = Modifier.minimumInteractiveComponentSize()
                        ) {
                            Text("Workspace")
                        }
                    }
                )
            }
        ) { padding ->
            Column(
                modifier = Modifier
                    .fillMaxSize()
                    .padding(padding)
            ) {
                Column(
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(horizontal = 16.dp, vertical = 8.dp),
                    verticalArrangement = Arrangement.spacedBy(8.dp)
                ) {
                    if (!artifact.summary.isNullOrBlank()) {
                        Text(
                            text = artifact.summary,
                            style = MaterialTheme.typography.bodySmall,
                            color = MaterialTheme.colorScheme.onSurfaceVariant
                        )
                    }
                    Row(
                        horizontalArrangement = Arrangement.spacedBy(8.dp),
                        verticalAlignment = Alignment.CenterVertically
                    ) {
                        FilterChip(
                            selected = viewMode == ArtifactViewMode.DOCUMENT,
                            onClick = { viewMode = ArtifactViewMode.DOCUMENT },
                            label = { Text("Document") },
                            modifier = Modifier.minimumInteractiveComponentSize()
                        )
                        FilterChip(
                            selected = viewMode == ArtifactViewMode.DIFF,
                            onClick = { viewMode = ArtifactViewMode.DIFF },
                            label = { Text("Diff") },
                            modifier = Modifier.minimumInteractiveComponentSize()
                        )
                    }
                    if (versions.size > 1) {
                        Row(
                            modifier = Modifier
                                .fillMaxWidth()
                                .horizontalScroll(rememberScrollState()),
                            horizontalArrangement = Arrangement.spacedBy(6.dp),
                            verticalAlignment = Alignment.CenterVertically
                        ) {
                            Text(
                                text = "Version:",
                                style = MaterialTheme.typography.labelMedium,
                                color = MaterialTheme.colorScheme.onSurfaceVariant
                            )
                            versions.forEach { version ->
                                FilterChip(
                                    selected = version == selectedVersion,
                                    onClick = {
                                        selectedVersion = version
                                        if (version <= 1 && viewMode == ArtifactViewMode.DIFF) {
                                            viewMode = ArtifactViewMode.DOCUMENT
                                        }
                                    },
                                    label = { Text("v$version") },
                                    modifier = Modifier.minimumInteractiveComponentSize()
                                )
                            }
                        }
                    }
                    if (viewMode == ArtifactViewMode.DIFF && availableBaseVersions.size > 1) {
                        Row(
                            modifier = Modifier
                                .fillMaxWidth()
                                .horizontalScroll(rememberScrollState()),
                            horizontalArrangement = Arrangement.spacedBy(6.dp),
                            verticalAlignment = Alignment.CenterVertically
                        ) {
                            Text(
                                text = "Compare from:",
                                style = MaterialTheme.typography.labelMedium,
                                color = MaterialTheme.colorScheme.onSurfaceVariant
                            )
                            availableBaseVersions.forEach { baseVersion ->
                                FilterChip(
                                    selected = baseVersion == compareFromVersion,
                                    onClick = { compareFromVersion = baseVersion },
                                    label = {
                                        Text(if (baseVersion == 0) "Empty" else "v$baseVersion")
                                    },
                                    modifier = Modifier.minimumInteractiveComponentSize()
                                )
                            }
                        }
                    }
                }

                HorizontalDivider()

                Box(
                    modifier = Modifier
                        .weight(1f)
                        .fillMaxWidth()
                ) {
                    when {
                        loading -> {
                            CircularProgressIndicator(modifier = Modifier.align(Alignment.Center))
                        }
                        loadFailed || diff == null -> {
                            Text(
                                text = "Could not load ${artifact.slug} v$selectedVersion.",
                                style = MaterialTheme.typography.bodyMedium,
                                color = MaterialTheme.colorScheme.onSurfaceVariant,
                                modifier = Modifier
                                    .align(Alignment.Center)
                                    .padding(24.dp)
                            )
                        }
                        else -> {
                            val currentDiff = diff!!
                            val allHunks = currentDiff.files.flatMap { it.hunks }
                            if (allHunks.isEmpty()) {
                                Text(
                                    text = if (viewMode == ArtifactViewMode.DOCUMENT) {
                                        "Document is empty."
                                    } else {
                                        "No changes between ${if (compareFromVersion == 0) "empty" else "v$compareFromVersion"} and v$selectedVersion."
                                    },
                                    style = MaterialTheme.typography.bodyMedium,
                                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                                    modifier = Modifier
                                        .align(Alignment.Center)
                                        .padding(24.dp)
                                )
                            } else if (viewMode == ArtifactViewMode.DOCUMENT) {
                                val documentText = remember(currentDiff) {
                                    allHunks
                                        .flatMap { it.lines }
                                        .filterNot { it.startsWith("-") }
                                        .joinToString("\n") { line ->
                                            if (line.startsWith("+") || line.startsWith(" ")) {
                                                line.drop(1)
                                            } else {
                                                line
                                            }
                                        }
                                }
                                SelectionContainer {
                                    Text(
                                        text = documentText,
                                        style = MaterialTheme.typography.bodyMedium,
                                        modifier = Modifier
                                            .fillMaxSize()
                                            .verticalScroll(rememberScrollState())
                                            .padding(16.dp)
                                    )
                                }
                            } else {
                                SelectionContainer {
                                    Column(
                                        modifier = Modifier
                                            .fillMaxSize()
                                            .verticalScroll(rememberScrollState())
                                            .horizontalScroll(rememberScrollState())
                                            .padding(16.dp),
                                        verticalArrangement = Arrangement.spacedBy(2.dp)
                                    ) {
                                        allHunks.forEach { hunk ->
                                            Text(
                                                text = hunk.header,
                                                style = MaterialTheme.typography.labelSmall,
                                                fontFamily = FontFamily.Monospace,
                                                color = MaterialTheme.colorScheme.primary,
                                                modifier = Modifier.padding(top = 6.dp, bottom = 2.dp)
                                            )
                                            hunk.lines.forEach { line ->
                                                val tint = when {
                                                    line.startsWith("+") -> ProgramaColors.DiffAdd
                                                    line.startsWith("-") -> ProgramaColors.DiffRemove
                                                    else -> MaterialTheme.colorScheme.onSurface
                                                }
                                                Text(
                                                    text = line,
                                                    style = MaterialTheme.typography.bodySmall,
                                                    fontFamily = FontFamily.Monospace,
                                                    color = tint
                                                )
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun LiveDigestDecisionCard(
    snapshot: GlobalChatSnapshot,
    expanded: Boolean,
    selectedTab: DigestDrawerTab,
    waitingPrompts: List<WaitingPromptItem>,
    pendingCards: List<GlobalChatCard>,
    usageLimits: List<GlobalChatAction>,
    readyPrWorkspaces: List<GlobalChatWorkspace>,
    resolvedHistory: List<ResolvedHistoryItem>,
    busyPromptIDs: Set<String>,
    onToggleExpanded: () -> Unit,
    onSelectTab: (DigestDrawerTab) -> Unit,
    onAnswerPrompt: (promptID: String, allow: Boolean) -> Unit,
    onPickPrompt: (promptID: String, number: Int) -> Unit,
    onCardAction: (GlobalChatRequest) -> Unit,
    onQuickShipPr: (workspace: GlobalChatWorkspace, prLabel: String) -> Unit,
    onOpenWorkspace: (workspaceID: String, surfaceID: String?) -> Unit
) {
    val digest = snapshot.digest
    val fallbackNeedsYou = remember(snapshot.workspaces, pendingCards, usageLimits) {
        val blockedWorkspaces = snapshot.workspaces.count { ws ->
            ws.surfaces.any { it.prompt != null || it.activity == MobileChatWorkspace.Activity.BLOCKED }
        }
        blockedWorkspaces + pendingCards.size + usageLimits.size
    }
    val fallbackWorking = remember(snapshot.workspaces) {
        snapshot.workspaces.count { ws ->
            ws.surfaces.any { it.activity == MobileChatWorkspace.Activity.WORKING } &&
                ws.surfaces.none { it.prompt != null || it.activity == MobileChatWorkspace.Activity.BLOCKED }
        }
    }
    val proofAttentionEntries = remember(digest?.needsYouEntries, digest?.doneEntries) {
        val seenIds = HashSet<String>()
        buildList {
            digest?.needsYouEntries.orEmpty().forEach { entry ->
                if (entry.proofVerdict == UltronProofVerdict.FAIL && seenIds.add(entry.id)) {
                    add(entry)
                }
            }
            digest?.doneEntries.orEmpty().forEach { entry ->
                if (
                    (entry.proofVerdict == UltronProofVerdict.CANNOT_TELL ||
                        entry.proofVerdict == UltronProofVerdict.FAIL) &&
                    seenIds.add(entry.id)
                ) {
                    add(entry)
                }
            }
        }
    }
    val proofAttentionWorkspaceIDs = remember(proofAttentionEntries) {
        proofAttentionEntries.mapTo(HashSet()) { it.workspaceID }
    }
    val filteredReadyPrWorkspaces = remember(readyPrWorkspaces, proofAttentionWorkspaceIDs) {
        readyPrWorkspaces.filter { !proofAttentionWorkspaceIDs.contains(it.id) }
    }

    val fallbackDone = filteredReadyPrWorkspaces.size

    val needsYouCount = digest?.needsYou ?: fallbackNeedsYou
    val workingCount = digest?.inProgress ?: fallbackWorking
    val readyCount = digest?.done ?: fallbackDone
    val unverifiedCount = digest?.unverifiedDone ?: 0
    val failedCount = digest?.failedProofs ?: 0
    val headline = digest?.headline?.takeIf { it.isNotBlank() }
        ?: fallbackDigestHeadline(needsYouCount, workingCount, readyCount)

    val needsYouQueueCount = waitingPrompts.size + pendingCards.size + usageLimits.size +
        filteredReadyPrWorkspaces.size + proofAttentionEntries.size

    Card(
        modifier = Modifier
            .fillMaxWidth()
            .padding(horizontal = 12.dp, vertical = 8.dp),
        colors = CardDefaults.cardColors(containerColor = MaterialTheme.colorScheme.surfaceVariant)
    ) {
        Column(modifier = Modifier.fillMaxWidth()) {
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .minimumInteractiveComponentSize()
                    .clickable(onClick = onToggleExpanded)
                    .padding(horizontal = 14.dp, vertical = 10.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(8.dp)
            ) {
                Column(
                    modifier = Modifier.weight(1f),
                    verticalArrangement = Arrangement.spacedBy(6.dp)
                ) {
                    Text(
                        text = headline,
                        style = MaterialTheme.typography.titleSmall,
                        fontWeight = FontWeight.SemiBold,
                        maxLines = 2,
                        overflow = TextOverflow.Ellipsis
                    )
                    Row(
                        modifier = Modifier.horizontalScroll(rememberScrollState()),
                        horizontalArrangement = Arrangement.spacedBy(6.dp),
                        verticalAlignment = Alignment.CenterVertically
                    ) {
                        DigestStatusPill(
                            label = "$needsYouCount Needs You",
                            color = if (needsYouCount > 0) {
                                ProgramaColors.StatusNeedsYou
                            } else {
                                MaterialTheme.colorScheme.onSurfaceVariant
                            }
                        )
                        DigestStatusPill(
                            label = "$workingCount Working",
                            color = if (workingCount > 0) {
                                ProgramaColors.StatusWorking
                            } else {
                                MaterialTheme.colorScheme.onSurfaceVariant
                            }
                        )
                        DigestStatusPill(
                            label = "$readyCount Ready",
                            color = if (readyCount > 0) {
                                ProgramaColors.StatusPrReady
                            } else {
                                MaterialTheme.colorScheme.onSurfaceVariant
                            }
                        )
                        if (unverifiedCount > 0) {
                            DigestStatusPill(
                                label = "$unverifiedCount Unverified",
                                color = ProgramaColors.StatusNeedsYou
                            )
                        }
                        if (failedCount > 0) {
                            DigestStatusPill(
                                label = "$failedCount Failed",
                                color = ProgramaColors.DiffRemove
                            )
                        }
                    }
                }
                Icon(
                    imageVector = if (expanded) Icons.Default.KeyboardArrowUp else Icons.Default.KeyboardArrowDown,
                    contentDescription = if (expanded) "Collapse digest" else "Expand digest",
                    tint = MaterialTheme.colorScheme.onSurfaceVariant
                )
            }

            AnimatedVisibility(visible = expanded) {
                Column(
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(start = 14.dp, end = 14.dp, bottom = 12.dp),
                    verticalArrangement = Arrangement.spacedBy(10.dp)
                ) {
                    HorizontalDivider()
                    Row(
                        horizontalArrangement = Arrangement.spacedBy(8.dp),
                        verticalAlignment = Alignment.CenterVertically
                    ) {
                        FilterChip(
                            selected = selectedTab == DigestDrawerTab.NEEDS_YOU,
                            onClick = { onSelectTab(DigestDrawerTab.NEEDS_YOU) },
                            label = { Text("Needs You ($needsYouQueueCount)") },
                            modifier = Modifier.minimumInteractiveComponentSize()
                        )
                        FilterChip(
                            selected = selectedTab == DigestDrawerTab.RESOLVED,
                            onClick = { onSelectTab(DigestDrawerTab.RESOLVED) },
                            label = { Text("Resolved (${resolvedHistory.size})") },
                            modifier = Modifier.minimumInteractiveComponentSize()
                        )
                    }

                    Column(
                        modifier = Modifier
                            .fillMaxWidth()
                            .heightIn(max = 300.dp)
                            .verticalScroll(rememberScrollState()),
                        verticalArrangement = Arrangement.spacedBy(8.dp)
                    ) {
                        when (selectedTab) {
                            DigestDrawerTab.NEEDS_YOU -> {
                                if (needsYouQueueCount == 0) {
                                    Text(
                                        text = "Nothing waiting on you right now.",
                                        style = MaterialTheme.typography.bodySmall,
                                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                                        modifier = Modifier.padding(vertical = 6.dp)
                                    )
                                } else {
                                    waitingPrompts.forEach { item ->
                                        WaitingPromptQueueCard(
                                            item = item,
                                            isBusy = busyPromptIDs.contains(item.prompt.id),
                                            onAnswer = { allow -> onAnswerPrompt(item.prompt.id, allow) },
                                            onPick = { number -> onPickPrompt(item.prompt.id, number) },
                                            onOpenWorkspace = {
                                                onOpenWorkspace(item.workspace.id, item.surface.id)
                                            }
                                        )
                                    }
                                    pendingCards.forEach { card ->
                                        PendingCardView(
                                            card = card,
                                            onAction = onCardAction,
                                            onOpenWorkspace = onOpenWorkspace
                                        )
                                    }
                                    usageLimits.forEach { action ->
                                        UsageLimitQueueCard(
                                            action = action,
                                            onResume = { onCardAction(GlobalChatRequest.Deliver(action.id)) },
                                            onDismiss = { onCardAction(GlobalChatRequest.Dismiss(action.id)) },
                                            onOpenWorkspace = {
                                                onOpenWorkspace(action.workspaceID, action.surfaceID)
                                            }
                                        )
                                    }
                                    filteredReadyPrWorkspaces.forEach { workspace ->
                                        val pr = workspace.readyPullRequest
                                        if (pr != null) {
                                            ReadyPullRequestQueueCard(
                                                workspace = workspace,
                                                prLabel = pr.label,
                                                onQuickShip = { onQuickShipPr(workspace, pr.label) },
                                                onOpenWorkspace = {
                                                    onOpenWorkspace(workspace.id, pr.surfaceID)
                                                }
                                            )
                                        }
                                    }
                                    proofAttentionEntries.forEach { entry ->
                                        ProofAttentionQueueCard(
                                            entry = entry,
                                            onOpenWorkspace = {
                                                onOpenWorkspace(entry.workspaceID, entry.surfaceID)
                                            }
                                        )
                                    }
                                }
                            }
                            DigestDrawerTab.RESOLVED -> {
                                if (resolvedHistory.isEmpty()) {
                                    Text(
                                        text = "No resolved decisions yet.",
                                        style = MaterialTheme.typography.bodySmall,
                                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                                        modifier = Modifier.padding(vertical = 6.dp)
                                    )
                                } else {
                                    resolvedHistory.forEach { entry ->
                                        ResolvedDecisionRow(
                                            entry = entry,
                                            onOpenWorkspace = entry.workspaceID?.let { wsId ->
                                                { onOpenWorkspace(wsId, entry.surfaceID) }
                                            }
                                        )
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun WaitingPromptQueueCard(
    item: WaitingPromptItem,
    isBusy: Boolean,
    onAnswer: (Boolean) -> Unit,
    onPick: (Int) -> Unit,
    onOpenWorkspace: () -> Unit
) {
    val seat = item.surface.seatName?.trim()?.takeIf { it.isNotEmpty() }
    val header = if (seat != null) {
        "${item.workspace.title} · @$seat"
    } else if (item.surface.title.isNotBlank()) {
        "${item.workspace.title} · ${item.surface.title}"
    } else {
        item.workspace.title
    }
    Surface(
        shape = RoundedCornerShape(12.dp),
        color = MaterialTheme.colorScheme.surface,
        tonalElevation = 1.dp,
        modifier = Modifier
            .fillMaxWidth()
            .clickable(onClick = onOpenWorkspace)
    ) {
        Column(
            modifier = Modifier.padding(12.dp),
            verticalArrangement = Arrangement.spacedBy(8.dp)
        ) {
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(8.dp)
            ) {
                Text(
                    text = header,
                    style = MaterialTheme.typography.titleSmall,
                    fontWeight = FontWeight.SemiBold,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.weight(1f)
                )
                DigestStatusPill(
                    label = if (item.prompt.kind == GlobalChatPrompt.Kind.PERMISSION) "Permission" else "Question",
                    color = ProgramaColors.StatusNeedsYou
                )
            }
            val canAllowInline = item.prompt.kind == GlobalChatPrompt.Kind.PERMISSION &&
                item.prompt.reportsWholeCommand
            Text(
                text = item.prompt.text.trim().ifEmpty { "Waiting for your reply" },
                style = MaterialTheme.typography.bodySmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
                maxLines = if (canAllowInline) Int.MAX_VALUE else 4,
                overflow = if (canAllowInline) TextOverflow.Clip else TextOverflow.Ellipsis
            )
            when (item.prompt.kind) {
                GlobalChatPrompt.Kind.PERMISSION -> {
                    Row(
                        modifier = Modifier.horizontalScroll(rememberScrollState()),
                        horizontalArrangement = Arrangement.spacedBy(8.dp)
                    ) {
                        OutlinedButton(
                            onClick = { onAnswer(false) },
                            enabled = !isBusy,
                            contentPadding = PaddingValues(horizontal = 14.dp, vertical = 6.dp),
                            modifier = Modifier.minimumInteractiveComponentSize()
                        ) {
                            Text("Deny")
                        }
                        if (canAllowInline) {
                            Button(
                                onClick = { onAnswer(true) },
                                enabled = !isBusy,
                                contentPadding = PaddingValues(horizontal = 14.dp, vertical = 6.dp),
                                modifier = Modifier.minimumInteractiveComponentSize()
                            ) {
                                Text("Allow")
                            }
                            TextButton(
                                onClick = onOpenWorkspace,
                                contentPadding = PaddingValues(horizontal = 12.dp, vertical = 6.dp),
                                modifier = Modifier.minimumInteractiveComponentSize()
                            ) {
                                Text("Open Terminal")
                            }
                        } else {
                            Button(
                                onClick = onOpenWorkspace,
                                enabled = !isBusy,
                                contentPadding = PaddingValues(horizontal = 14.dp, vertical = 6.dp),
                                modifier = Modifier.minimumInteractiveComponentSize()
                            ) {
                                Text("Open Workspace Terminal")
                            }
                        }
                    }
                }
                GlobalChatPrompt.Kind.QUESTION -> {
                    val labels = item.prompt.optionLabels.orEmpty()
                    val optionCount = item.prompt.optionCount ?: 0
                    if (labels.isNotEmpty()) {
                        Row(
                            modifier = Modifier.horizontalScroll(rememberScrollState()),
                            horizontalArrangement = Arrangement.spacedBy(8.dp)
                        ) {
                            labels.take(4).forEachIndexed { idx, label ->
                                OutlinedButton(
                                    onClick = { onPick(idx + 1) },
                                    enabled = !isBusy,
                                    contentPadding = PaddingValues(horizontal = 12.dp, vertical = 6.dp),
                                    modifier = Modifier.minimumInteractiveComponentSize()
                                ) {
                                    Text("${idx + 1}. $label", maxLines = 1, overflow = TextOverflow.Ellipsis)
                                }
                            }
                        }
                    } else if (optionCount > 0) {
                        Row(
                            modifier = Modifier.horizontalScroll(rememberScrollState()),
                            horizontalArrangement = Arrangement.spacedBy(8.dp)
                        ) {
                            for (number in 1..optionCount.coerceAtMost(6)) {
                                OutlinedButton(
                                    onClick = { onPick(number) },
                                    enabled = !isBusy,
                                    contentPadding = PaddingValues(horizontal = 14.dp, vertical = 6.dp),
                                    modifier = Modifier.minimumInteractiveComponentSize()
                                ) {
                                    Text("$number")
                                }
                            }
                        }
                    } else {
                        Button(
                            onClick = onOpenWorkspace,
                            enabled = !isBusy,
                            contentPadding = PaddingValues(horizontal = 14.dp, vertical = 6.dp),
                            modifier = Modifier.minimumInteractiveComponentSize()
                        ) {
                            Text("Open Workspace Terminal")
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun UsageLimitQueueCard(
    action: GlobalChatAction,
    onResume: () -> Unit,
    onDismiss: () -> Unit,
    onOpenWorkspace: () -> Unit
) {
    val limit = action.usageLimit
    val subtitle = when {
        limit?.resumeAt != null -> "Scheduled to resume at ${formatAppleClockTime(limit.resumeAt)}"
        limit?.resetsAt != null -> "${limit.provider.title} limit resets at ${formatAppleClockTime(limit.resetsAt)}"
        limit != null -> "${limit.provider.title} hit its usage limit"
        else -> null
    }
    Surface(
        shape = RoundedCornerShape(12.dp),
        color = MaterialTheme.colorScheme.surface,
        tonalElevation = 1.dp,
        modifier = Modifier
            .fillMaxWidth()
            .clickable(onClick = onOpenWorkspace)
    ) {
        Column(
            modifier = Modifier.padding(12.dp),
            verticalArrangement = Arrangement.spacedBy(6.dp)
        ) {
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(8.dp)
            ) {
                Text(
                    text = "${action.workspaceTitle} · ${action.surfaceTitle}",
                    style = MaterialTheme.typography.titleSmall,
                    fontWeight = FontWeight.SemiBold,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.weight(1f)
                )
                DigestStatusPill(label = "Usage Limit", color = ProgramaColors.StatusNeedsYou)
            }
            if (subtitle != null) {
                Text(
                    text = subtitle,
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurface
                )
            }
            val notice = limit?.notice?.trim().orEmpty().ifEmpty { action.text.trim() }
            if (notice.isNotEmpty()) {
                Text(
                    text = notice,
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                    maxLines = 2,
                    overflow = TextOverflow.Ellipsis
                )
            }
            Row(
                modifier = Modifier.horizontalScroll(rememberScrollState()),
                horizontalArrangement = Arrangement.spacedBy(8.dp)
            ) {
                OutlinedButton(
                    onClick = onDismiss,
                    contentPadding = PaddingValues(horizontal = 14.dp, vertical = 6.dp),
                    modifier = Modifier.minimumInteractiveComponentSize()
                ) {
                    Text("Dismiss")
                }
                if (limit?.resumeAt == null) {
                    Button(
                        onClick = onResume,
                        contentPadding = PaddingValues(horizontal = 14.dp, vertical = 6.dp),
                        modifier = Modifier.minimumInteractiveComponentSize()
                    ) {
                        Text("Resume")
                    }
                }
                TextButton(
                    onClick = onOpenWorkspace,
                    contentPadding = PaddingValues(horizontal = 12.dp, vertical = 6.dp),
                    modifier = Modifier.minimumInteractiveComponentSize()
                ) {
                    Text("Open Workspace")
                }
            }
        }
    }
}

@Composable
private fun ReadyPullRequestQueueCard(
    workspace: GlobalChatWorkspace,
    prLabel: String,
    onQuickShip: () -> Unit,
    onOpenWorkspace: () -> Unit
) {
    Surface(
        shape = RoundedCornerShape(12.dp),
        color = MaterialTheme.colorScheme.surface,
        tonalElevation = 1.dp,
        modifier = Modifier
            .fillMaxWidth()
            .clickable(onClick = onOpenWorkspace)
    ) {
        Column(
            modifier = Modifier.padding(12.dp),
            verticalArrangement = Arrangement.spacedBy(6.dp)
        ) {
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(8.dp)
            ) {
                Text(
                    text = workspace.title,
                    style = MaterialTheme.typography.titleSmall,
                    fontWeight = FontWeight.SemiBold,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.weight(1f)
                )
                DigestStatusPill(label = prLabel, color = ProgramaColors.StatusPrReady)
            }
            Text(
                text = "Checks passed — ready to review or ship.",
                style = MaterialTheme.typography.bodySmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant
            )
            Row(
                modifier = Modifier.horizontalScroll(rememberScrollState()),
                horizontalArrangement = Arrangement.spacedBy(8.dp)
            ) {
                OutlinedButton(
                    onClick = onQuickShip,
                    contentPadding = PaddingValues(horizontal = 14.dp, vertical = 6.dp),
                    modifier = Modifier.minimumInteractiveComponentSize()
                ) {
                    Text("Ask Ultron to Ship")
                }
                TextButton(
                    onClick = onOpenWorkspace,
                    contentPadding = PaddingValues(horizontal = 12.dp, vertical = 6.dp),
                    modifier = Modifier.minimumInteractiveComponentSize()
                ) {
                    Text("Open Workspace")
                }
            }
        }
    }
}

@Composable
private fun ProofAttentionQueueCard(
    entry: GlobalChatDigestEntry,
    onOpenWorkspace: () -> Unit
) {
    val verdict = entry.proofVerdict ?: UltronProofVerdict.CANNOT_TELL
    val (verdictLabel, verdictColor) = when (verdict) {
        UltronProofVerdict.PASS -> "Verified" to ProgramaColors.StatusPrReady
        UltronProofVerdict.FAIL -> "Failed proof" to ProgramaColors.DiffRemove
        UltronProofVerdict.CANNOT_TELL -> "Unverified (cannot_tell)" to ProgramaColors.StatusNeedsYou
    }
    val receipts = entry.proofReceipts.orEmpty()
    val topReceipt = receipts.firstOrNull { it.verdict == verdict } ?: receipts.firstOrNull()
    val seat = entry.seatName?.trim()?.takeIf { it.isNotEmpty() }
    val header = if (seat != null) "${entry.title} · @$seat" else entry.title
    var receiptsExpanded by remember(entry.id) { mutableStateOf(false) }

    Surface(
        shape = RoundedCornerShape(12.dp),
        color = MaterialTheme.colorScheme.surface,
        tonalElevation = 1.dp,
        modifier = Modifier.fillMaxWidth()
    ) {
        Column(
            modifier = Modifier.padding(12.dp),
            verticalArrangement = Arrangement.spacedBy(6.dp)
        ) {
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .clickable(onClick = onOpenWorkspace),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(8.dp)
            ) {
                Text(
                    text = header,
                    style = MaterialTheme.typography.titleSmall,
                    fontWeight = FontWeight.SemiBold,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.weight(1f)
                )
                DigestStatusPill(label = verdictLabel, color = verdictColor)
            }
            val receiptSummary = topReceipt?.summary?.trim().orEmpty()
            val exitCode = topReceipt?.exitCode
            val detailLine = when {
                receiptSummary.isNotEmpty() && exitCode != null -> "$receiptSummary · exit $exitCode"
                receiptSummary.isNotEmpty() -> receiptSummary
                !topReceipt?.command.isNullOrBlank() && exitCode != null -> "${topReceipt?.command} · exit $exitCode"
                !topReceipt?.command.isNullOrBlank() -> topReceipt?.command.orEmpty()
                exitCode != null -> "Exit code $exitCode"
                !entry.detail.isNullOrBlank() -> entry.detail
                else -> if (verdict == UltronProofVerdict.FAIL) {
                    "Verification check failed — review before trusting completion."
                } else {
                    "No passing verification receipt recorded."
                }
            }
            Text(
                text = detailLine,
                style = MaterialTheme.typography.bodySmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
                maxLines = 3,
                overflow = TextOverflow.Ellipsis
            )

            Row(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.spacedBy(8.dp),
                verticalAlignment = Alignment.CenterVertically
            ) {
                if (receipts.isNotEmpty()) {
                    OutlinedButton(
                        onClick = { receiptsExpanded = !receiptsExpanded },
                        contentPadding = PaddingValues(horizontal = 12.dp, vertical = 4.dp),
                        modifier = Modifier.minimumInteractiveComponentSize()
                    ) {
                        Text(
                            if (receiptsExpanded) {
                                "Hide receipts (${receipts.size})"
                            } else {
                                "Inspect receipts (${receipts.size})"
                            }
                        )
                    }
                }
                TextButton(
                    onClick = onOpenWorkspace,
                    contentPadding = PaddingValues(horizontal = 12.dp, vertical = 4.dp),
                    modifier = Modifier.minimumInteractiveComponentSize()
                ) {
                    Text("Open Workspace")
                }
            }

            AnimatedVisibility(visible = receiptsExpanded && receipts.isNotEmpty()) {
                Column(
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(top = 4.dp),
                    verticalArrangement = Arrangement.spacedBy(6.dp)
                ) {
                    HorizontalDivider()
                    receipts.forEach { receipt ->
                        ProofReceiptDetailRow(receipt = receipt)
                    }
                }
            }
        }
    }
}

@Composable
private fun ProofReceiptDetailRow(receipt: UltronProofReceipt) {
    val (verdictLabel, verdictColor) = when (receipt.verdict) {
        UltronProofVerdict.PASS -> "Pass" to ProgramaColors.StatusWorking
        UltronProofVerdict.FAIL -> "Fail" to ProgramaColors.DiffRemove
        UltronProofVerdict.CANNOT_TELL -> "Unverified" to ProgramaColors.StatusNeedsYou
    }
    val kindLabel = when (receipt.kind) {
        UltronProofKind.BUILD -> "Build"
        UltronProofKind.TEST -> "Test"
        UltronProofKind.BROWSEE -> "Browsee"
        UltronProofKind.AX -> "AX"
        UltronProofKind.CI -> "CI"
        UltronProofKind.COMMAND -> "Command"
    }

    Surface(
        shape = RoundedCornerShape(8.dp),
        color = MaterialTheme.colorScheme.surfaceVariant.copy(alpha = 0.6f),
        modifier = Modifier.fillMaxWidth()
    ) {
        Column(
            modifier = Modifier.padding(10.dp),
            verticalArrangement = Arrangement.spacedBy(4.dp)
        ) {
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(6.dp)
            ) {
                DigestStatusPill(label = verdictLabel, color = verdictColor)
                DigestStatusPill(label = kindLabel, color = MaterialTheme.colorScheme.primary)
                if (receipt.exitCode != null) {
                    DigestStatusPill(
                        label = "exit ${receipt.exitCode}",
                        color = if (receipt.exitCode == 0) {
                            ProgramaColors.StatusWorking
                        } else {
                            ProgramaColors.DiffRemove
                        }
                    )
                }
                Spacer(Modifier.weight(1f))
                Text(
                    text = formatAppleRelativeDate(receipt.recordedAt),
                    style = MaterialTheme.typography.labelSmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant
                )
            }
            if (receipt.summary.isNotBlank()) {
                Text(
                    text = receipt.summary,
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurface
                )
            }
            if (!receipt.command.isNullOrBlank()) {
                Text(
                    text = "$ ${receipt.command}",
                    style = MaterialTheme.typography.labelSmall,
                    fontFamily = FontFamily.Monospace,
                    color = MaterialTheme.colorScheme.onSurfaceVariant
                )
            }
            if (!receipt.artifactPath.isNullOrBlank()) {
                Text(
                    text = "Artifact: ${receipt.artifactPath}",
                    style = MaterialTheme.typography.labelSmall,
                    fontFamily = FontFamily.Monospace,
                    color = MaterialTheme.colorScheme.onSurfaceVariant
                )
            }
        }
    }
}

@Composable
private fun ResolvedDecisionRow(
    entry: ResolvedHistoryItem,
    onOpenWorkspace: (() -> Unit)?
) {
    Surface(
        shape = RoundedCornerShape(12.dp),
        color = MaterialTheme.colorScheme.surface,
        tonalElevation = 1.dp,
        modifier = Modifier
            .fillMaxWidth()
            .then(
                if (onOpenWorkspace != null) Modifier.clickable(onClick = onOpenWorkspace) else Modifier
            )
    ) {
        Column(
            modifier = Modifier.padding(12.dp),
            verticalArrangement = Arrangement.spacedBy(6.dp)
        ) {
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(8.dp)
            ) {
                val title = if (!entry.surfaceTitle.isNullOrBlank()) {
                    "${entry.workspaceTitle} · ${entry.surfaceTitle}"
                } else {
                    entry.workspaceTitle
                }
                Text(
                    text = title,
                    style = MaterialTheme.typography.titleSmall,
                    fontWeight = FontWeight.Medium,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.weight(1f)
                )
                Text(
                    text = formatAppleRelativeDate(entry.timestamp),
                    style = MaterialTheme.typography.labelSmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant
                )
            }
            if (entry.summary.isNotBlank()) {
                Text(
                    text = entry.summary,
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                    maxLines = 2,
                    overflow = TextOverflow.Ellipsis
                )
            }
            Row(
                horizontalArrangement = Arrangement.spacedBy(8.dp),
                verticalAlignment = Alignment.CenterVertically
            ) {
                DigestStatusPill(
                    label = entry.outcome,
                    color = MaterialTheme.colorScheme.primary
                )
                if (!entry.resolvedBy.isNullOrBlank()) {
                    Text(
                        text = "via ${entry.resolvedBy}",
                        style = MaterialTheme.typography.labelSmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant
                    )
                }
            }
        }
    }
}

@Composable
private fun MentionSuggestionBar(
    workspaces: List<GlobalChatWorkspace>,
    selectedWorkspaceID: String?,
    onSelect: (GlobalChatWorkspace) -> Unit
) {
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .horizontalScroll(rememberScrollState())
            .padding(horizontal = 12.dp, vertical = 4.dp),
        horizontalArrangement = Arrangement.spacedBy(8.dp),
        verticalAlignment = Alignment.CenterVertically
    ) {
        if (workspaces.isEmpty()) {
            Text(
                text = "No matching workspaces",
                style = MaterialTheme.typography.labelMedium,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
                modifier = Modifier.padding(vertical = 8.dp)
            )
        } else {
            workspaces.forEach { workspace ->
                FilterChip(
                    selected = workspace.id == selectedWorkspaceID,
                    onClick = { onSelect(workspace) },
                    label = {
                        Text(
                            text = "@${workspace.title}",
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis
                        )
                    },
                    modifier = Modifier.minimumInteractiveComponentSize()
                )
            }
        }
    }
}

@Composable
private fun DigestStatusPill(
    label: String,
    color: Color,
    onClick: (() -> Unit)? = null
) {
    Text(
        text = label,
        style = MaterialTheme.typography.labelSmall,
        fontWeight = FontWeight.SemiBold,
        color = color,
        modifier = Modifier
            .background(color.copy(alpha = 0.16f), RoundedCornerShape(50))
            .then(if (onClick != null) Modifier.clickable(onClick = onClick) else Modifier)
            .padding(horizontal = 8.dp, vertical = 3.dp)
    )
}

@Composable
private fun AttachedOutputBadge() {
    Row(
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(4.dp),
        modifier = Modifier
            .background(
                MaterialTheme.colorScheme.secondaryContainer,
                RoundedCornerShape(50)
            )
            .padding(horizontal = 8.dp, vertical = 3.dp)
    ) {
        Icon(
            imageVector = Icons.Default.Terminal,
            contentDescription = null,
            tint = MaterialTheme.colorScheme.onSecondaryContainer,
            modifier = Modifier.size(12.dp)
        )
        Text(
            text = "Terminal output attached",
            style = MaterialTheme.typography.labelSmall,
            color = MaterialTheme.colorScheme.onSecondaryContainer
        )
    }
}

@Composable
private fun ChatMessageBubble(
    message: GlobalChatMessage,
    workspacesById: Map<String, GlobalChatWorkspace>,
    canReroute: Boolean,
    onReroute: () -> Unit,
    onOpenWorkspace: (workspaceID: String, surfaceID: String?) -> Unit
) {
    val routingLabel = routingBadgeLabel(message, workspacesById)
    val openMessageWorkspace: (() -> Unit)? = message.workspaceID?.let { wsId ->
        { onOpenWorkspace(wsId, message.surfaceID) }
    }
    when (message.role) {
        GlobalChatMessage.Role.USER -> {
            Column(
                modifier = Modifier.fillMaxWidth(),
                horizontalAlignment = Alignment.End,
                verticalArrangement = Arrangement.spacedBy(4.dp)
            ) {
                Surface(
                    color = MaterialTheme.colorScheme.primary,
                    contentColor = MaterialTheme.colorScheme.onPrimary,
                    shape = RoundedCornerShape(16.dp),
                    modifier = Modifier.widthIn(max = 300.dp)
                ) {
                    Text(
                        text = message.text,
                        style = MaterialTheme.typography.bodyMedium,
                        modifier = Modifier.padding(horizontal = 14.dp, vertical = 10.dp)
                    )
                }
                if (message.hasAttachedOutput == true) {
                    AttachedOutputBadge()
                }
                if (routingLabel != null || canReroute) {
                    Row(
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(6.dp)
                    ) {
                        if (routingLabel != null) {
                            DigestStatusPill(
                                label = routingLabel,
                                color = MaterialTheme.colorScheme.onSurfaceVariant,
                                onClick = openMessageWorkspace
                            )
                        }
                        if (canReroute) {
                            AssistChip(
                                onClick = onReroute,
                                label = {
                                    Text(
                                        text = "Reroute",
                                        style = MaterialTheme.typography.labelSmall
                                    )
                                },
                                leadingIcon = {
                                    Icon(
                                        imageVector = Icons.Default.SwapHoriz,
                                        contentDescription = null,
                                        modifier = Modifier.size(14.dp)
                                    )
                                },
                                modifier = Modifier.minimumInteractiveComponentSize()
                            )
                        }
                    }
                }
            }
        }
        GlobalChatMessage.Role.ASSISTANT -> {
            Column(
                modifier = Modifier.fillMaxWidth(),
                horizontalAlignment = Alignment.Start,
                verticalArrangement = Arrangement.spacedBy(4.dp)
            ) {
                Surface(
                    color = MaterialTheme.colorScheme.surfaceVariant,
                    contentColor = MaterialTheme.colorScheme.onSurfaceVariant,
                    shape = RoundedCornerShape(16.dp),
                    modifier = Modifier.widthIn(max = 320.dp)
                ) {
                    Text(
                        text = message.text,
                        style = MaterialTheme.typography.bodyMedium,
                        modifier = Modifier.padding(horizontal = 14.dp, vertical = 10.dp)
                    )
                }
                if (message.hasAttachedOutput == true) {
                    AttachedOutputBadge()
                }
                if (routingLabel != null) {
                    DigestStatusPill(
                        label = routingLabel,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                        onClick = openMessageWorkspace
                    )
                }
            }
        }
        GlobalChatMessage.Role.ACTIVITY -> {
            Box(modifier = Modifier.fillMaxWidth(), contentAlignment = Alignment.Center) {
                Text(
                    text = message.text,
                    style = MaterialTheme.typography.labelSmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant
                )
            }
        }
    }
}

@Composable
private fun PendingCardView(
    card: GlobalChatCard,
    onAction: (GlobalChatRequest) -> Unit,
    onOpenWorkspace: (workspaceID: String, surfaceID: String?) -> Unit
) {
    Card(
        modifier = Modifier.fillMaxWidth(),
        colors = CardDefaults.cardColors(containerColor = MaterialTheme.colorScheme.secondaryContainer)
    ) {
        Column(
            modifier = Modifier.padding(14.dp),
            verticalArrangement = Arrangement.spacedBy(8.dp)
        ) {
            when (val content = card.content) {
                is GlobalChatCard.Content.FollowUp -> {
                    Row(
                        modifier = Modifier
                            .fillMaxWidth()
                            .clickable {
                                onOpenWorkspace(content.action.workspaceID, content.action.surfaceID)
                            },
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.SpaceBetween
                    ) {
                        Text(
                            text = content.action.workspaceTitle,
                            style = MaterialTheme.typography.titleSmall,
                            fontWeight = FontWeight.SemiBold,
                            modifier = Modifier.weight(1f)
                        )
                        Text(
                            text = "Open",
                            style = MaterialTheme.typography.labelMedium,
                            color = MaterialTheme.colorScheme.primary
                        )
                    }
                    Text(text = content.action.text, style = MaterialTheme.typography.bodyMedium)
                    Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        OutlinedButton(
                            onClick = { onAction(GlobalChatRequest.Dismiss(content.action.id)) },
                            modifier = Modifier.minimumInteractiveComponentSize()
                        ) {
                            Text("Don't Send")
                        }
                        Button(
                            onClick = { onAction(GlobalChatRequest.Deliver(content.action.id)) },
                            modifier = Modifier.minimumInteractiveComponentSize()
                        ) {
                            Text("Send")
                        }
                    }
                }
                is GlobalChatCard.Content.Task -> {
                    val proposal = content.proposal
                    Text(
                        text = "${proposal.repositoryName} · ${proposal.title}",
                        style = MaterialTheme.typography.titleSmall,
                        fontWeight = FontWeight.SemiBold
                    )
                    Text(text = proposal.prompt, style = MaterialTheme.typography.bodyMedium)
                    Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        OutlinedButton(
                            onClick = { onAction(GlobalChatRequest.Dismiss(proposal.id)) },
                            modifier = Modifier.minimumInteractiveComponentSize()
                        ) {
                            Text("Cancel")
                        }
                        if (proposal.source !is GlobalChatTaskProposal.Source.Unsupported) {
                            Button(
                                onClick = {
                                    onAction(GlobalChatRequest.StartTask(proposal.id, proposal.source))
                                },
                                modifier = Modifier.minimumInteractiveComponentSize()
                            ) {
                                Text("Start")
                            }
                        }
                    }
                }
                is GlobalChatCard.Content.Ship -> {
                    Row(
                        modifier = Modifier
                            .fillMaxWidth()
                            .clickable {
                                onOpenWorkspace(content.ship.workspaceID, content.ship.surfaceID)
                            },
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.SpaceBetween
                    ) {
                        Text(
                            text = "${content.ship.workspaceTitle} · ${content.ship.label}",
                            style = MaterialTheme.typography.titleSmall,
                            fontWeight = FontWeight.SemiBold,
                            modifier = Modifier.weight(1f)
                        )
                        Text(
                            text = "Open",
                            style = MaterialTheme.typography.labelMedium,
                            color = MaterialTheme.colorScheme.primary
                        )
                    }
                    Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        OutlinedButton(
                            onClick = { onAction(GlobalChatRequest.Dismiss(card.id)) },
                            modifier = Modifier.minimumInteractiveComponentSize()
                        ) {
                            Text("Hold")
                        }
                        Button(
                            onClick = { onAction(GlobalChatRequest.Deliver(card.id)) },
                            modifier = Modifier.minimumInteractiveComponentSize()
                        ) {
                            Text("Ship")
                        }
                    }
                }
                is GlobalChatCard.Content.Ask -> {
                    Row(
                        modifier = Modifier
                            .fillMaxWidth()
                            .clickable {
                                onOpenWorkspace(content.ask.workspaceID, content.ask.surfaceID)
                            },
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.SpaceBetween
                    ) {
                        Text(
                            text = content.ask.workspaceTitle,
                            style = MaterialTheme.typography.titleSmall,
                            fontWeight = FontWeight.SemiBold,
                            modifier = Modifier.weight(1f)
                        )
                        Text(
                            text = "Open",
                            style = MaterialTheme.typography.labelMedium,
                            color = MaterialTheme.colorScheme.primary
                        )
                    }
                    Text(text = content.ask.question, style = MaterialTheme.typography.bodyMedium)
                    Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
                        content.ask.options.forEachIndexed { idx, option ->
                            OutlinedButton(
                                onClick = { onAction(GlobalChatRequest.Choose(card.id, idx)) },
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .minimumInteractiveComponentSize()
                            ) {
                                Text(option)
                            }
                        }
                    }
                }
                GlobalChatCard.Content.Unsupported -> Unit
            }
        }
    }
}

private fun fallbackDigestHeadline(needsYou: Int, working: Int, ready: Int): String {
    val parts = buildList {
        if (needsYou > 0) add("$needsYou need you")
        if (working > 0) add("$working working")
        if (ready > 0) add("$ready ready")
    }
    return if (parts.isEmpty()) "All workspaces clear" else parts.joinToString(" · ")
}

private fun buildResolvedHistory(snapshot: GlobalChatSnapshot?): List<ResolvedHistoryItem> {
    if (snapshot == null) return emptyList()
    val decisions = snapshot.resolvedDecisions.orEmpty().map { decision ->
        ResolvedHistoryItem(
            id = "decision-${decision.id}",
            workspaceID = decision.workspaceID,
            surfaceID = decision.surfaceID,
            workspaceTitle = decision.workspaceTitle,
            surfaceTitle = decision.surfaceTitle,
            summary = decision.summary,
            outcome = decision.outcome,
            resolvedBy = decision.resolvedBy,
            timestamp = decision.resolvedAt
        )
    }
    val decisionIDs = snapshot.resolvedDecisions.orEmpty().mapTo(mutableSetOf()) { it.id }
    val settledCards = snapshot.cards.orEmpty()
        .filter { !it.state.isPending && it.content !is GlobalChatCard.Content.Unsupported }
        .filter { !decisionIDs.contains(it.id) }
        .mapNotNull { card ->
            val workspaceID: String?
            val surfaceID: String?
            val workspaceTitle: String
            val surfaceTitle: String?
            val summary: String
            when (val content = card.content) {
                is GlobalChatCard.Content.FollowUp -> {
                    workspaceID = content.action.workspaceID
                    surfaceID = content.action.surfaceID
                    workspaceTitle = content.action.workspaceTitle
                    surfaceTitle = content.action.surfaceTitle
                    summary = content.action.text
                }
                is GlobalChatCard.Content.Task -> {
                    workspaceID = null
                    surfaceID = null
                    workspaceTitle = content.proposal.repositoryName
                    surfaceTitle = content.proposal.title
                    summary = content.proposal.prompt
                }
                is GlobalChatCard.Content.Ship -> {
                    workspaceID = content.ship.workspaceID
                    surfaceID = content.ship.surfaceID
                    workspaceTitle = content.ship.workspaceTitle
                    surfaceTitle = content.ship.label
                    summary = "Ship ${content.ship.label}"
                }
                is GlobalChatCard.Content.Ask -> {
                    workspaceID = content.ask.workspaceID
                    surfaceID = content.ask.surfaceID
                    workspaceTitle = content.ask.workspaceTitle
                    surfaceTitle = content.ask.surfaceTitle
                    summary = content.ask.question
                }
                GlobalChatCard.Content.Unsupported -> return@mapNotNull null
            }
            val outcome = when (val state = card.state) {
                GlobalChatCardState.Pending -> return@mapNotNull null
                is GlobalChatCardState.Answered -> state.choice.ifBlank { "Answered" }
                GlobalChatCardState.Replaced -> "Replaced"
                GlobalChatCardState.Superseded -> "Superseded"
                GlobalChatCardState.Closed -> "Closed"
                GlobalChatCardState.Shipped -> "Shipped"
                GlobalChatCardState.Dismissed -> "Dismissed"
                is GlobalChatCardState.Failed -> "Failed"
            }
            ResolvedHistoryItem(
                id = "card-${card.id}",
                workspaceID = workspaceID,
                surfaceID = surfaceID,
                workspaceTitle = workspaceTitle,
                surfaceTitle = surfaceTitle,
                summary = summary,
                outcome = outcome,
                resolvedBy = null,
                timestamp = card.date
            )
        }
    return (decisions + settledCards).sortedByDescending { it.timestamp }
}

private fun routingBadgeLabel(
    message: GlobalChatMessage,
    workspacesById: Map<String, GlobalChatWorkspace>
): String? {
    val base = when (message.routedBy?.lowercase()) {
        null -> return null
        "mention" -> "@mention"
        "reroute" -> "Rerouted"
        "classifier", "llm" -> "Auto"
        else -> message.routedBy.takeIf { it.isNotBlank() } ?: return null
    }
    val targetTitle = message.workspaceID?.let { workspacesById[it]?.title }
    val fromTitle = message.reroutedFromWorkspaceID?.let { workspacesById[it]?.title }
    return when {
        message.routedBy.equals("reroute", ignoreCase = true) && fromTitle != null && targetTitle != null ->
            "$base · $fromTitle → $targetTitle"
        targetTitle != null -> "$base · $targetTitle"
        else -> base
    }
}

private fun formatWorkspaceMention(title: String): String =
    if (title.any { it.isWhitespace() }) "@\"$title\"" else "@$title"

private fun extractTrailingMentionQuery(
    draft: String,
    workspaces: List<GlobalChatWorkspace>
): MentionQuery? {
    val atIndex = draft.lastIndexOf('@')
    if (atIndex < 0) return null
    if (atIndex > 0 && !draft[atIndex - 1].isWhitespace()) return null
    val rawTail = draft.substring(atIndex + 1)
    if (rawTail.contains('\n')) return null
    if (rawTail.startsWith("\"")) {
        val closingQuote = rawTail.indexOf('"', startIndex = 1)
        if (closingQuote >= 0) return null
        return MentionQuery(startIndex = atIndex, prefix = rawTail.substring(1))
    }
    if (rawTail.endsWith(" ") && workspaces.any { it.title.equals(rawTail.trimEnd(), ignoreCase = true) }) {
        return null
    }
    if (rawTail.any { it.isWhitespace() }) {
        val trimmed = rawTail.trimStart()
        if (trimmed.isEmpty()) return null
        val matchesMultiWordWorkspace = workspaces.any { it.title.contains(trimmed, ignoreCase = true) }
        if (!matchesMultiWordWorkspace) return null
    }
    return MentionQuery(startIndex = atIndex, prefix = rawTail)
}

private fun appleSecondsToInstant(appleSeconds: Double): Instant {
    val epochMillis = ((appleSeconds + MobileChatWire.APPLE_REFERENCE_EPOCH_OFFSET_SECONDS) * 1000.0).toLong()
    return Instant.ofEpochMilli(epochMillis)
}

private fun formatAppleRelativeDate(appleSeconds: Double): String {
    val instant = appleSecondsToInstant(appleSeconds)
    val now = Instant.now()
    val diffSeconds = (now.epochSecond - instant.epochSecond).coerceAtLeast(0L)
    return when {
        diffSeconds < 60L -> "Just now"
        diffSeconds < 3_600L -> "${diffSeconds / 60L}m ago"
        diffSeconds < 86_400L -> "${diffSeconds / 3_600L}h ago"
        else -> DateTimeFormatter.ofPattern("MMM d")
            .withZone(ZoneId.systemDefault())
            .format(instant)
    }
}

private fun formatAppleClockTime(appleSeconds: Double): String {
    val instant = appleSecondsToInstant(appleSeconds)
    return DateTimeFormatter.ofLocalizedTime(FormatStyle.SHORT)
        .withZone(ZoneId.systemDefault())
        .format(instant)
}
