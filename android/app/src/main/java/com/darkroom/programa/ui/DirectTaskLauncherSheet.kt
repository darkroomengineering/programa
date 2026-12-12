package com.darkroom.programa.ui

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.material3.Button
import androidx.compose.material3.CircularProgressIndicator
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
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import com.darkroom.programa.store.CompanionStore
import com.darkroom.programa.store.CompanionUiState
import com.darkroom.programa.wire.GlobalChatIssue
import com.darkroom.programa.wire.GlobalChatProvider
import com.darkroom.programa.wire.GlobalChatResponse
import kotlinx.coroutines.launch

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun DirectTaskLauncherSheet(
    store: CompanionStore,
    uiState: CompanionUiState,
    onDismiss: () -> Unit
) {
    val sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)
    val scope = rememberCoroutineScope()

    var selectedRepoId by remember(uiState.repositories) {
        mutableStateOf(uiState.repositories.firstOrNull()?.id)
    }
    var repoMenuExpanded by remember { mutableStateOf(false) }
    var provider by remember(uiState.globalSnapshot?.provider) {
        mutableStateOf(uiState.globalSnapshot?.provider ?: GlobalChatProvider.CLAUDE)
    }
    var title by remember { mutableStateOf("") }
    var prompt by remember { mutableStateOf("") }
    var isLaunching by remember { mutableStateOf(false) }
    var errorMessage by remember { mutableStateOf<String?>(null) }

    val selectedRepoName = uiState.repositories.firstOrNull { it.id == selectedRepoId }?.name ?: ""
    val canLaunch = uiState.canLaunchTask && !isLaunching && selectedRepoId != null && prompt.trim().isNotEmpty()

    ModalBottomSheet(
        onDismissRequest = { if (!isLaunching) onDismiss() },
        sheetState = sheetState
    ) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .padding(horizontal = 20.dp)
                .padding(bottom = 28.dp),
            verticalArrangement = Arrangement.spacedBy(14.dp)
        ) {
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.SpaceBetween
            ) {
                TextButton(onClick = onDismiss, enabled = !isLaunching) {
                    Text("Cancel")
                }
                Text("New Task", style = MaterialTheme.typography.titleMedium)
                Button(
                    onClick = {
                        val repoId = selectedRepoId ?: return@Button
                        isLaunching = true
                        errorMessage = null
                        scope.launch {
                            val response = store.launchTask(
                                repositoryID = repoId,
                                title = title,
                                prompt = prompt,
                                provider = provider
                            )
                            isLaunching = false
                            when (response) {
                                is GlobalChatResponse.Snapshot -> onDismiss()
                                is GlobalChatResponse.Failure -> {
                                    errorMessage = when (response.issue) {
                                        GlobalChatIssue.DISABLED ->
                                            "On your computer, check Share Task Repositories and Allow Typing in Terminals under Mobile Access."
                                        GlobalChatIssue.INVALID ->
                                            "Select a valid repository and enter a task prompt."
                                        GlobalChatIssue.BUSY ->
                                            "Your Mac is busy. Try again in a moment."
                                        else ->
                                            "Could not launch the task on your Mac."
                                    }
                                }
                                else -> onDismiss()
                            }
                        }
                    },
                    enabled = canLaunch
                ) {
                    if (isLaunching) {
                        CircularProgressIndicator(
                            modifier = Modifier.size(16.dp),
                            strokeWidth = 2.dp
                        )
                        Spacer(Modifier.width(6.dp))
                    }
                    Text("Launch")
                }
            }

            ExposedDropdownMenuBox(
                expanded = repoMenuExpanded,
                onExpandedChange = { repoMenuExpanded = it }
            ) {
                OutlinedTextField(
                    value = selectedRepoName,
                    onValueChange = {},
                    readOnly = true,
                    label = { Text("Repository") },
                    trailingIcon = {
                        ExposedDropdownMenuDefaults.TrailingIcon(expanded = repoMenuExpanded)
                    },
                    modifier = Modifier
                        .menuAnchor(MenuAnchorType.PrimaryNotEditable)
                        .fillMaxWidth()
                )
                ExposedDropdownMenu(
                    expanded = repoMenuExpanded,
                    onDismissRequest = { repoMenuExpanded = false }
                ) {
                    uiState.repositories.forEach { repo ->
                        DropdownMenuItem(
                            text = { Text(repo.name) },
                            onClick = {
                                selectedRepoId = repo.id
                                repoMenuExpanded = false
                            }
                        )
                    }
                }
            }

            val providers = listOf(GlobalChatProvider.CLAUDE, GlobalChatProvider.CODEX)
            SingleChoiceSegmentedButtonRow(modifier = Modifier.fillMaxWidth()) {
                providers.forEachIndexed { index, item ->
                    SegmentedButton(
                        selected = provider == item,
                        onClick = { provider = item },
                        shape = SegmentedButtonDefaults.itemShape(index = index, count = providers.size)
                    ) {
                        Text(item.title)
                    }
                }
            }

            OutlinedTextField(
                value = title,
                onValueChange = { title = it },
                label = { Text("Short title (optional)") },
                singleLine = true,
                enabled = !isLaunching,
                modifier = Modifier.fillMaxWidth()
            )

            OutlinedTextField(
                value = prompt,
                onValueChange = { prompt = it },
                label = { Text("What should the agent work on?") },
                minLines = 4,
                maxLines = 8,
                enabled = !isLaunching,
                modifier = Modifier.fillMaxWidth()
            )

            if (errorMessage != null) {
                Text(
                    text = errorMessage!!,
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.error
                )
            }

            Spacer(Modifier.height(4.dp))
        }
    }
}
