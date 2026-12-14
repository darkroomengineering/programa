package com.darkroom.programa.ui

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.CheckCircle
import androidx.compose.material.icons.filled.Folder
import androidx.compose.material.icons.filled.Search
import androidx.compose.material3.Button
import androidx.compose.material3.Card
import androidx.compose.material3.CardDefaults
import androidx.compose.material3.Icon
import androidx.compose.material3.ListItem
import androidx.compose.material3.ListItemDefaults
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.SegmentedButton
import androidx.compose.material3.SegmentedButtonDefaults
import androidx.compose.material3.SingleChoiceSegmentedButtonRow
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.input.KeyboardCapitalization
import androidx.compose.ui.unit.dp
import com.darkroom.programa.store.CompanionStore
import com.darkroom.programa.store.CompanionUiState
import com.darkroom.programa.ui.theme.ProgramaColors
import com.darkroom.programa.wire.GitHubRepoPreview
import com.darkroom.programa.wire.GlobalChatTaskProposal
import com.darkroom.programa.wire.MobileChatWire
import com.darkroom.programa.wire.RemoteRepository
import com.darkroom.programa.wire.WorkspaceCloneSpec
import com.darkroom.programa.wire.WorkspaceCreateMode
import com.darkroom.programa.wire.WorkspaceCreateSpec
import com.darkroom.programa.wire.WorkspaceResponse
import com.darkroom.programa.wire.WorkspaceTarget
import kotlinx.coroutines.delay

/** One place a new workspace can start in. */
data class RepositoryChoice(
    val key: String,
    val title: String,
    val subtitle: String,
    val target: WorkspaceTarget,
    val defaultBranch: String? = null
)

private const val SEARCH_DEBOUNCE_MS = 300L
private const val MAX_ROWS_PER_GROUP = 8

private fun RemoteRepository.asChoice() =
    RepositoryChoice("repo-$id", name, displayPath, WorkspaceTarget.Repository(id), defaultBranch)

/**
 * Picks the folder for a new workspace from the repositories open workspaces use, the host's configured
 * folders, and a live search of the computer.
 */
@Composable
fun RepositoryPicker(
    store: CompanionStore,
    uiState: CompanionUiState,
    selected: RepositoryChoice?,
    onSelect: (RepositoryChoice) -> Unit
) {
    var query by rememberSaveable { mutableStateOf("") }
    var results by remember { mutableStateOf<List<RepositoryChoice>>(emptyList()) }
    var browsing by rememberSaveable { mutableStateOf(selected == null) }
    val snapshot = uiState.workspaceSnapshot

    val openWorkspaces = remember(snapshot?.workspaces) {
        snapshot?.workspaces.orEmpty()
            .filter { (it.repoRoot ?: it.directory) != null }
            .distinctBy { it.repoRoot ?: it.directory }
            .map { RepositoryChoice("ws-${it.id}", it.locationLabel ?: it.title, it.repoRoot ?: it.directory.orEmpty(), WorkspaceTarget.WorkspaceRepo(it.id)) }
    }
    val configured = remember(snapshot?.repositories) {
        snapshot?.repositories.orEmpty().filter { it.source != RemoteRepository.Source.OPEN_WORKSPACE }.map { it.asChoice() }
    }

    LaunchedEffect(query) {
        val trimmed = query.trim()
        if (trimmed.isEmpty()) {
            results = emptyList()
            return@LaunchedEffect
        }
        delay(SEARCH_DEBOUNCE_MS)
        val response = store.searchRepositories(trimmed)
        if (response is WorkspaceResponse.Repositories) results = response.repositories.map { it.asChoice() }
    }

    Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
        Text("Folder", style = MaterialTheme.typography.titleSmall)
        if (selected != null && !browsing) {
            ListItem(
                headlineContent = { Text(selected.title) },
                supportingContent = { Text(selected.subtitle, fontFamily = FontFamily.Monospace) },
                leadingContent = { Icon(Icons.Default.Folder, contentDescription = null) },
                trailingContent = { OutlinedButton(onClick = { browsing = true }) { Text("Change") } },
                colors = ListItemDefaults.colors(containerColor = MaterialTheme.colorScheme.surfaceVariant)
            )
            return@Column
        }
        OutlinedTextField(
            value = query,
            onValueChange = { query = it },
            singleLine = true,
            leadingIcon = { Icon(Icons.Default.Search, contentDescription = null) },
            placeholder = { Text("Search folders on your computer") },
            modifier = Modifier.fillMaxWidth()
        )
        val pick: (RepositoryChoice) -> Unit = {
            onSelect(it)
            browsing = false
        }
        if (query.isNotBlank()) {
            ChoiceGroup("Search Results", results, selected, pick)
            if (results.isEmpty()) Text("No matches yet.", style = MaterialTheme.typography.bodySmall)
        } else {
            ChoiceGroup("Open Workspaces", openWorkspaces, selected, pick)
            ChoiceGroup("Configured Folders", configured, selected, pick)
            if (openWorkspaces.isEmpty() && configured.isEmpty()) {
                Text("Search for a folder to start in.", style = MaterialTheme.typography.bodySmall)
            }
        }
    }
}

@Composable
private fun ChoiceGroup(
    title: String,
    choices: List<RepositoryChoice>,
    selected: RepositoryChoice?,
    onSelect: (RepositoryChoice) -> Unit
) {
    if (choices.isEmpty()) return
    Text(title, style = MaterialTheme.typography.labelMedium, color = MaterialTheme.colorScheme.primary)
    choices.take(MAX_ROWS_PER_GROUP).forEach { choice ->
        ListItem(
            headlineContent = { Text(choice.title) },
            supportingContent = { Text(choice.subtitle, fontFamily = FontFamily.Monospace, maxLines = 1) },
            trailingContent = if (choice.key == selected?.key) {
                { Icon(Icons.Default.CheckCircle, contentDescription = "Selected") }
            } else {
                null
            },
            modifier = Modifier.clickable { onSelect(choice) }
        )
    }
}

/**
 * Clone GitHub mode: preview `owner/name` first (visibility, fork, where it lands), then clone and open it, or
 * open the checkout the computer already has.
 */
@Composable
fun GitHubCloneForm(
    store: CompanionStore,
    runner: WorkspaceActionRunner,
    agent: AgentLaunchState,
    title: String,
    layout: String?,
    sharedFields: @Composable () -> Unit,
    onCreated: (WorkspaceResponse) -> Unit
) {
    var slug by rememberSaveable { mutableStateOf("") }
    var preview by remember { mutableStateOf<GitHubRepoPreview?>(null) }
    val previewMatches = preview?.slug.equals(slug.trim(), ignoreCase = true)

    Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
        OutlinedTextField(
            value = slug,
            onValueChange = {
                slug = it
                preview = null
            },
            singleLine = true,
            label = { Text("owner/name") },
            keyboardOptions = KeyboardOptions(autoCorrectEnabled = false, capitalization = KeyboardCapitalization.None),
            modifier = Modifier.weight(1f)
        )
        OutlinedButton(
            onClick = {
                runner.run("preview", onResult = { (it as? WorkspaceResponse.GithubPreview)?.let { r -> preview = r.preview } }) {
                    store.inspectGitHubRepo(slug.trim())
                }
            },
            enabled = slug.trim().contains('/') && !runner.isBusy("preview")
        ) { Text(if (runner.isBusy("preview")) "Checking…" else "Preview") }
    }

    val current = preview?.takeIf { previewMatches } ?: return
    PreviewCard(current)

    SingleChoiceSegmentedButtonRow(modifier = Modifier.fillMaxWidth()) {
        SegmentedButton(selected = agent.launchesAgent, onClick = { agent.launchesAgent = true }, shape = SegmentedButtonDefaults.itemShape(0, 2)) {
            Text("Agent")
        }
        SegmentedButton(selected = !agent.launchesAgent, onClick = { agent.launchesAgent = false }, shape = SegmentedButtonDefaults.itemShape(1, 2)) {
            Text("Terminal")
        }
    }
    AgentLaunchFields(agent = agent, launchesAgent = agent.launchesAgent)
    sharedFields()

    val launches = agent.launchesAgent
    val existing = current.existingPath
    Button(
        onClick = {
            val mode = WorkspaceCreateMode.of(agent = launches, worktree = false)
            val provider = if (launches) agent.provider else null
            val prompt = if (launches) agent.prompt.orNullIfBlank() else null
            val command = if (launches) null else agent.command.orNullIfBlank()
            runner.run("create", onResult = onCreated) {
                if (existing != null) {
                    store.createWorkspace(
                        WorkspaceCreateSpec(
                            MobileChatWire.newUuid(), mode, WorkspaceTarget.Path(existing),
                            title = title.orNullIfBlank(), layout = layout, command = command, provider = provider, prompt = prompt
                        )
                    )
                } else {
                    store.cloneAndCreate(
                        WorkspaceCloneSpec(
                            MobileChatWire.newUuid(), current.slug, current.cloneDestination, mode,
                            title = title.orNullIfBlank(), layout = layout, command = command, provider = provider, prompt = prompt
                        )
                    )
                }
            }
        },
        enabled = !runner.isBusy("create") && (!launches || agent.prompt.isNotBlank()),
        modifier = Modifier.fillMaxWidth()
    ) {
        Text(
            when {
                runner.isBusy("create") -> if (existing != null) "Opening…" else "Cloning…"
                existing != null -> "Open Existing Checkout"
                else -> "Clone & Open"
            }
        )
    }
}

@Composable
private fun PreviewCard(preview: GitHubRepoPreview) {
    Card(
        colors = CardDefaults.cardColors(containerColor = MaterialTheme.colorScheme.surfaceVariant),
        modifier = Modifier.fillMaxWidth()
    ) {
        Column(modifier = Modifier.padding(14.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                Text(preview.slug, style = MaterialTheme.typography.titleSmall, modifier = Modifier.weight(1f))
                val (label, color) = when (preview.visibility) {
                    GlobalChatTaskProposal.Visibility.PUBLIC -> "Public" to ProgramaColors.StatusPrReady
                    GlobalChatTaskProposal.Visibility.PRIVATE -> "Private" to MaterialTheme.colorScheme.tertiary
                    GlobalChatTaskProposal.Visibility.INTERNAL -> "Internal" to MaterialTheme.colorScheme.secondary
                }
                StatusPill(label = label, color = color)
            }
            if (preview.isFork) {
                Text(
                    "This is a fork. Changes and pull requests go to the fork, not the original.",
                    style = MaterialTheme.typography.bodySmall,
                    color = ProgramaColors.StatusNeedsYou
                )
            }
            val existing = preview.existingPath
            Text(
                if (existing != null) "Already on your computer at $existing" else "Clones to ${preview.cloneDestination}",
                style = MaterialTheme.typography.bodySmall,
                fontFamily = FontFamily.Monospace,
                color = MaterialTheme.colorScheme.onSurfaceVariant
            )
        }
    }
}
