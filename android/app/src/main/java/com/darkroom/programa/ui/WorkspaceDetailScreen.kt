package com.darkroom.programa.ui

import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.items
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.filled.Add
import androidx.compose.material.icons.filled.Code
import androidx.compose.material.icons.filled.Info
import androidx.compose.material.icons.filled.MoreVert
import androidx.compose.material.icons.filled.Terminal
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Scaffold
import androidx.compose.material3.SnackbarHost
import androidx.compose.material3.SnackbarHostState
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TopAppBar
import androidx.compose.material3.minimumInteractiveComponentSize
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.darkroom.programa.store.CompanionStore
import com.darkroom.programa.store.CompanionUiState
import com.darkroom.programa.wire.MobileChatWire
import com.darkroom.programa.wire.PaneSplitDirection
import com.darkroom.programa.wire.RemoteSurface
import com.darkroom.programa.wire.RemoteWorkspace
import com.darkroom.programa.wire.WorkspacePaneCreateSpec
import com.darkroom.programa.wire.WorkspaceResponse

enum class WorkspaceDetailTab(val label: String) {
    TERMINAL("Terminal"),
    CHANGES("Changes"),
    INFO("Info")
}

/** The surface to show: the one asked for, else one waiting on the owner, else the focused one. */
private fun RemoteWorkspace.resolveSurface(selectedID: String?): RemoteSurface? =
    surfaces.firstOrNull { selectedID != null && it.id.equals(selectedID, ignoreCase = true) }
        ?: surfaces.firstOrNull { it.prompt != null }
        ?: surfaces.firstOrNull { it.isFocused }
        ?: surfaces.firstOrNull()

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun WorkspaceDetailScreen(
    store: CompanionStore,
    uiState: CompanionUiState,
    workspaceID: String,
    initialSurfaceID: String?,
    initialTab: WorkspaceDetailTab,
    onBack: () -> Unit
) {
    val snackbar = remember { SnackbarHostState() }
    val runner = rememberWorkspaceActionRunner(snackbar)
    val workspace = uiState.workspaceSnapshot?.workspaces?.firstOrNull { it.id.equals(workspaceID, ignoreCase = true) }
    var selectedSurfaceID by rememberSaveable(workspaceID) { mutableStateOf(initialSurfaceID) }
    var tab by rememberSaveable(workspaceID) { mutableStateOf(initialTab) }
    var menuOpen by remember { mutableStateOf(false) }
    var renaming by remember { mutableStateOf(false) }
    var closingWorkspace by remember { mutableStateOf(false) }
    var closingPane by remember { mutableStateOf<RemoteSurface?>(null) }
    val surface = workspace?.resolveSurface(selectedSurfaceID)
    val canControl = uiState.canControlWorkspaces
    val tabs = WorkspaceDetailTab.entries.filter { it != WorkspaceDetailTab.CHANGES || uiState.canDiff }
    val shownTab = tab.takeIf { it in tabs } ?: WorkspaceDetailTab.TERMINAL

    fun newPane(direction: PaneSplitDirection) {
        val id = workspace?.id ?: return
        runner.run("pane-$id") { store.createPane(WorkspacePaneCreateSpec(MobileChatWire.newUuid(), id, direction)) }
    }

    Scaffold(
        modifier = Modifier.imePadding(),
        snackbarHost = { SnackbarHost(snackbar) },
        topBar = {
            TopAppBar(
                title = {
                    Column {
                        Text(workspace?.title ?: "Workspace", maxLines = 1, overflow = TextOverflow.Ellipsis)
                        val subtitle = listOfNotNull(workspace?.gitBranch, workspace?.locationLabel).joinToString(" · ")
                        if (subtitle.isNotEmpty()) {
                            Text(
                                subtitle,
                                style = MaterialTheme.typography.labelMedium,
                                color = MaterialTheme.colorScheme.onSurfaceVariant,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis
                            )
                        }
                    }
                },
                navigationIcon = {
                    IconButton(onClick = onBack) { Icon(Icons.AutoMirrored.Filled.ArrowBack, contentDescription = "Back") }
                },
                actions = {
                    if (workspace != null) {
                        if (uiState.canDiff) {
                            IconButton(
                                onClick = {
                                    tab = if (shownTab == WorkspaceDetailTab.CHANGES) {
                                        WorkspaceDetailTab.TERMINAL
                                    } else {
                                        WorkspaceDetailTab.CHANGES
                                    }
                                }
                            ) {
                                Icon(
                                    if (shownTab == WorkspaceDetailTab.CHANGES) Icons.Default.Terminal else Icons.Default.Code,
                                    contentDescription = if (shownTab == WorkspaceDetailTab.CHANGES) "Show Terminal" else "Changes"
                                )
                            }
                        }
                        IconButton(
                            onClick = {
                                tab = if (shownTab == WorkspaceDetailTab.INFO) {
                                    WorkspaceDetailTab.TERMINAL
                                } else {
                                    WorkspaceDetailTab.INFO
                                }
                            }
                        ) {
                            Icon(
                                if (shownTab == WorkspaceDetailTab.INFO) Icons.Default.Terminal else Icons.Default.Info,
                                contentDescription = if (shownTab == WorkspaceDetailTab.INFO) "Show Terminal" else "Info"
                            )
                        }
                    }
                    if (workspace != null && canControl) {
                        Box {
                            IconButton(onClick = { menuOpen = true }) {
                                Icon(Icons.Default.MoreVert, contentDescription = "Workspace Actions")
                            }
                            DropdownMenu(expanded = menuOpen, onDismissRequest = { menuOpen = false }) {
                                if (uiState.canManagePanes) {
                                    DropdownMenuItem(text = { Text("New Split Right") }, onClick = {
                                        menuOpen = false
                                        newPane(PaneSplitDirection.RIGHT)
                                    })
                                    DropdownMenuItem(text = { Text("New Split Down") }, onClick = {
                                        menuOpen = false
                                        newPane(PaneSplitDirection.DOWN)
                                    })
                                    DropdownMenuItem(text = { Text("New Tab") }, onClick = {
                                        menuOpen = false
                                        newPane(PaneSplitDirection.TAB)
                                    })
                                }
                                DropdownMenuItem(text = { Text("Rename…") }, onClick = {
                                    menuOpen = false
                                    renaming = true
                                })
                                DropdownMenuItem(
                                    text = { Text("Close Workspace…", color = MaterialTheme.colorScheme.error) },
                                    onClick = {
                                        menuOpen = false
                                        closingWorkspace = true
                                    }
                                )
                            }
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
            when {
                workspace == null && uiState.workspaceSnapshot == null -> Box(Modifier.fillMaxSize(), Alignment.Center) {
                    CircularProgressIndicator()
                }
                workspace == null -> IssueStateCard(
                    title = "Workspace Closed",
                    detail = "This workspace is no longer open on your computer.",
                    retrying = false,
                    onRetry = null,
                    modifier = Modifier.padding(16.dp)
                )
                else -> {
                    if (workspace.surfaces.size > 1) {
                        SurfaceStrip(
                            workspace = workspace,
                            selectedID = surface?.id,
                            canManagePanes = uiState.canManagePanes,
                            addBusy = runner.isBusy("pane-${workspace.id}"),
                            onSelect = { selectedSurfaceID = it.id },
                            onClose = { closingPane = it },
                            onAdd = { newPane(PaneSplitDirection.RIGHT) }
                        )
                    }
                    val content = Modifier.weight(1f)
                    when {
                        shownTab == WorkspaceDetailTab.INFO -> WorkspaceInfoPane(
                            store = store,
                            uiState = uiState,
                            workspace = workspace,
                            runner = runner,
                            onRename = { renaming = true },
                            onClose = { closingWorkspace = true },
                            modifier = content
                        )
                        surface == null -> Box(content.fillMaxWidth(), Alignment.Center) {
                            Text("No terminals in this workspace.", color = MaterialTheme.colorScheme.onSurfaceVariant)
                        }
                        shownTab == WorkspaceDetailTab.CHANGES -> DiffContent(
                            store = store,
                            workspaceID = workspace.id,
                            surfaceID = surface.id,
                            actionsEnabled = uiState.canDiffActions,
                            snackbar = snackbar,
                            modifier = content
                        )
                        else -> WorkspaceTerminalPane(
                            store = store,
                            workspaceID = workspace.id,
                            surface = surface,
                            supportsLiveTerminal = uiState.supportsLiveTerminal,
                            canControl = canControl,
                            runner = runner,
                            modifier = content
                        )
                    }
                }
            }
        }
    }

    if (workspace != null && renaming) {
        RenameWorkspaceDialog(
            currentTitle = workspace.title,
            onRename = { title ->
                renaming = false
                runner.run("rename-${workspace.id}") { store.renameWorkspace(workspace.id, title) }
            },
            onDismiss = { renaming = false }
        )
    }
    if (workspace != null && closingWorkspace) {
        CloseWorkspaceDialog(
            workspaceTitle = workspace.title,
            onConfirm = {
                closingWorkspace = false
                runner.run(
                    "close-${workspace.id}",
                    onResult = { if (it !is WorkspaceResponse.Failure) onBack() }
                ) { store.closeWorkspace(workspace.id) }
            },
            onDismiss = { closingWorkspace = false }
        )
    }
    closingPane?.let { pane ->
        val id = workspace?.id
        ConfirmDestructiveDialog(
            title = "Close “${pane.displayLabel}”?",
            detail = "This closes the terminal on your computer. Anything running in it stops.",
            confirmLabel = "Close Pane",
            onConfirm = {
                closingPane = null
                if (id != null) runner.run("pane-close-${pane.id}") { store.closePane(id, pane.id) }
            },
            onDismiss = { closingPane = null }
        )
    }
}

@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun SurfaceStrip(
    workspace: RemoteWorkspace,
    selectedID: String?,
    canManagePanes: Boolean,
    addBusy: Boolean,
    onSelect: (RemoteSurface) -> Unit,
    onClose: (RemoteSurface) -> Unit,
    onAdd: () -> Unit
) {
    LazyRow(
        contentPadding = PaddingValues(horizontal = 16.dp),
        horizontalArrangement = Arrangement.spacedBy(8.dp)
    ) {
        items(workspace.surfaces, key = { it.id }) { surface ->
            val selected = surface.id == selectedID
            Surface(
                shape = MaterialTheme.shapes.small,
                color = if (selected) MaterialTheme.colorScheme.secondaryContainer else MaterialTheme.colorScheme.surfaceVariant,
                contentColor = if (selected) MaterialTheme.colorScheme.onSecondaryContainer else MaterialTheme.colorScheme.onSurfaceVariant,
                modifier = Modifier
                    .minimumInteractiveComponentSize()
                    .combinedClickable(
                        role = Role.Tab,
                        onClickLabel = "Show",
                        onLongClickLabel = if (canManagePanes) "Close Pane" else null,
                        onLongClick = if (canManagePanes) ({ onClose(surface) }) else null,
                        onClick = { onSelect(surface) }
                    )
            ) {
                Row(
                    modifier = Modifier.padding(horizontal = 12.dp, vertical = 8.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(6.dp)
                ) {
                    StatusDot(surface.status.color())
                    Text(surface.displayLabel, style = MaterialTheme.typography.labelLarge, maxLines = 1)
                }
            }
        }
        if (canManagePanes) {
            item(key = "add-pane") {
                IconButton(onClick = onAdd, enabled = !addBusy) {
                    Icon(Icons.Default.Add, contentDescription = "New Pane")
                }
            }
        }
    }
}
