package com.darkroom.programa.ui

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Button
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.ExposedDropdownMenuBox
import androidx.compose.material3.ExposedDropdownMenuDefaults
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.MenuAnchorType
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.SegmentedButton
import androidx.compose.material3.SegmentedButtonDefaults
import androidx.compose.material3.SingleChoiceSegmentedButtonRow
import androidx.compose.material3.SnackbarHost
import androidx.compose.material3.SnackbarHostState
import androidx.compose.material3.Text
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.Stable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import com.darkroom.programa.store.CompanionStore
import com.darkroom.programa.store.CompanionUiState
import com.darkroom.programa.wire.GlobalChatProvider
import com.darkroom.programa.wire.MobileChatWire
import com.darkroom.programa.wire.WorkspaceCreateMode
import com.darkroom.programa.wire.WorkspaceCreateSpec
import com.darkroom.programa.wire.WorkspaceResponse

enum class NewWorkspaceMode(val label: String) {
    AGENT("Agent"),
    TERMINAL("Terminal"),
    CLONE("Clone GitHub")
}

/** Trimmed, or null when blank: optional spec fields are omitted rather than sent empty. */
internal fun String.orNullIfBlank(): String? = trim().takeIf { it.isNotEmpty() }

/**
 * Starts a workspace on the computer: an agent or a terminal in a chosen folder (optionally in a new worktree),
 * or a fresh GitHub clone. Calls [onCreated] with the new workspace's ID so the caller can open it.
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun NewWorkspaceSheet(
    store: CompanionStore,
    uiState: CompanionUiState,
    onDismiss: () -> Unit,
    onCreated: (workspaceID: String) -> Unit
) {
    val sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)
    val snackbar = remember { SnackbarHostState() }
    val runner = rememberWorkspaceActionRunner(snackbar)
    val modes = NewWorkspaceMode.entries.filter { it != NewWorkspaceMode.CLONE || uiState.canCloneGitHub }
    var mode by rememberSaveable { mutableStateOf(NewWorkspaceMode.AGENT) }
    val agent = remember { AgentLaunchState() }
    var layout by rememberSaveable { mutableStateOf<String?>(null) }
    var title by rememberSaveable { mutableStateOf("") }
    val layouts = uiState.workspaceSnapshot?.layouts.orEmpty()

    fun handle(response: WorkspaceResponse) {
        if (response is WorkspaceResponse.Created) onCreated(response.workspaceID)
    }

    ModalBottomSheet(onDismissRequest = onDismiss, sheetState = sheetState) {
        Box {
            Column(
                modifier = Modifier
                    .fillMaxWidth()
                    .verticalScroll(rememberScrollState())
                    .imePadding()
                    .navigationBarsPadding()
                    .padding(horizontal = 20.dp, vertical = 8.dp),
                verticalArrangement = Arrangement.spacedBy(14.dp)
            ) {
                Text("New Workspace", style = MaterialTheme.typography.titleLarge)
                SingleChoiceSegmentedButtonRow(modifier = Modifier.fillMaxWidth()) {
                    modes.forEachIndexed { index, option ->
                        SegmentedButton(
                            selected = mode == option,
                            onClick = { mode = option },
                            shape = SegmentedButtonDefaults.itemShape(index, modes.size)
                        ) { Text(option.label, maxLines = 1) }
                    }
                }

                val sharedFields: @Composable () -> Unit = {
                    if (layouts.isNotEmpty()) LayoutPicker(layouts = layouts, selected = layout, onSelect = { layout = it })
                    OutlinedTextField(
                        value = title,
                        onValueChange = { title = it },
                        label = { Text("Title (optional)") },
                        singleLine = true,
                        modifier = Modifier.fillMaxWidth()
                    )
                }
                if (mode == NewWorkspaceMode.CLONE) {
                    GitHubCloneForm(
                        store = store,
                        runner = runner,
                        agent = agent,
                        title = title,
                        layout = layout,
                        sharedFields = sharedFields,
                        onCreated = ::handle
                    )
                } else {
                    LocalWorkspaceForm(
                        store = store,
                        uiState = uiState,
                        runner = runner,
                        launchesAgent = mode == NewWorkspaceMode.AGENT,
                        agent = agent,
                        title = title,
                        layout = layout,
                        sharedFields = sharedFields,
                        onCreated = ::handle
                    )
                }
            }
            SnackbarHost(snackbar)
        }
    }
}

/** The agent-or-terminal choice shared by the local and clone forms, kept across mode switches. */
@Stable
class AgentLaunchState {
    var launchesAgent by mutableStateOf(true)
    var provider by mutableStateOf(GlobalChatProvider.CLAUDE)
    var prompt by mutableStateOf("")
    var command by mutableStateOf("")
}

@Composable
private fun LocalWorkspaceForm(
    store: CompanionStore,
    uiState: CompanionUiState,
    runner: WorkspaceActionRunner,
    launchesAgent: Boolean,
    agent: AgentLaunchState,
    title: String,
    layout: String?,
    sharedFields: @Composable () -> Unit,
    onCreated: (WorkspaceResponse) -> Unit
) {
    var choice by remember { mutableStateOf<RepositoryChoice?>(null) }
    var worktree by rememberSaveable { mutableStateOf(true) }
    var branch by rememberSaveable { mutableStateOf("") }
    var baseBranch by rememberSaveable { mutableStateOf("") }

    RepositoryPicker(store = store, uiState = uiState, selected = choice, onSelect = { choice = it })

    SingleChoiceSegmentedButtonRow(modifier = Modifier.fillMaxWidth()) {
        SegmentedButton(selected = worktree, onClick = { worktree = true }, shape = SegmentedButtonDefaults.itemShape(0, 2)) {
            Text("New Worktree")
        }
        SegmentedButton(selected = !worktree, onClick = { worktree = false }, shape = SegmentedButtonDefaults.itemShape(1, 2)) {
            Text("Existing Folder")
        }
    }
    if (worktree) {
        OutlinedTextField(
            value = branch,
            onValueChange = { branch = it },
            label = { Text("Branch (optional)") },
            singleLine = true,
            modifier = Modifier.fillMaxWidth()
        )
        OutlinedTextField(
            value = baseBranch,
            onValueChange = { baseBranch = it },
            label = { Text("Base branch (optional)") },
            placeholder = { choice?.defaultBranch?.let { Text(it) } },
            singleLine = true,
            modifier = Modifier.fillMaxWidth()
        )
    }

    AgentLaunchFields(agent = agent, launchesAgent = launchesAgent)
    sharedFields()

    val target = choice?.target
    val ready = target != null && (!launchesAgent || agent.prompt.isNotBlank())
    Button(
        onClick = {
            if (target == null) return@Button
            val spec = WorkspaceCreateSpec(
                id = MobileChatWire.newUuid(),
                mode = WorkspaceCreateMode.of(agent = launchesAgent, worktree = worktree),
                target = target,
                title = title.orNullIfBlank(),
                branch = if (worktree) branch.orNullIfBlank() else null,
                baseBranch = if (worktree) baseBranch.orNullIfBlank() else null,
                layout = layout,
                command = if (launchesAgent) null else agent.command.orNullIfBlank(),
                provider = if (launchesAgent) agent.provider else null,
                prompt = if (launchesAgent) agent.prompt.orNullIfBlank() else null
            )
            runner.run("create", onResult = onCreated) { store.createWorkspace(spec) }
        },
        enabled = ready && !runner.isBusy("create"),
        modifier = Modifier.fillMaxWidth()
    ) { Text(if (runner.isBusy("create")) "Starting…" else if (launchesAgent) "Start Agent" else "Open Terminal") }
}

/** Agent provider and prompt, or the terminal's initial command. */
@Composable
internal fun AgentLaunchFields(agent: AgentLaunchState, launchesAgent: Boolean) {
    if (launchesAgent) {
        val providers = GlobalChatProvider.entries
        SingleChoiceSegmentedButtonRow(modifier = Modifier.fillMaxWidth()) {
            providers.forEachIndexed { index, provider ->
                SegmentedButton(
                    selected = agent.provider == provider,
                    onClick = { agent.provider = provider },
                    shape = SegmentedButtonDefaults.itemShape(index, providers.size)
                ) { Text(provider.title) }
            }
        }
        OutlinedTextField(
            value = agent.prompt,
            onValueChange = { agent.prompt = it },
            label = { Text("What should the agent do?") },
            minLines = 3,
            maxLines = 8,
            modifier = Modifier.fillMaxWidth()
        )
    } else {
        OutlinedTextField(
            value = agent.command,
            onValueChange = { agent.command = it },
            label = { Text("Initial command (optional)") },
            singleLine = true,
            modifier = Modifier.fillMaxWidth()
        )
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun LayoutPicker(layouts: List<String>, selected: String?, onSelect: (String?) -> Unit) {
    var expanded by remember { mutableStateOf(false) }
    ExposedDropdownMenuBox(expanded = expanded, onExpandedChange = { expanded = it }) {
        OutlinedTextField(
            value = selected ?: "Default",
            onValueChange = {},
            readOnly = true,
            label = { Text("Layout") },
            trailingIcon = { ExposedDropdownMenuDefaults.TrailingIcon(expanded = expanded) },
            modifier = Modifier
                .fillMaxWidth()
                .menuAnchor(MenuAnchorType.PrimaryNotEditable)
        )
        ExposedDropdownMenu(expanded = expanded, onDismissRequest = { expanded = false }) {
            DropdownMenuItem(text = { Text("Default") }, onClick = {
                expanded = false
                onSelect(null)
            })
            layouts.forEach { name ->
                DropdownMenuItem(text = { Text(name) }, onClick = {
                    expanded = false
                    onSelect(name)
                })
            }
        }
    }
}
