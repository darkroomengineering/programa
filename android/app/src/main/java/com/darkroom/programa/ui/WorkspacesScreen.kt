package com.darkroom.programa.ui

import androidx.compose.foundation.BorderStroke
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
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Add
import androidx.compose.material.icons.filled.ErrorOutline
import androidx.compose.material.icons.filled.MoreVert
import androidx.compose.material.icons.filled.Refresh
import androidx.compose.material.icons.filled.Terminal
import androidx.compose.material.icons.filled.WifiOff
import androidx.compose.material.icons.outlined.Settings
import androidx.compose.material3.Button
import androidx.compose.material3.Card
import androidx.compose.material3.CardDefaults
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.ExtendedFloatingActionButton
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBar
import androidx.compose.material3.minimumInteractiveComponentSize
import androidx.compose.material3.pulltorefresh.PullToRefreshBox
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
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.darkroom.programa.store.CompanionStore
import com.darkroom.programa.store.CompanionUiState
import com.darkroom.programa.store.ConnectionState
import com.darkroom.programa.transport.PairedMac
import com.darkroom.programa.ui.theme.ProgramaColors
import com.darkroom.programa.wire.GlobalChatDigest
import com.darkroom.programa.wire.GlobalChatIssue
import com.darkroom.programa.wire.GlobalChatPrompt
import com.darkroom.programa.wire.GlobalChatRequest
import com.darkroom.programa.wire.GlobalChatSurface
import com.darkroom.programa.wire.GlobalChatWorkspace
import com.darkroom.programa.wire.MobileChatWorkspace
import com.darkroom.programa.wire.UltronProofVerdict
import kotlinx.coroutines.launch

private enum class WorkspaceDigestFilter(val label: String) {
    NEEDS_YOU("Needs You"),
    WORKING("Working"),
    READY("Ready"),
    UNVERIFIED("Unverified"),
    FAILED("Failed")
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun WorkspacesScreen(
    store: CompanionStore,
    uiState: CompanionUiState,
    mac: PairedMac,
    onOpenWorkspace: (workspaceID: String, surfaceID: String?) -> Unit,
    onNewTask: () -> Unit,
    onOpenSettings: () -> Unit,
    onForgetMac: () -> Unit
) {
    val scope = rememberCoroutineScope()
    var refreshing by remember { mutableStateOf(false) }
    var menuExpanded by remember { mutableStateOf(false) }
    var busyPromptIDs by remember { mutableStateOf(emptySet<String>()) }
    var activeFilter by remember { mutableStateOf<WorkspaceDigestFilter?>(null) }

    val sortedWorkspaces = remember(uiState.globalSnapshot?.workspaces) {
        (uiState.globalSnapshot?.workspaces ?: emptyList()).sortedWith(
            compareBy<GlobalChatWorkspace> { urgencyRank(it) }
                .thenBy(String.CASE_INSENSITIVE_ORDER) { it.title }
        )
    }

    val digest = uiState.globalSnapshot?.digest
    val visibleWorkspaces = remember(sortedWorkspaces, digest, activeFilter) {
        filterWorkspaces(sortedWorkspaces, digest, activeFilter)
    }

    LaunchedEffect(uiState.globalSnapshot == null, uiState.globalIssue == null) {
        if (uiState.globalSnapshot == null && uiState.globalIssue == null) {
            store.refreshGlobalSnapshot()
        }
    }

    fun triggerRefresh() {
        scope.launch {
            refreshing = true
            store.refresh()
            store.refreshGlobalSnapshot()
            refreshing = false
        }
    }

    Scaffold(
        topBar = {
            TopAppBar(
                title = { Text("Workspaces") },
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
                                    triggerRefresh()
                                }
                            )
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
        },
        floatingActionButton = {
            if (uiState.canLaunchTask) {
                ExtendedFloatingActionButton(
                    onClick = onNewTask,
                    icon = { Icon(Icons.Default.Add, contentDescription = null) },
                    text = { Text("New Task") }
                )
            }
        }
    ) { padding ->
        PullToRefreshBox(
            isRefreshing = refreshing,
            onRefresh = { triggerRefresh() },
            modifier = Modifier
                .fillMaxSize()
                .padding(padding)
        ) {
            LazyColumn(
                modifier = Modifier.fillMaxSize(),
                contentPadding = PaddingValues(horizontal = 16.dp, vertical = 12.dp),
                verticalArrangement = Arrangement.spacedBy(12.dp)
            ) {
                val offline = uiState.connection as? ConnectionState.Offline
                if (offline != null) {
                    item(key = "offline-banner") {
                        Card(
                            colors = CardDefaults.cardColors(
                                containerColor = MaterialTheme.colorScheme.errorContainer
                            ),
                            modifier = Modifier.fillMaxWidth()
                        ) {
                            Row(
                                modifier = Modifier.padding(12.dp),
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(10.dp)
                            ) {
                                Icon(
                                    Icons.Default.WifiOff,
                                    contentDescription = null,
                                    tint = MaterialTheme.colorScheme.onErrorContainer
                                )
                                Text(
                                    text = offline.issue.label,
                                    style = MaterialTheme.typography.bodySmall,
                                    color = MaterialTheme.colorScheme.onErrorContainer
                                )
                            }
                        }
                    }
                }

                if (digest != null) {
                    item(key = "live-digest") {
                        LiveDigestSummaryCard(
                            digest = digest,
                            activeFilter = activeFilter,
                            onToggleFilter = { selected ->
                                activeFilter = if (activeFilter == selected) null else selected
                            }
                        )
                    }
                }

                if (visibleWorkspaces.isEmpty()) {
                    item(key = "empty-state") {
                        val globalIssue = uiState.globalIssue
                        when {
                            uiState.globalSnapshot == null && globalIssue != null -> {
                                GlobalIssueStateCard(
                                    issue = globalIssue,
                                    retrying = refreshing,
                                    onRetry = { triggerRefresh() },
                                    modifier = Modifier.padding(vertical = 24.dp)
                                )
                            }
                            uiState.globalSnapshot == null && offline != null -> {
                                GlobalIssueStateCard(
                                    issue = GlobalChatIssue.UNAVAILABLE,
                                    detailOverride = offline.issue.label,
                                    retrying = refreshing,
                                    onRetry = { triggerRefresh() },
                                    modifier = Modifier.padding(vertical = 24.dp)
                                )
                            }
                            uiState.globalSnapshot == null -> {
                                Box(
                                    modifier = Modifier
                                        .fillMaxWidth()
                                        .padding(vertical = 48.dp),
                                    contentAlignment = Alignment.Center
                                ) {
                                    CircularProgressIndicator()
                                }
                            }
                            activeFilter != null && sortedWorkspaces.isNotEmpty() -> {
                                Column(
                                    modifier = Modifier
                                        .fillMaxWidth()
                                        .padding(vertical = 36.dp, horizontal = 24.dp),
                                    horizontalAlignment = Alignment.CenterHorizontally,
                                    verticalArrangement = Arrangement.spacedBy(8.dp)
                                ) {
                                    Text(
                                        text = "No ${activeFilter!!.label} workspaces",
                                        style = MaterialTheme.typography.titleMedium
                                    )
                                    TextButton(onClick = { activeFilter = null }) {
                                        Text("Show All Workspaces")
                                    }
                                }
                            }
                            else -> {
                                Column(
                                    modifier = Modifier
                                        .fillMaxWidth()
                                        .padding(vertical = 48.dp, horizontal = 24.dp),
                                    horizontalAlignment = Alignment.CenterHorizontally,
                                    verticalArrangement = Arrangement.spacedBy(8.dp)
                                ) {
                                    Icon(
                                        Icons.Default.Terminal,
                                        contentDescription = null,
                                        tint = MaterialTheme.colorScheme.onSurfaceVariant
                                    )
                                    Text(
                                        text = "No Open Workspaces",
                                        style = MaterialTheme.typography.titleMedium
                                    )
                                    Text(
                                        text = if (uiState.canLaunchTask) {
                                            "Tap New Task to start a workspace on your computer."
                                        } else {
                                            "On your computer, check Share Task Repositories and Allow Typing in Terminals under Mobile Access."
                                        },
                                        style = MaterialTheme.typography.bodyMedium,
                                        color = MaterialTheme.colorScheme.onSurfaceVariant
                                    )
                                }
                            }
                        }
                    }
                } else {
                    items(visibleWorkspaces, key = { it.id }) { workspace ->
                        WorkspaceCard(
                            workspace = workspace,
                            busyPromptIDs = busyPromptIDs,
                            onOpen = { surfaceID -> onOpenWorkspace(workspace.id, surfaceID) },
                            onAnswer = { promptID, allow ->
                                busyPromptIDs = busyPromptIDs + promptID
                                scope.launch {
                                    store.global(GlobalChatRequest.Answer(promptID = promptID, allow = allow))
                                    store.refreshGlobalSnapshot()
                                    busyPromptIDs = busyPromptIDs - promptID
                                }
                            },
                            onPick = { promptID, number ->
                                busyPromptIDs = busyPromptIDs + promptID
                                scope.launch {
                                    store.global(GlobalChatRequest.Pick(promptID = promptID, number = number))
                                    store.refreshGlobalSnapshot()
                                    busyPromptIDs = busyPromptIDs - promptID
                                }
                            }
                        )
                    }
                }

                item { Spacer(Modifier.height(72.dp)) }
            }
        }
    }
}

@Composable
private fun LiveDigestSummaryCard(
    digest: GlobalChatDigest,
    activeFilter: WorkspaceDigestFilter?,
    onToggleFilter: (WorkspaceDigestFilter) -> Unit
) {
    val unverified = digest.unverifiedDone ?: 0
    val failed = digest.failedProofs ?: 0
    Card(
        modifier = Modifier.fillMaxWidth(),
        colors = CardDefaults.cardColors(containerColor = MaterialTheme.colorScheme.secondaryContainer)
    ) {
        Column(
            modifier = Modifier.padding(14.dp),
            verticalArrangement = Arrangement.spacedBy(8.dp)
        ) {
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(8.dp)
            ) {
                Text(
                    text = digest.headline,
                    style = MaterialTheme.typography.titleSmall,
                    fontWeight = FontWeight.SemiBold,
                    color = MaterialTheme.colorScheme.onSecondaryContainer,
                    maxLines = 2,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.weight(1f)
                )
                if (activeFilter != null) {
                    TextButton(
                        onClick = { onToggleFilter(activeFilter) },
                        contentPadding = PaddingValues(horizontal = 8.dp, vertical = 2.dp)
                    ) {
                        Text("Clear")
                    }
                }
            }
            Row(
                modifier = Modifier.horizontalScroll(rememberScrollState()),
                horizontalArrangement = Arrangement.spacedBy(8.dp),
                verticalAlignment = Alignment.CenterVertically
            ) {
                InteractiveStatusPill(
                    label = "${digest.needsYou} Needs You",
                    color = if (digest.needsYou > 0) {
                        ProgramaColors.StatusNeedsYou
                    } else {
                        MaterialTheme.colorScheme.onSurfaceVariant
                    },
                    selected = activeFilter == WorkspaceDigestFilter.NEEDS_YOU,
                    onClick = { onToggleFilter(WorkspaceDigestFilter.NEEDS_YOU) }
                )
                InteractiveStatusPill(
                    label = "${digest.inProgress} Working",
                    color = if (digest.inProgress > 0) {
                        ProgramaColors.StatusWorking
                    } else {
                        MaterialTheme.colorScheme.onSurfaceVariant
                    },
                    selected = activeFilter == WorkspaceDigestFilter.WORKING,
                    onClick = { onToggleFilter(WorkspaceDigestFilter.WORKING) }
                )
                InteractiveStatusPill(
                    label = "${digest.done} Ready",
                    color = if (digest.done > 0) {
                        ProgramaColors.StatusPrReady
                    } else {
                        MaterialTheme.colorScheme.onSurfaceVariant
                    },
                    selected = activeFilter == WorkspaceDigestFilter.READY,
                    onClick = { onToggleFilter(WorkspaceDigestFilter.READY) }
                )
                if (unverified > 0) {
                    InteractiveStatusPill(
                        label = "$unverified Unverified",
                        color = ProgramaColors.StatusNeedsYou,
                        selected = activeFilter == WorkspaceDigestFilter.UNVERIFIED,
                        onClick = { onToggleFilter(WorkspaceDigestFilter.UNVERIFIED) }
                    )
                }
                if (failed > 0) {
                    InteractiveStatusPill(
                        label = "$failed Failed",
                        color = ProgramaColors.DiffRemove,
                        selected = activeFilter == WorkspaceDigestFilter.FAILED,
                        onClick = { onToggleFilter(WorkspaceDigestFilter.FAILED) }
                    )
                }
            }
        }
    }
}

@Composable
private fun InteractiveStatusPill(
    label: String,
    color: Color,
    selected: Boolean,
    onClick: () -> Unit
) {
    val shape = RoundedCornerShape(50)
    Surface(
        onClick = onClick,
        shape = shape,
        color = if (selected) color else color.copy(alpha = 0.16f),
        border = if (selected) BorderStroke(1.dp, color) else null
    ) {
        Text(
            text = label,
            style = MaterialTheme.typography.labelSmall,
            fontWeight = FontWeight.SemiBold,
            color = if (selected) Color.White else color,
            modifier = Modifier.padding(horizontal = 10.dp, vertical = 6.dp)
        )
    }
}

@Composable
internal fun GlobalIssueStateCard(
    issue: GlobalChatIssue,
    retrying: Boolean,
    onRetry: () -> Unit,
    modifier: Modifier = Modifier,
    detailOverride: String? = null
) {
    val (title, defaultDetail) = when (issue) {
        GlobalChatIssue.DISABLED ->
            "Global Chat Sharing Is Off" to
                "On your computer, open Programa Settings → Integrations → Mobile Access and turn on Share Global Chat."
        GlobalChatIssue.SIGN_IN_REQUIRED ->
            "Sign In Required" to
                "Sign in to your agent provider in Programa on your Mac, then try again."
        GlobalChatIssue.PROVIDER_UNAVAILABLE ->
            "Agent Provider Unavailable" to
                "The selected AI provider is unavailable on your Mac. Check Programa Settings and try again."
        GlobalChatIssue.BUSY ->
            "Mac Is Busy" to
                "Programa on your Mac is busy right now. Try again in a moment."
        GlobalChatIssue.STALE ->
            "State Out of Date" to
                "Refresh to sync the latest state from your Mac."
        GlobalChatIssue.STORAGE ->
            "Storage Error" to
                "Programa could not read chat state on your Mac. Try again."
        GlobalChatIssue.INVALID, GlobalChatIssue.UNAVAILABLE ->
            "Couldn’t Connect to Programa" to
                "Check that your computer is awake, Programa is running and Mobile Access is on."
    }

    Card(
        modifier = modifier.fillMaxWidth(),
        colors = CardDefaults.cardColors(containerColor = MaterialTheme.colorScheme.surfaceVariant)
    ) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .padding(20.dp),
            horizontalAlignment = Alignment.CenterHorizontally,
            verticalArrangement = Arrangement.spacedBy(10.dp)
        ) {
            Icon(
                imageVector = Icons.Default.ErrorOutline,
                contentDescription = null,
                tint = ProgramaColors.StatusNeedsYou,
                modifier = Modifier.size(28.dp)
            )
            Text(
                text = title,
                style = MaterialTheme.typography.titleMedium,
                fontWeight = FontWeight.SemiBold,
                textAlign = TextAlign.Center
            )
            Text(
                text = detailOverride ?: defaultDetail,
                style = MaterialTheme.typography.bodyMedium,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
                textAlign = TextAlign.Center
            )
            Button(
                onClick = onRetry,
                enabled = !retrying,
                modifier = Modifier.minimumInteractiveComponentSize()
            ) {
                if (retrying) {
                    CircularProgressIndicator(
                        modifier = Modifier.size(16.dp),
                        strokeWidth = 2.dp,
                        color = MaterialTheme.colorScheme.onPrimary
                    )
                    Spacer(Modifier.width(8.dp))
                    Text("Retrying…")
                } else {
                    Icon(Icons.Default.Refresh, contentDescription = null)
                    Spacer(Modifier.width(8.dp))
                    Text("Retry")
                }
            }
        }
    }
}

private fun filterWorkspaces(
    workspaces: List<GlobalChatWorkspace>,
    digest: GlobalChatDigest?,
    filter: WorkspaceDigestFilter?
): List<GlobalChatWorkspace> {
    if (filter == null) return workspaces
    val needsYouIds = digest?.needsYouEntries.orEmpty().mapTo(HashSet()) { it.workspaceID }
    val workingIds = digest?.inProgressEntries.orEmpty().mapTo(HashSet()) { it.workspaceID }
    val allEntries = digest?.doneEntries.orEmpty() + digest?.needsYouEntries.orEmpty()
    val unverifiedIds = allEntries
        .filter { it.proofVerdict == UltronProofVerdict.CANNOT_TELL }
        .mapTo(HashSet()) { it.workspaceID }
    val failedIds = allEntries
        .filter { it.proofVerdict == UltronProofVerdict.FAIL }
        .mapTo(HashSet()) { it.workspaceID }
    val readyIds = digest?.doneEntries.orEmpty()
        .filter { it.proofVerdict == null || it.proofVerdict == UltronProofVerdict.PASS }
        .mapTo(HashSet()) { it.workspaceID }

    return when (filter) {
        WorkspaceDigestFilter.NEEDS_YOU -> workspaces.filter { ws ->
            ws.id in needsYouIds ||
                ws.surfaces.any { it.prompt != null || it.activity == MobileChatWorkspace.Activity.BLOCKED }
        }
        WorkspaceDigestFilter.WORKING -> workspaces.filter { ws ->
            ws.id in workingIds || (
                ws.surfaces.any { it.activity == MobileChatWorkspace.Activity.WORKING } &&
                    ws.surfaces.none { it.prompt != null || it.activity == MobileChatWorkspace.Activity.BLOCKED }
                )
        }
        WorkspaceDigestFilter.READY -> workspaces.filter { ws ->
            (ws.id in readyIds || ws.readyPullRequest != null) &&
                ws.id !in failedIds &&
                ws.id !in unverifiedIds
        }
        WorkspaceDigestFilter.UNVERIFIED -> workspaces.filter { ws -> ws.id in unverifiedIds }
        WorkspaceDigestFilter.FAILED -> workspaces.filter { ws -> ws.id in failedIds }
    }
}

@Composable
private fun WorkspaceCard(
    workspace: GlobalChatWorkspace,
    busyPromptIDs: Set<String>,
    onOpen: (surfaceID: String?) -> Unit,
    onAnswer: (promptID: String, allow: Boolean) -> Unit,
    onPick: (promptID: String, number: Int) -> Unit
) {
    val primary = remember(workspace) { primarySurface(workspace) }
    val (badgeLabel, badgeColor) = statusBadge(workspace, primary)
    val summary = summaryText(workspace, primary)

    Card(
        modifier = Modifier
            .fillMaxWidth()
            .clickable { onOpen(primary?.id) },
        colors = CardDefaults.cardColors(containerColor = MaterialTheme.colorScheme.surfaceVariant)
    ) {
        Column(
            modifier = Modifier.padding(16.dp),
            verticalArrangement = Arrangement.spacedBy(10.dp)
        ) {
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(8.dp)
            ) {
                Text(
                    text = workspace.title,
                    style = MaterialTheme.typography.titleMedium,
                    fontWeight = FontWeight.SemiBold,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.weight(1f)
                )
                val seatName = trimmedSeatName(primary)
                if (seatName != null) {
                    StatusPill(label = "@$seatName", color = MaterialTheme.colorScheme.primary)
                }
                StatusPill(label = badgeLabel, color = badgeColor)
            }

            Text(
                text = summary,
                style = MaterialTheme.typography.bodyMedium,
                color = if (primary?.prompt != null) {
                    MaterialTheme.colorScheme.onSurface
                } else {
                    MaterialTheme.colorScheme.onSurfaceVariant
                },
                maxLines = 3,
                overflow = TextOverflow.Ellipsis
            )

            val prompt = primary?.prompt
            if (prompt != null) {
                InlinePromptActions(
                    prompt = prompt,
                    isBusy = busyPromptIDs.contains(prompt.id),
                    onOpen = { onOpen(primary.id) },
                    onAnswer = { allow -> onAnswer(prompt.id, allow) },
                    onPick = { number -> onPick(prompt.id, number) }
                )
            }
        }
    }
}

@Composable
private fun StatusPill(label: String, color: Color) {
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
private fun InlinePromptActions(
    prompt: GlobalChatPrompt,
    isBusy: Boolean,
    onOpen: () -> Unit,
    onAnswer: (Boolean) -> Unit,
    onPick: (Int) -> Unit
) {
    when {
        prompt.kind == GlobalChatPrompt.Kind.PERMISSION -> {
            Row(horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                OutlinedButton(
                    onClick = { onAnswer(false) },
                    enabled = !isBusy,
                    contentPadding = PaddingValues(horizontal = 14.dp, vertical = 6.dp),
                    modifier = Modifier.minimumInteractiveComponentSize()
                ) {
                    Text("Deny")
                }
                if (prompt.reportsWholeCommand) {
                    Button(
                        onClick = { onAnswer(true) },
                        enabled = !isBusy,
                        contentPadding = PaddingValues(horizontal = 14.dp, vertical = 6.dp),
                        modifier = Modifier.minimumInteractiveComponentSize()
                    ) {
                        Text("Allow")
                    }
                } else {
                    Button(
                        onClick = onOpen,
                        enabled = !isBusy,
                        contentPadding = PaddingValues(horizontal = 14.dp, vertical = 6.dp),
                        modifier = Modifier.minimumInteractiveComponentSize()
                    ) {
                        Text("Review & Unblock")
                    }
                }
            }
        }
        prompt.kind == GlobalChatPrompt.Kind.QUESTION && !prompt.optionLabels.isNullOrEmpty() -> {
            Row(
                modifier = Modifier.horizontalScroll(rememberScrollState()),
                horizontalArrangement = Arrangement.spacedBy(8.dp)
            ) {
                prompt.optionLabels.take(4).forEachIndexed { idx, label ->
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
        }
        else -> {
            Button(
                onClick = onOpen,
                enabled = !isBusy,
                contentPadding = PaddingValues(horizontal = 14.dp, vertical = 6.dp),
                modifier = Modifier.minimumInteractiveComponentSize()
            ) {
                Text("Open to Unblock")
            }
        }
    }
}

private fun primarySurface(workspace: GlobalChatWorkspace): GlobalChatSurface? =
    workspace.surfaces.firstOrNull { it.prompt != null }
        ?: workspace.surfaces.firstOrNull { it.activity == MobileChatWorkspace.Activity.BLOCKED }
        ?: workspace.surfaces.firstOrNull { it.activity == MobileChatWorkspace.Activity.WORKING }
        ?: workspace.surfaces.firstOrNull { it.provider != null }
        ?: workspace.surfaces.firstOrNull()

internal fun urgencyRank(workspace: GlobalChatWorkspace): Int = when {
    workspace.surfaces.any { it.prompt != null || it.activity == MobileChatWorkspace.Activity.BLOCKED } -> 0
    workspace.surfaces.any { it.activity == MobileChatWorkspace.Activity.WORKING } -> 1
    workspace.readyPullRequest != null -> 2
    else -> 3
}

@Composable
private fun statusBadge(
    workspace: GlobalChatWorkspace,
    primary: GlobalChatSurface?
): Pair<String, Color> = when {
    primary?.prompt != null || primary?.activity == MobileChatWorkspace.Activity.BLOCKED ->
        "Needs You" to ProgramaColors.StatusNeedsYou
    primary?.activity == MobileChatWorkspace.Activity.WORKING ->
        "Working" to ProgramaColors.StatusWorking
    workspace.readyPullRequest != null ->
        workspace.readyPullRequest.label to ProgramaColors.StatusPrReady
    else ->
        "Idle" to MaterialTheme.colorScheme.onSurfaceVariant
}

private fun trimmedSeatName(surface: GlobalChatSurface?): String? =
    surface?.seatName?.trim()?.takeIf { it.isNotEmpty() }

private fun seatDisplayLabel(surface: GlobalChatSurface): String? {
    val seat = trimmedSeatName(surface)
    val provider = surface.provider?.title
    return when {
        seat != null && provider != null -> "$seat · $provider"
        seat != null -> seat
        else -> provider
    }
}

private fun summaryText(
    workspace: GlobalChatWorkspace,
    primary: GlobalChatSurface?
): String {
    val prompt = primary?.prompt
    if (prompt != null) {
        val trimmed = prompt.text.trim()
        return trimmed.ifEmpty { "Waiting for your approval or reply" }
    }
    val pr = workspace.readyPullRequest
    if (pr != null) {
        return "${pr.label} checks passed — ready to review or ship"
    }
    if (primary != null) {
        val agentName = seatDisplayLabel(primary)
        if (primary.activity == MobileChatWorkspace.Activity.WORKING) {
            return if (agentName != null) "$agentName is working" else "Agent is working"
        }
        val seatNames = workspace.surfaces.mapNotNull { trimmedSeatName(it) }
        if (seatNames.size > 1) {
            return seatNames.joinToString(" · ") { "@$it" }
        }
        if (agentName != null) {
            return "$agentName · Ready for instructions"
        }
    }
    if (workspace.surfaces.size > 1) {
        return "${workspace.surfaces.size} terminals"
    }
    return "Ready"
}
