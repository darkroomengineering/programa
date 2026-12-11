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
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.Send
import androidx.compose.material.icons.filled.Close
import androidx.compose.material.icons.filled.KeyboardArrowDown
import androidx.compose.material.icons.filled.KeyboardArrowUp
import androidx.compose.material.icons.filled.MoreVert
import androidx.compose.material.icons.filled.Refresh
import androidx.compose.material.icons.filled.Stop
import androidx.compose.material.icons.filled.SwapHoriz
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
import com.darkroom.programa.store.CompanionStore
import com.darkroom.programa.store.CompanionUiState
import com.darkroom.programa.transport.PairedMac
import com.darkroom.programa.ui.theme.ProgramaColors
import com.darkroom.programa.wire.GlobalChatAction
import com.darkroom.programa.wire.GlobalChatArtifactSummary
import com.darkroom.programa.wire.GlobalChatCard
import com.darkroom.programa.wire.GlobalChatCardState
import com.darkroom.programa.wire.GlobalChatDiff
import com.darkroom.programa.wire.GlobalChatDigestEntry
import com.darkroom.programa.wire.GlobalChatIdentity
import com.darkroom.programa.wire.GlobalChatMessage
import com.darkroom.programa.wire.GlobalChatPersona
import com.darkroom.programa.wire.GlobalChatPrompt
import com.darkroom.programa.wire.GlobalChatRequest
import com.darkroom.programa.wire.GlobalChatResponse
import com.darkroom.programa.wire.GlobalChatSnapshot
import com.darkroom.programa.wire.GlobalChatSurface
import com.darkroom.programa.wire.GlobalChatTaskProposal
import com.darkroom.programa.wire.GlobalChatWorkspace
import com.darkroom.programa.wire.MobileChatWire
import com.darkroom.programa.wire.MobileChatWorkspace
import com.darkroom.programa.wire.UltronProofVerdict
import kotlinx.coroutines.launch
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
    val workspaceTitle: String,
    val surfaceTitle: String?,
    val summary: String,
    val outcome: String,
    val resolvedBy: String?,
    val timestamp: Double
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
    var menuExpanded by remember { mutableStateOf(false) }
    var digestExpanded by remember { mutableStateOf(false) }
    var selectedDigestTab by remember { mutableStateOf(DigestDrawerTab.NEEDS_YOU) }
    var busyPromptIDs by remember { mutableStateOf(emptySet<String>()) }
    var selectedWorkspaceID by remember { mutableStateOf<String?>(null) }
    var mentionPickerOpen by remember { mutableStateOf(false) }
    var selectedArtifact by remember { mutableStateOf<GlobalChatArtifactSummary?>(null) }
    var selectedArtifactDiff by remember { mutableStateOf<GlobalChatDiff?>(null) }
    var loadingArtifactDiff by remember { mutableStateOf(false) }

    LaunchedEffect(snapshot == null) {
        if (snapshot == null) {
            store.refreshGlobalSnapshot()
        }
    }

    val messages = snapshot?.messages.orEmpty()
    val latestUserMessageId = remember(messages) {
        messages.lastOrNull { it.role == GlobalChatMessage.Role.USER }?.id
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

    LaunchedEffect(messages.size, pendingCards.size) {
        val total = messages.size + pendingCards.size
        if (total > 0) {
            listState.animateScrollToItem(total - 1)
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
                                    scope.launch { store.refreshGlobalSnapshot() }
                                }
                            )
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
                    }
                )
            }

            Box(
                modifier = Modifier
                    .weight(1f)
                    .fillMaxWidth()
            ) {
                when {
                    snapshot == null -> {
                        CircularProgressIndicator(modifier = Modifier.align(Alignment.Center))
                    }
                    messages.isEmpty() && pendingCards.isEmpty() -> {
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
                            items(messages, key = { it.id }) { message ->
                                ChatMessageBubble(
                                    message = message,
                                    workspacesById = workspacesById,
                                    canReroute = workspaces.isNotEmpty() && message.id == latestUserMessageId,
                                    onReroute = {
                                        draft = "/reroute @"
                                        selectedWorkspaceID = null
                                        mentionPickerOpen = false
                                    }
                                )
                            }
                            items(pendingCards, key = { "card-${it.id}" }) { card ->
                                PendingCardView(
                                    card = card,
                                    onAction = { req ->
                                        scope.launch { store.global(req) }
                                    }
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
                                        onClick = {
                                            selectedArtifact = artifact
                                            selectedArtifactDiff = null
                                            loadingArtifactDiff = true
                                            scope.launch {
                                                val response = store.global(
                                                    GlobalChatRequest.ArtifactDiff(
                                                        workspaceID = artifact.workspaceID,
                                                        surfaceID = artifact.surfaceID,
                                                        slug = artifact.slug,
                                                        fromVersion = if (artifact.latestVersion > 1) artifact.latestVersion - 1 else null,
                                                        toVersion = artifact.latestVersion
                                                    )
                                                )
                                                selectedArtifactDiff = (response as? GlobalChatResponse.Diff)?.diff
                                                loadingArtifactDiff = false
                                            }
                                        },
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
        AlertDialog(
            onDismissRequest = {
                selectedArtifact = null
                selectedArtifactDiff = null
                loadingArtifactDiff = false
            },
            title = {
                Text("${openArtifact.title} v${openArtifact.latestVersion}")
            },
            text = {
                when {
                    loadingArtifactDiff -> {
                        Box(
                            modifier = Modifier
                                .fillMaxWidth()
                                .padding(vertical = 24.dp),
                            contentAlignment = Alignment.Center
                        ) {
                            CircularProgressIndicator()
                        }
                    }
                    selectedArtifactDiff == null -> {
                        Text(
                            text = "Could not load version diff for ${openArtifact.slug}.",
                            style = MaterialTheme.typography.bodyMedium
                        )
                    }
                    else -> {
                        val diffLines = selectedArtifactDiff?.files
                            ?.flatMap { file -> file.hunks.flatMap { it.lines } }
                            .orEmpty()
                        Column(
                            modifier = Modifier
                                .fillMaxWidth()
                                .heightIn(max = 360.dp)
                                .verticalScroll(rememberScrollState()),
                            verticalArrangement = Arrangement.spacedBy(2.dp)
                        ) {
                            if (diffLines.isEmpty()) {
                                Text(
                                    text = "No line changes recorded.",
                                    style = MaterialTheme.typography.bodyMedium
                                )
                            } else {
                                diffLines.forEach { line ->
                                    val tint = when {
                                        line.startsWith("+") -> ProgramaColors.StatusPrReady
                                        line.startsWith("-") -> MaterialTheme.colorScheme.error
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
            },
            confirmButton = {
                TextButton(
                    onClick = {
                        selectedArtifact = null
                        selectedArtifactDiff = null
                        loadingArtifactDiff = false
                    }
                ) {
                    Text("Close")
                }
            }
        )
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
    onQuickShipPr: (workspace: GlobalChatWorkspace, prLabel: String) -> Unit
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
                                            onPick = { number -> onPickPrompt(item.prompt.id, number) }
                                        )
                                    }
                                    pendingCards.forEach { card ->
                                        PendingCardView(card = card, onAction = onCardAction)
                                    }
                                    usageLimits.forEach { action ->
                                        UsageLimitQueueCard(
                                            action = action,
                                            onResume = { onCardAction(GlobalChatRequest.Deliver(action.id)) },
                                            onDismiss = { onCardAction(GlobalChatRequest.Dismiss(action.id)) }
                                        )
                                    }
                                    filteredReadyPrWorkspaces.forEach { workspace ->
                                        val pr = workspace.readyPullRequest
                                        if (pr != null) {
                                            ReadyPullRequestQueueCard(
                                                workspace = workspace,
                                                prLabel = pr.label,
                                                onQuickShip = { onQuickShipPr(workspace, pr.label) }
                                            )
                                        }
                                    }
                                    proofAttentionEntries.forEach { entry ->
                                        ProofAttentionQueueCard(entry = entry)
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
                                        ResolvedDecisionRow(entry = entry)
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
    onPick: (Int) -> Unit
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
        modifier = Modifier.fillMaxWidth()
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
                    if (!canAllowInline) {
                        Text(
                            text = "Open workspace terminal to review full command before allowing",
                            style = MaterialTheme.typography.labelSmall,
                            color = MaterialTheme.colorScheme.onSurfaceVariant
                        )
                    }
                    Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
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
    onDismiss: () -> Unit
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
        modifier = Modifier.fillMaxWidth()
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
            Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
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
            }
        }
    }
}

@Composable
private fun ReadyPullRequestQueueCard(
    workspace: GlobalChatWorkspace,
    prLabel: String,
    onQuickShip: () -> Unit
) {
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
            OutlinedButton(
                onClick = onQuickShip,
                contentPadding = PaddingValues(horizontal = 14.dp, vertical = 6.dp),
                modifier = Modifier.minimumInteractiveComponentSize()
            ) {
                Text("Ask Ultron to Ship")
            }
        }
    }
}

@Composable
private fun ProofAttentionQueueCard(entry: GlobalChatDigestEntry) {
    val verdict = entry.proofVerdict ?: UltronProofVerdict.CANNOT_TELL
    val (verdictLabel, verdictColor) = when (verdict) {
        UltronProofVerdict.PASS -> "Verified" to ProgramaColors.StatusPrReady
        UltronProofVerdict.FAIL -> "Failed proof" to ProgramaColors.DiffRemove
        UltronProofVerdict.CANNOT_TELL -> "Unverified (cannot_tell)" to ProgramaColors.StatusNeedsYou
    }
    val topReceipt = entry.proofReceipts.orEmpty().firstOrNull { it.verdict == verdict }
        ?: entry.proofReceipts.orEmpty().firstOrNull()
    val seat = entry.seatName?.trim()?.takeIf { it.isNotEmpty() }
    val header = if (seat != null) "${entry.title} · @$seat" else entry.title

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
        }
    }
}

@Composable
private fun ResolvedDecisionRow(entry: ResolvedHistoryItem) {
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
private fun DigestStatusPill(label: String, color: Color) {
    Text(
        text = label,
        style = MaterialTheme.typography.labelSmall,
        fontWeight = FontWeight.SemiBold,
        color = color,
        modifier = Modifier
            .background(color.copy(alpha = 0.16f), RoundedCornerShape(50))
            .padding(horizontal = 8.dp, vertical = 3.dp)
    )
}

@Composable
private fun ChatMessageBubble(
    message: GlobalChatMessage,
    workspacesById: Map<String, GlobalChatWorkspace>,
    canReroute: Boolean,
    onReroute: () -> Unit
) {
    val routingLabel = routingBadgeLabel(message, workspacesById)
    when (message.role) {
        GlobalChatMessage.Role.USER -> {
            Column(
                modifier = Modifier.fillMaxWidth(),
                horizontalAlignment = Alignment.End,
                verticalArrangement = Arrangement.spacedBy(2.dp)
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
                if (routingLabel != null || canReroute) {
                    Row(
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(6.dp)
                    ) {
                        if (routingLabel != null) {
                            DigestStatusPill(
                                label = routingLabel,
                                color = MaterialTheme.colorScheme.onSurfaceVariant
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
                if (routingLabel != null) {
                    DigestStatusPill(
                        label = routingLabel,
                        color = MaterialTheme.colorScheme.onSurfaceVariant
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
    onAction: (GlobalChatRequest) -> Unit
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
                    Text(
                        text = content.action.workspaceTitle,
                        style = MaterialTheme.typography.titleSmall,
                        fontWeight = FontWeight.SemiBold
                    )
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
                    Text(
                        text = "${content.ship.workspaceTitle} · ${content.ship.label}",
                        style = MaterialTheme.typography.titleSmall,
                        fontWeight = FontWeight.SemiBold
                    )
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
                    Text(
                        text = content.ask.workspaceTitle,
                        style = MaterialTheme.typography.titleSmall,
                        fontWeight = FontWeight.SemiBold
                    )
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
            val (workspaceTitle, surfaceTitle, summary) = when (val content = card.content) {
                is GlobalChatCard.Content.FollowUp -> Triple(
                    content.action.workspaceTitle,
                    content.action.surfaceTitle,
                    content.action.text
                )
                is GlobalChatCard.Content.Task -> Triple(
                    content.proposal.repositoryName,
                    content.proposal.title,
                    content.proposal.prompt
                )
                is GlobalChatCard.Content.Ship -> Triple(
                    content.ship.workspaceTitle,
                    content.ship.label,
                    "Ship ${content.ship.label}"
                )
                is GlobalChatCard.Content.Ask -> Triple(
                    content.ask.workspaceTitle,
                    content.ask.surfaceTitle,
                    content.ask.question
                )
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
