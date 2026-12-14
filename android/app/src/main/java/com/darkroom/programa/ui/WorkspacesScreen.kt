package com.darkroom.programa.ui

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
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Add
import androidx.compose.material.icons.filled.Close
import androidx.compose.material.icons.filled.MoreVert
import androidx.compose.material.icons.filled.PushPin
import androidx.compose.material.icons.filled.Search
import androidx.compose.material.icons.filled.Terminal
import androidx.compose.material.icons.filled.WifiOff
import androidx.compose.material.icons.outlined.Settings
import androidx.compose.material3.Card
import androidx.compose.material3.CardDefaults
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.ExtendedFloatingActionButton
import androidx.compose.material3.FilterChip
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Scaffold
import androidx.compose.material3.SnackbarHost
import androidx.compose.material3.SnackbarHostState
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBar
import androidx.compose.material3.minimumInteractiveComponentSize
import androidx.compose.material3.pulltorefresh.PullToRefreshBox
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.darkroom.programa.store.CompanionStore
import com.darkroom.programa.store.CompanionUiState
import com.darkroom.programa.store.ConnectionState
import com.darkroom.programa.ui.theme.ProgramaColors
import com.darkroom.programa.wire.MobileChatWire
import com.darkroom.programa.wire.PaneSplitDirection
import com.darkroom.programa.wire.RemoteWorkspace
import com.darkroom.programa.wire.WorkspaceIssue
import com.darkroom.programa.wire.WorkspacePaneCreateSpec
import kotlinx.coroutines.launch

private enum class WorkspaceFilter(val label: String, val matches: (RemoteWorkspace) -> Boolean) {
    ALL("All", { true }),
    NEEDS_YOU("Needs You", { it.status == WorkspaceStatus.NEEDS_YOU }),
    WORKING("Working", { it.status == WorkspaceStatus.WORKING }),
    READY("Ready", { it.status == WorkspaceStatus.READY })
}

private fun RemoteWorkspace.matches(query: String): Boolean {
    if (query.isBlank()) return true
    val needle = query.trim()
    return listOfNotNull(title, directory, repoRoot, gitBranch, pullRequest?.label).any { it.contains(needle, ignoreCase = true) } ||
        surfaces.any { it.title.contains(needle, ignoreCase = true) || it.seatName?.contains(needle, ignoreCase = true) == true }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun WorkspacesScreen(
    store: CompanionStore,
    uiState: CompanionUiState,
    onOpenWorkspace: (workspaceID: String, surfaceID: String?, tab: WorkspaceDetailTab) -> Unit,
    onNewWorkspace: () -> Unit,
    onOpenSettings: () -> Unit
) {
    val scope = rememberCoroutineScope()
    val snackbar = remember { SnackbarHostState() }
    val runner = rememberWorkspaceActionRunner(snackbar)
    var refreshing by remember { mutableStateOf(false) }
    var filter by remember { mutableStateOf(WorkspaceFilter.ALL) }
    var searching by remember { mutableStateOf(false) }
    var query by remember { mutableStateOf("") }
    var renaming by remember { mutableStateOf<RemoteWorkspace?>(null) }
    var closing by remember { mutableStateOf<RemoteWorkspace?>(null) }

    val snapshot = uiState.workspaceSnapshot
    val workspaces = snapshot?.workspaces.orEmpty()
    val visible = remember(workspaces, filter, query) {
        workspaces.filter { filter.matches(it) && it.matches(query) }
    }

    fun refresh() {
        scope.launch {
            refreshing = true
            store.refreshAll()
            refreshing = false
        }
    }

    Scaffold(
        topBar = {
            TopAppBar(
                title = {
                    Column {
                        Text("Workspaces")
                        snapshot?.hostName?.let {
                            Text(
                                it,
                                style = MaterialTheme.typography.labelMedium,
                                color = MaterialTheme.colorScheme.onSurfaceVariant
                            )
                        }
                    }
                },
                actions = {
                    if (uiState.canViewWorkspaces) {
                        IconButton(onClick = {
                            searching = !searching
                            if (!searching) query = ""
                        }) {
                            Icon(
                                if (searching) Icons.Default.Close else Icons.Default.Search,
                                contentDescription = if (searching) "Close Search" else "Search Workspaces"
                            )
                        }
                    }
                    IconButton(onClick = onOpenSettings) {
                        Icon(Icons.Outlined.Settings, contentDescription = "Settings")
                    }
                }
            )
        },
        snackbarHost = { SnackbarHost(snackbar) },
        floatingActionButton = {
            if (uiState.canCreateWorkspaces) {
                ExtendedFloatingActionButton(
                    onClick = onNewWorkspace,
                    icon = { Icon(Icons.Default.Add, contentDescription = null) },
                    text = { Text("New Workspace") }
                )
            }
        }
    ) { padding ->
        PullToRefreshBox(
            isRefreshing = refreshing,
            onRefresh = { refresh() },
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
                    item(key = "offline") { OfflineBanner(offline.issue.label, retrying = refreshing, onRetry = { refresh() }) }
                }

                accessGuidance(uiState)?.let { (title, detail) ->
                    item(key = "access") { AccessNotice(title = title, detail = detail) }
                }

                if (searching) {
                    item(key = "search") {
                        OutlinedTextField(
                            value = query,
                            onValueChange = { query = it },
                            singleLine = true,
                            placeholder = { Text("Search by name, folder or branch") },
                            leadingIcon = { Icon(Icons.Default.Search, contentDescription = null) },
                            modifier = Modifier.fillMaxWidth()
                        )
                    }
                }

                val attention = snapshot?.attention.orEmpty()
                if (attention.isNotEmpty()) {
                    item(key = "attention") {
                        AttentionStrip(
                            items = attention,
                            store = store,
                            canControl = uiState.canControlWorkspaces,
                            runner = runner,
                            onOpen = onOpenWorkspace
                        )
                    }
                }

                if (workspaces.isNotEmpty()) {
                    item(key = "filters") {
                        Row(
                            modifier = Modifier.horizontalScroll(rememberScrollState()),
                            horizontalArrangement = Arrangement.spacedBy(8.dp)
                        ) {
                            WorkspaceFilter.entries.forEach { option ->
                                val count = workspaces.count(option.matches)
                                FilterChip(
                                    selected = filter == option,
                                    onClick = { filter = option },
                                    label = { Text(if (option == WorkspaceFilter.ALL) option.label else "${option.label} $count") }
                                )
                            }
                        }
                    }
                }

                when {
                    snapshot == null && uiState.canViewWorkspaces.not() && uiState.workspaceIssue == null &&
                        uiState.supportsWorkspaces && offline == null -> item(key = "loading") { LoadingRow() }
                    snapshot == null -> Unit
                    visible.isEmpty() -> item(key = "empty") {
                        EmptyWorkspaces(
                            filtered = workspaces.isNotEmpty(),
                            canCreate = uiState.canCreateWorkspaces,
                            onShowAll = {
                                filter = WorkspaceFilter.ALL
                                query = ""
                            }
                        )
                    }
                    else -> items(visible, key = { it.id }) { workspace ->
                        WorkspaceCard(
                            workspace = workspace,
                            canControl = uiState.canControlWorkspaces,
                            canManagePanes = uiState.canManagePanes,
                            onOpen = { surfaceID -> onOpenWorkspace(workspace.id, surfaceID, WorkspaceDetailTab.TERMINAL) },
                            onRename = { renaming = workspace },
                            onNewPane = {
                                runner.run("pane-${workspace.id}") {
                                    store.createPane(
                                        WorkspacePaneCreateSpec(MobileChatWire.newUuid(), workspace.id, PaneSplitDirection.RIGHT)
                                    )
                                }
                            },
                            onClose = { closing = workspace }
                        )
                    }
                }

                item { Spacer(Modifier.height(80.dp)) }
            }
        }
    }

    renaming?.let { workspace ->
        RenameWorkspaceDialog(
            currentTitle = workspace.title,
            onRename = { title ->
                renaming = null
                runner.run("rename-${workspace.id}") { store.renameWorkspace(workspace.id, title) }
            },
            onDismiss = { renaming = null }
        )
    }
    closing?.let { workspace ->
        CloseWorkspaceDialog(
            workspaceTitle = workspace.title,
            onConfirm = {
                closing = null
                runner.run("close-${workspace.id}") { store.closeWorkspace(workspace.id) }
            },
            onDismiss = { closing = null }
        )
    }
}

/** Why workspaces are hidden or read-only, naming the host's Mobile Access tiers. */
private fun accessGuidance(uiState: CompanionUiState): Pair<String, String>? = when {
    uiState.connection is ConnectionState.Offline && uiState.workspaceSnapshot == null -> null
    !uiState.supportsWorkspaces ->
        "Update Programa on Your Computer" to
            "This computer’s Programa is too old to share workspaces. Update it to see and control workspaces here."
    uiState.workspaceIssue == WorkspaceIssue.DISABLED || (uiState.workspaceSnapshot != null && !uiState.canViewWorkspaces) ->
        "Workspace Access Is Off" to
            "On your computer, open Programa Settings → Mobile Access and choose View Workspaces or Control Workspaces."
    uiState.canViewWorkspaces && !uiState.canControlWorkspaces -> READ_ONLY_TITLE to READ_ONLY_DETAIL
    else -> uiState.workspaceIssue?.let { "Couldn’t Refresh Workspaces" to it.label }
}

@Composable
private fun OfflineBanner(label: String, retrying: Boolean, onRetry: () -> Unit) {
    Card(
        colors = CardDefaults.cardColors(containerColor = MaterialTheme.colorScheme.errorContainer),
        modifier = Modifier.fillMaxWidth()
    ) {
        Row(
            modifier = Modifier.padding(start = 12.dp, end = 4.dp, top = 4.dp, bottom = 4.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(10.dp)
        ) {
            Icon(Icons.Default.WifiOff, contentDescription = null, tint = MaterialTheme.colorScheme.onErrorContainer)
            Text(
                text = label,
                style = MaterialTheme.typography.bodySmall,
                color = MaterialTheme.colorScheme.onErrorContainer,
                modifier = Modifier.weight(1f)
            )
            TextButton(onClick = onRetry, enabled = !retrying) {
                Text(if (retrying) "Retrying…" else "Retry", color = MaterialTheme.colorScheme.onErrorContainer)
            }
        }
    }
}

@Composable
private fun LoadingRow() {
    Box(
        modifier = Modifier
            .fillMaxWidth()
            .padding(vertical = 48.dp),
        contentAlignment = Alignment.Center
    ) { CircularProgressIndicator() }
}

@Composable
private fun EmptyWorkspaces(filtered: Boolean, canCreate: Boolean, onShowAll: () -> Unit) {
    Column(
        modifier = Modifier
            .fillMaxWidth()
            .padding(vertical = 40.dp, horizontal = 24.dp),
        horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.spacedBy(8.dp)
    ) {
        Icon(Icons.Default.Terminal, contentDescription = null, tint = MaterialTheme.colorScheme.onSurfaceVariant)
        if (filtered) {
            Text("No Matching Workspaces", style = MaterialTheme.typography.titleMedium)
            TextButton(onClick = onShowAll) { Text("Show All Workspaces") }
        } else {
            Text("No Open Workspaces", style = MaterialTheme.typography.titleMedium)
            Text(
                text = if (canCreate) "Tap New Workspace to start one on your computer." else "Workspaces you open on your computer show up here.",
                style = MaterialTheme.typography.bodyMedium,
                color = MaterialTheme.colorScheme.onSurfaceVariant
            )
        }
    }
}

@Composable
private fun WorkspaceCard(
    workspace: RemoteWorkspace,
    canControl: Boolean,
    canManagePanes: Boolean,
    onOpen: (surfaceID: String?) -> Unit,
    onRename: () -> Unit,
    onNewPane: () -> Unit,
    onClose: () -> Unit
) {
    var menuOpen by remember { mutableStateOf(false) }
    val status = workspace.status
    val primary = workspace.surfaces.firstOrNull { it.status == WorkspaceStatus.NEEDS_YOU }
        ?: workspace.surfaces.firstOrNull { it.isFocused }
        ?: workspace.surfaces.firstOrNull()

    Card(
        modifier = Modifier
            .fillMaxWidth()
            .clickable { onOpen(primary?.id) },
        colors = CardDefaults.cardColors(containerColor = MaterialTheme.colorScheme.surfaceVariant)
    ) {
        Column(
            modifier = Modifier.padding(start = 16.dp, top = 12.dp, bottom = 14.dp, end = 4.dp),
            verticalArrangement = Arrangement.spacedBy(8.dp)
        ) {
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                StatusDot(status.color())
                if (workspace.isPinned) {
                    Icon(
                        Icons.Default.PushPin,
                        contentDescription = "Pinned",
                        tint = MaterialTheme.colorScheme.onSurfaceVariant,
                        modifier = Modifier.height(14.dp)
                    )
                }
                Text(
                    text = workspace.title,
                    style = MaterialTheme.typography.titleMedium,
                    fontWeight = FontWeight.SemiBold,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.weight(1f)
                )
                if (workspace.unreadCount > 0) {
                    StatusPill(label = workspace.unreadCount.toString(), color = MaterialTheme.colorScheme.primary)
                }
                if (canControl) {
                    Box {
                        IconButton(onClick = { menuOpen = true }) {
                            Icon(Icons.Default.MoreVert, contentDescription = "Workspace Actions")
                        }
                        DropdownMenu(expanded = menuOpen, onDismissRequest = { menuOpen = false }) {
                            DropdownMenuItem(text = { Text("Rename…") }, onClick = {
                                menuOpen = false
                                onRename()
                            })
                            if (canManagePanes) {
                                DropdownMenuItem(text = { Text("New Pane") }, onClick = {
                                    menuOpen = false
                                    onNewPane()
                                })
                            }
                            DropdownMenuItem(
                                text = { Text("Close Workspace…", color = MaterialTheme.colorScheme.error) },
                                onClick = {
                                    menuOpen = false
                                    onClose()
                                }
                            )
                        }
                    }
                } else {
                    Spacer(Modifier.height(48.dp))
                }
            }

            WorkspaceMetaRow(workspace)

            if (workspace.surfaces.isNotEmpty()) {
                Row(
                    modifier = Modifier.horizontalScroll(rememberScrollState()),
                    horizontalArrangement = Arrangement.spacedBy(6.dp)
                ) {
                    workspace.surfaces.forEach { surface ->
                        StatusPill(label = surface.displayLabel, color = surface.status.color())
                    }
                }
            }

            primary?.prompt?.let { prompt ->
                Text(
                    text = prompt.command ?: prompt.text,
                    style = MaterialTheme.typography.bodyMedium,
                    maxLines = 2,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.padding(end = 12.dp)
                )
            }
        }
    }
}

@Composable
private fun WorkspaceMetaRow(workspace: RemoteWorkspace) {
    Row(
        modifier = Modifier
            .horizontalScroll(rememberScrollState())
            .minimumInteractiveComponentSize(),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(6.dp)
    ) {
        workspace.locationLabel?.let {
            Text(it, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
        }
        workspace.gitBranch?.let { StatusPill(label = it, color = MaterialTheme.colorScheme.secondary) }
        if (workspace.isWorktree) StatusPill(label = "worktree", color = MaterialTheme.colorScheme.tertiary)
        workspace.pullRequest?.let { pr -> StatusPill(label = "${pr.label} · ${pr.checksLabel}", color = pr.color()) }
        if (workspace.ports.isNotEmpty()) {
            val count = workspace.ports.size
            StatusPill(label = if (count == 1) "1 port" else "$count ports", color = ProgramaColors.StatusWorking)
        }
    }
}
