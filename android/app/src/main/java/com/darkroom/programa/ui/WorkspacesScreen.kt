package com.darkroom.programa.ui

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
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Add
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
import androidx.compose.material3.Text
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
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.darkroom.programa.store.CompanionStore
import com.darkroom.programa.store.CompanionUiState
import com.darkroom.programa.store.ConnectionState
import com.darkroom.programa.transport.PairedMac
import com.darkroom.programa.ui.theme.ProgramaColors
import com.darkroom.programa.wire.GlobalChatDigest
import com.darkroom.programa.wire.GlobalChatPrompt
import com.darkroom.programa.wire.GlobalChatRequest
import com.darkroom.programa.wire.GlobalChatSurface
import com.darkroom.programa.wire.GlobalChatWorkspace
import com.darkroom.programa.wire.MobileChatWorkspace
import kotlinx.coroutines.launch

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

    val sortedWorkspaces = remember(uiState.globalSnapshot?.workspaces) {
        (uiState.globalSnapshot?.workspaces ?: emptyList()).sortedWith(
            compareBy<GlobalChatWorkspace> { urgencyRank(it) }
                .thenBy(String.CASE_INSENSITIVE_ORDER) { it.title }
        )
    }

    LaunchedEffect(uiState.globalSnapshot == null) {
        if (uiState.globalSnapshot == null) {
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
            if (uiState.repositories.isNotEmpty()) {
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

                val digest = uiState.globalSnapshot?.digest
                if (digest != null) {
                    item(key = "live-digest") {
                        LiveDigestSummaryCard(digest = digest)
                    }
                }

                if (sortedWorkspaces.isEmpty()) {
                    item(key = "empty-state") {
                        if (uiState.globalSnapshot == null) {
                            Box(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .padding(vertical = 48.dp),
                                contentAlignment = Alignment.Center
                            ) {
                                CircularProgressIndicator()
                            }
                        } else {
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
                                    text = "Tap + New Task to launch a new agent workspace on your Mac.",
                                    style = MaterialTheme.typography.bodyMedium,
                                    color = MaterialTheme.colorScheme.onSurfaceVariant
                                )
                            }
                        }
                    }
                } else {
                    items(sortedWorkspaces, key = { it.id }) { workspace ->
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
private fun LiveDigestSummaryCard(digest: GlobalChatDigest) {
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
            Text(
                text = digest.headline,
                style = MaterialTheme.typography.titleSmall,
                fontWeight = FontWeight.SemiBold,
                color = MaterialTheme.colorScheme.onSecondaryContainer,
                maxLines = 2,
                overflow = TextOverflow.Ellipsis
            )
            Row(
                modifier = Modifier.horizontalScroll(rememberScrollState()),
                horizontalArrangement = Arrangement.spacedBy(8.dp),
                verticalAlignment = Alignment.CenterVertically
            ) {
                StatusPill(
                    label = "${digest.needsYou} Needs You",
                    color = if (digest.needsYou > 0) {
                        ProgramaColors.StatusNeedsYou
                    } else {
                        MaterialTheme.colorScheme.onSurfaceVariant
                    }
                )
                StatusPill(
                    label = "${digest.inProgress} Working",
                    color = if (digest.inProgress > 0) {
                        ProgramaColors.StatusWorking
                    } else {
                        MaterialTheme.colorScheme.onSurfaceVariant
                    }
                )
                StatusPill(
                    label = "${digest.done} Ready",
                    color = if (digest.done > 0) {
                        ProgramaColors.StatusPrReady
                    } else {
                        MaterialTheme.colorScheme.onSurfaceVariant
                    }
                )
                if (unverified > 0) {
                    StatusPill(
                        label = "$unverified Unverified",
                        color = ProgramaColors.StatusNeedsYou
                    )
                }
                if (failed > 0) {
                    StatusPill(
                        label = "$failed Failed",
                        color = ProgramaColors.DiffRemove
                    )
                }
            }
        }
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
