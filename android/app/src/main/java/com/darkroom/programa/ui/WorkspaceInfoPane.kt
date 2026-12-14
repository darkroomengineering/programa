package com.darkroom.programa.ui

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.Card
import androidx.compose.material3.CardDefaults
import androidx.compose.material3.ListItem
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalUriHandler
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.unit.dp
import com.darkroom.programa.store.CompanionStore
import com.darkroom.programa.store.CompanionUiState
import com.darkroom.programa.wire.GlobalChatArtifactSummary
import com.darkroom.programa.wire.RemotePort
import com.darkroom.programa.wire.RemoteWorkspace

/**
 * The Info tab: where the workspace lives, its pull request, the ports its processes listen on, artifacts its
 * agents published, and the workspace-level actions.
 */
@Composable
fun WorkspaceInfoPane(
    store: CompanionStore,
    uiState: CompanionUiState,
    workspace: RemoteWorkspace,
    runner: WorkspaceActionRunner,
    onRename: () -> Unit,
    onClose: () -> Unit,
    modifier: Modifier = Modifier
) {
    val uriHandler = LocalUriHandler.current
    var stopping by remember { mutableStateOf<RemotePort?>(null) }
    val canControl = uiState.canControlWorkspaces
    val artifacts = uiState.workspaceSnapshot?.artifacts.orEmpty().filter { it.workspaceID == workspace.id }

    LazyColumn(
        modifier = modifier.fillMaxSize(),
        contentPadding = PaddingValues(16.dp),
        verticalArrangement = Arrangement.spacedBy(16.dp)
    ) {
        item(key = "location") {
            InfoSection("Location") {
                val path = workspace.directory ?: workspace.repoRoot
                if (path != null) {
                    SelectionContainer {
                        Text(path, fontFamily = FontFamily.Monospace, style = MaterialTheme.typography.bodySmall)
                    }
                }
                Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                    workspace.gitBranch?.let { StatusPill(label = it, color = MaterialTheme.colorScheme.secondary) }
                    if (workspace.isWorktree) StatusPill(label = "worktree", color = MaterialTheme.colorScheme.tertiary)
                }
                if (path == null && workspace.gitBranch == null) {
                    Text("No folder reported.", style = MaterialTheme.typography.bodySmall)
                }
            }
        }

        workspace.pullRequest?.let { pr ->
            item(key = "pr") {
                InfoSection("Pull Request") {
                    Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        Text("#${pr.number} ${pr.label}", style = MaterialTheme.typography.bodyMedium, modifier = Modifier.weight(1f))
                        StatusPill(label = pr.status.wireValue.replaceFirstChar { it.uppercase() }, color = pr.color())
                    }
                    Text(pr.checksLabel, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                    Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        val headSHA = pr.headSHA
                        if (pr.canShip && canControl && headSHA != null) {
                            Button(
                                onClick = { runner.run("ship-${workspace.id}") { store.shipPR(workspace.id, headSHA) } },
                                enabled = !runner.isBusy("ship-${workspace.id}")
                            ) { Text("Ship PR") }
                        }
                        pr.url?.let { url -> OutlinedButton(onClick = { uriHandler.openUri(url) }) { Text("Open") } }
                    }
                }
            }
        }

        item(key = "ports-header") {
            InfoSection("Listening Ports") {
                if (workspace.ports.isEmpty()) {
                    Text("Nothing is listening.", style = MaterialTheme.typography.bodySmall)
                }
            }
        }
        items(workspace.ports, key = { "port-${it.id}" }) { port ->
            ListItem(
                headlineContent = { Text(":${port.port}", fontFamily = FontFamily.Monospace) },
                supportingContent = { Text("${port.process} · pid ${port.pid}") },
                trailingContent = if (uiState.canManagePorts) {
                    {
                        TextButton(
                            onClick = { stopping = port },
                            enabled = !runner.isBusy("port-${port.id}")
                        ) { Text("Stop", color = MaterialTheme.colorScheme.error) }
                    }
                } else {
                    null
                }
            )
        }

        if (artifacts.isNotEmpty()) {
            item(key = "artifacts-header") { InfoSection("Artifacts") {} }
            items(artifacts, key = { "artifact-${it.slug}" }) { artifact -> ArtifactRow(artifact) }
        }

        if (canControl) {
            item(key = "actions") {
                Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    OutlinedButton(onClick = onRename, modifier = Modifier.fillMaxWidth()) { Text("Rename Workspace") }
                    Button(
                        onClick = onClose,
                        colors = ButtonDefaults.buttonColors(
                            containerColor = MaterialTheme.colorScheme.error,
                            contentColor = MaterialTheme.colorScheme.onError
                        ),
                        modifier = Modifier.fillMaxWidth()
                    ) { Text("Close Workspace") }
                }
            }
        } else {
            item(key = "read-only") { AccessNotice(title = READ_ONLY_TITLE, detail = READ_ONLY_DETAIL) }
        }
    }

    stopping?.let { port ->
        ConfirmDestructiveDialog(
            title = "Stop ${port.process} on :${port.port}?",
            detail = "This ends process ${port.pid} on your computer.",
            confirmLabel = "Stop",
            onConfirm = {
                stopping = null
                runner.run("port-${port.id}") { store.stopPort(workspace.id, port.pid) }
            },
            onDismiss = { stopping = null }
        )
    }
}

@Composable
private fun InfoSection(title: String, content: @Composable () -> Unit) {
    Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
        Text(title, style = MaterialTheme.typography.titleSmall, color = MaterialTheme.colorScheme.primary)
        content()
    }
}

@Composable
private fun ArtifactRow(artifact: GlobalChatArtifactSummary) {
    Card(
        colors = CardDefaults.cardColors(containerColor = MaterialTheme.colorScheme.surfaceVariant),
        modifier = Modifier.fillMaxWidth()
    ) {
        Column(modifier = Modifier.padding(12.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Text(artifact.title, style = MaterialTheme.typography.bodyMedium, modifier = Modifier.weight(1f))
                Text(
                    "v${artifact.latestVersion} · ${formatAppleRelativeDate(artifact.updatedAt)}",
                    style = MaterialTheme.typography.labelSmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant
                )
            }
            artifact.summary?.let {
                Text(it, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
            }
        }
    }
}
