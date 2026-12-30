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
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Delete
import androidx.compose.material.icons.filled.MoreVert
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.SnackbarHostState
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import com.darkroom.programa.R
import com.darkroom.programa.store.CompanionStore
import com.darkroom.programa.ui.theme.ProgramaColors
import com.darkroom.programa.wire.GlobalChatDiff
import com.darkroom.programa.wire.WorkspaceIssue
import com.darkroom.programa.wire.WorkspaceRequest
import com.darkroom.programa.wire.WorkspaceResponse
import kotlinx.coroutines.launch

private sealed interface DiffAction {
    data object Sending : DiffAction
    data class Comment(val worktree: String?, val path: String, val line: Int) : DiffAction
    data class Revert(val worktree: String?, val path: String, val revision: String) : DiffAction
}

/** What the Changes tab shows; one state so a stale diff never sits beside a failure. */
private sealed interface DiffLoad {
    data object Loading : DiffLoad
    data class Loaded(val diff: GlobalChatDiff, val action: DiffAction? = null) : DiffLoad
    data class Failed(val issue: WorkspaceIssue) : DiffLoad
}

/**
 * The Changes tab of a workspace: the surface's uncommitted diff, with line comments, Send to Agent, Ask to Fix
 * and Revert when [actionsEnabled].
 */
@Composable
fun DiffContent(
    store: CompanionStore,
    workspaceID: String,
    surfaceID: String,
    actionsEnabled: Boolean,
    snackbar: SnackbarHostState,
    modifier: Modifier = Modifier
) {
    val scope = key(workspaceID, surfaceID) { rememberCoroutineScope() }
    var load by remember(workspaceID, surfaceID) { mutableStateOf<DiffLoad>(DiffLoad.Loading) }
    val drafts = remember(workspaceID, surfaceID) { mutableStateMapOf<DiffAction.Comment, String>() }

    suspend fun reload() {
        load = DiffLoad.Loading
        // An older host cannot identify the worktree a saved draft belongs to after a reload.
        drafts.keys.filter { it.worktree == null }.forEach { drafts.remove(it) }
        load = when (val response = store.workspace(WorkspaceRequest.Diff(workspaceID, surfaceID))) {
            is WorkspaceResponse.Diff -> DiffLoad.Loaded(response.diff)
            is WorkspaceResponse.Failure -> DiffLoad.Failed(response.issue)
            else -> DiffLoad.Failed(WorkspaceIssue.UNAVAILABLE)
        }
    }

    LaunchedEffect(workspaceID, surfaceID) { reload() }

    fun DiffLoad.Loaded.runAction(request: WorkspaceRequest, sentNotice: String? = null) {
        if (load !== this || action == DiffAction.Sending || !actionsEnabled) return
        val source = this
        load = copy(action = DiffAction.Sending)
        scope.launch {
            val result = store.workspace(request)
            if (result is WorkspaceResponse.Failure) {
                if (result.issue == WorkspaceIssue.STALE) {
                    load = DiffLoad.Failed(result.issue)
                    return@launch
                }
                load = source.copy(action = null)
                snackbar.showSnackbar(diffActionErrorLabel(result.issue))
                return@launch
            }
            (source.action as? DiffAction.Comment)?.let { drafts.remove(it) }
            if (result is WorkspaceResponse.Diff) load = DiffLoad.Loaded(result.diff) else reload()
            if (sentNotice != null) snackbar.showSnackbar(sentNotice)
        }
    }

    val shown = load as? DiffLoad.Loaded
    val pendingComments = shown?.diff?.comments.orEmpty()

    Column(modifier = modifier.fillMaxSize()) {
        Box(
            modifier = Modifier
                .weight(1f)
                .fillMaxWidth()
        ) {
            when (val current = load) {
                DiffLoad.Loading -> CircularProgressIndicator(modifier = Modifier.align(Alignment.Center))
                is DiffLoad.Failed -> if (current.issue == WorkspaceIssue.STALE) {
                    Column(
                        modifier = Modifier.align(Alignment.Center).padding(24.dp),
                        horizontalAlignment = Alignment.CenterHorizontally,
                        verticalArrangement = Arrangement.spacedBy(12.dp)
                    ) {
                        Text(stringResource(R.string.review_diff_changed))
                        Button(onClick = { scope.launch { reload() } }) {
                            Text(stringResource(R.string.review_reload))
                        }
                    }
                } else {
                    CenteredNote(current.issue.label)
                }
                is DiffLoad.Loaded -> {
                    val d = current.diff
                    when {
                        d.note != null -> CenteredNote(
                            if (d.note == GlobalChatDiff.Note.NOT_REPOSITORY) {
                                "This terminal isn't in a git repository."
                            } else {
                                "Programa couldn't read the changes. Try again."
                            }
                        )
                        d.files.isEmpty() && d.comments.isNullOrEmpty() -> CenteredNote("No uncommitted changes.")
                        else -> DiffList(
                            diff = d,
                            actionsEnabled = actionsEnabled && current.action != DiffAction.Sending,
                            deleteEnabled = actionsEnabled && current.action != DiffAction.Sending,
                            onTapLine = { path, line ->
                                load = current.copy(action = DiffAction.Comment(d.worktree, path, line))
                            },
                            onAskToFix = { path ->
                                current.runAction(
                                    WorkspaceRequest.AskToFix(workspaceID, surfaceID, path, d.worktree),
                                    sentNotice = "Sent to the agent."
                                )
                            },
                            onRevert = { path, revision ->
                                load = current.copy(action = DiffAction.Revert(d.worktree, path, revision))
                            },
                            onDeleteComment = { commentID ->
                                current.runAction(WorkspaceRequest.ReviewRemoveComment(workspaceID, surfaceID, commentID, d.worktree))
                            }
                        )
                    }
                }
            }
        }
        if (actionsEnabled && shown != null && pendingComments.isNotEmpty()) {
            Surface(tonalElevation = 3.dp) {
                Button(
                    onClick = {
                        shown.runAction(
                            WorkspaceRequest.ReviewSend(workspaceID, surfaceID, shown.diff.worktree),
                            sentNotice = "Sent to the agent."
                        )
                    },
                    enabled = shown.action == null,
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(16.dp)
                ) {
                    Text(
                        if (pendingComments.size == 1) {
                            "Send 1 comment to the agent"
                        } else {
                            "Send ${pendingComments.size} comments to the agent"
                        }
                    )
                }
            }
        }
    }

    if (shown == null) return
    (shown.action as? DiffAction.Comment)?.let { anchor ->
        val commentDraft = drafts[anchor].orEmpty()
        AlertDialog(
            onDismissRequest = { load = shown.copy(action = null) },
            title = { Text("${anchor.path}:${anchor.line}") },
            text = {
                OutlinedTextField(
                    value = commentDraft,
                    onValueChange = { drafts[anchor] = it },
                    label = { Text("What should change here?") },
                    minLines = 3,
                    maxLines = 6,
                    modifier = Modifier.fillMaxWidth()
                )
            },
            confirmButton = {
                Button(
                    onClick = {
                        val text = commentDraft.trim()
                        shown.runAction(
                            WorkspaceRequest.ReviewComment(
                                workspaceID, surfaceID, anchor.path, anchor.line, anchor.line, text, anchor.worktree
                            )
                        )
                    },
                    enabled = actionsEnabled && commentDraft.isNotBlank()
                ) { Text("Add") }
            },
            dismissButton = { TextButton(onClick = { load = shown.copy(action = null) }) { Text("Cancel") } }
        )
    }

    (shown.action as? DiffAction.Revert)?.let { target ->
        ConfirmDestructiveDialog(
            title = "Revert this file?",
            detail = "This discards your changes to ${target.path} and restores the last commit. It can't be undone.",
            confirmLabel = "Revert",
            onConfirm = {
                shown.runAction(
                    WorkspaceRequest.RevertFile(workspaceID, surfaceID, target.path, target.revision, target.worktree)
                )
            },
            onDismiss = { load = shown.copy(action = null) }
        )
    }
}

@Composable
private fun CenteredNote(text: String) {
    Box(modifier = Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
        Text(
            text = text,
            style = MaterialTheme.typography.bodyMedium,
            color = MaterialTheme.colorScheme.onSurfaceVariant,
            modifier = Modifier.padding(24.dp)
        )
    }
}

@Composable
private fun DiffList(
    diff: GlobalChatDiff,
    actionsEnabled: Boolean,
    deleteEnabled: Boolean,
    onTapLine: (path: String, line: Int) -> Unit,
    onAskToFix: (path: String) -> Unit,
    onRevert: (path: String, revision: String) -> Unit,
    onDeleteComment: (commentID: String) -> Unit
) {
    val comments = diff.comments.orEmpty()
    val shownPaths = remember(diff.files) { diff.files.map { it.path }.toSet() }
    val otherComments = remember(comments, shownPaths) { comments.filterNot { it.filePath in shownPaths } }
    LazyColumn(modifier = Modifier.fillMaxSize(), contentPadding = PaddingValues(vertical = 8.dp)) {
        items(diff.files, key = { it.path }) { file ->
            DiffFileSection(
                file = file,
                comments = comments.filter { it.filePath == file.path },
                actionsEnabled = actionsEnabled,
                onTapLine = { line -> onTapLine(file.path, line) },
                onAskToFix = { onAskToFix(file.path) },
                onRevert = { revision -> onRevert(file.path, revision) },
                onDeleteComment = onDeleteComment
            )
            HorizontalDivider()
        }
        if (otherComments.isNotEmpty()) {
            item(key = "other-comments-header") {
                Text(
                    text = "Comments on other files",
                    style = MaterialTheme.typography.labelLarge,
                    modifier = Modifier.padding(horizontal = 16.dp, vertical = 10.dp)
                )
            }
            items(otherComments, key = { it.id }) { comment ->
                CommentRow(
                    comment = comment,
                    showsPath = true,
                    enabled = deleteEnabled,
                    onDelete = { onDeleteComment(comment.id) }
                )
            }
        }
        if (diff.omittedFiles > 0) {
            item(key = "omitted-files") {
                Text(
                    text = "${diff.omittedFiles} more changed files not shown. Open the Review panel on your computer to see them.",
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                    modifier = Modifier.padding(16.dp)
                )
            }
        }
    }
}

@Composable
private fun DiffFileSection(
    file: GlobalChatDiff.File,
    comments: List<GlobalChatDiff.Comment>,
    actionsEnabled: Boolean,
    onTapLine: (Int) -> Unit,
    onAskToFix: () -> Unit,
    onRevert: (String) -> Unit,
    onDeleteComment: (String) -> Unit
) {
    var menuExpanded by remember { mutableStateOf(false) }

    Column(
        modifier = Modifier
            .fillMaxWidth()
            .padding(vertical = 10.dp),
        verticalArrangement = Arrangement.spacedBy(6.dp)
    ) {
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .padding(horizontal = 16.dp),
            verticalAlignment = Alignment.Top
        ) {
            Column(modifier = Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                Text(
                    text = file.path,
                    fontFamily = FontFamily.Monospace,
                    fontWeight = FontWeight.SemiBold,
                    style = MaterialTheme.typography.bodyMedium
                )
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    if (file.oldPath != null && file.oldPath != file.path) {
                        Text(
                            text = "Renamed from ${file.oldPath}",
                            style = MaterialTheme.typography.labelSmall,
                            color = MaterialTheme.colorScheme.onSurfaceVariant
                        )
                    }
                    if (file.additions > 0) {
                        Text(
                            text = "+${file.additions}",
                            style = MaterialTheme.typography.labelSmall,
                            color = ProgramaColors.DiffAdd
                        )
                    }
                    if (file.deletions > 0) {
                        Text(
                            text = "-${file.deletions}",
                            style = MaterialTheme.typography.labelSmall,
                            color = ProgramaColors.DiffRemove
                        )
                    }
                }
            }

            if (actionsEnabled && file.skip != GlobalChatDiff.Skip.UNTRACKED) {
                Box {
                    IconButton(onClick = { menuExpanded = true }) {
                        Icon(Icons.Default.MoreVert, contentDescription = "File Actions")
                    }
                    DropdownMenu(expanded = menuExpanded, onDismissRequest = { menuExpanded = false }) {
                        DropdownMenuItem(
                            text = { Text("Ask the Agent to Fix") },
                            onClick = {
                                menuExpanded = false
                                onAskToFix()
                            }
                        )
                        val rev = file.revision
                        if (rev != null && (file.status == GlobalChatDiff.Status.MODIFIED ||
                                file.status == GlobalChatDiff.Status.DELETED)
                        ) {
                            DropdownMenuItem(
                                text = { Text("Revert This File", color = MaterialTheme.colorScheme.error) },
                                onClick = {
                                    menuExpanded = false
                                    onRevert(rev)
                                }
                            )
                        }
                    }
                }
            }
        }

        file.hunks.forEach { hunk ->
            Text(
                text = hunk.header,
                fontFamily = FontFamily.Monospace,
                style = MaterialTheme.typography.labelSmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
                modifier = Modifier.padding(horizontal = 16.dp)
            )
            val lineNumbers = remember(hunk) { hunk.newLineNumbers() }
            Column(
                modifier = Modifier
                    .fillMaxWidth()
                    .horizontalScroll(rememberScrollState())
            ) {
                hunk.lines.forEachIndexed { idx, line ->
                    val tint = when {
                        line.startsWith("+") -> ProgramaColors.DiffAdd.copy(alpha = 0.18f)
                        line.startsWith("-") -> ProgramaColors.DiffRemove.copy(alpha = 0.18f)
                        else -> Color.Transparent
                    }
                    val rowModifier = Modifier
                        .fillMaxWidth()
                        .background(tint)
                        .let { base ->
                            if (actionsEnabled && idx < lineNumbers.size) {
                                base.clickable { onTapLine(lineNumbers[idx]) }
                            } else {
                                base
                            }
                        }
                        .padding(horizontal = 16.dp, vertical = 1.dp)

                    Text(
                        text = line.ifEmpty { " " },
                        fontFamily = FontFamily.Monospace,
                        style = MaterialTheme.typography.bodySmall,
                        softWrap = false,
                        modifier = rowModifier
                    )
                }
            }
        }

        file.skip?.let { skip ->
            Text(
                text = skipLabel(skip),
                style = MaterialTheme.typography.bodySmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
                modifier = Modifier.padding(horizontal = 16.dp)
            )
        }

        comments.forEach { comment ->
            CommentRow(
                comment = comment,
                showsPath = false,
                enabled = actionsEnabled,
                onDelete = { onDeleteComment(comment.id) }
            )
        }
    }
}

@Composable
private fun CommentRow(
    comment: GlobalChatDiff.Comment,
    showsPath: Boolean,
    enabled: Boolean,
    onDelete: () -> Unit
) {
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .padding(horizontal = 16.dp, vertical = 4.dp),
        verticalAlignment = Alignment.Top
    ) {
        Column(modifier = Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
            Text(
                text = if (showsPath) "${comment.filePath}:${comment.startLine}" else "Line ${comment.startLine}",
                style = MaterialTheme.typography.labelSmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant
            )
            Text(text = comment.text, style = MaterialTheme.typography.bodyMedium)
            if (comment.isStale) {
                Text(
                    text = "The code around this line changed.",
                    style = MaterialTheme.typography.labelSmall,
                    color = ProgramaColors.StatusNeedsYou
                )
            }
        }
        Spacer(Modifier.width(8.dp))
        if (enabled) {
            IconButton(onClick = onDelete) {
                Icon(Icons.Default.Delete, contentDescription = "Delete Comment", tint = MaterialTheme.colorScheme.error)
            }
        }
    }
}

private fun skipLabel(skip: GlobalChatDiff.Skip): String = when (skip) {
    GlobalChatDiff.Skip.BINARY -> "Binary file. Its contents aren't shown."
    GlobalChatDiff.Skip.TOO_LARGE -> "This file is too large to show here."
    GlobalChatDiff.Skip.UNTRACKED -> "New file, not tracked by git yet. Its contents aren't shown."
    GlobalChatDiff.Skip.TRUNCATED -> "The rest of this file's changes are cut off to keep this short."
}

private fun diffActionErrorLabel(issue: WorkspaceIssue): String = when (issue) {
    WorkspaceIssue.BUSY ->
        "The agent can't take this right now. It may be waiting on an approval, or you may have unsent text in the terminal."
    else -> issue.label
}
