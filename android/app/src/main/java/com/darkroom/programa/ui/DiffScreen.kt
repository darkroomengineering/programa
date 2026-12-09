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
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.filled.Delete
import androidx.compose.material.icons.filled.MoreVert
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Scaffold
import androidx.compose.material3.SnackbarHost
import androidx.compose.material3.SnackbarHostState
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBar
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
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.darkroom.programa.store.CompanionStore
import com.darkroom.programa.ui.theme.ProgramaColors
import com.darkroom.programa.wire.GlobalChatDiff
import com.darkroom.programa.wire.GlobalChatIssue
import com.darkroom.programa.wire.GlobalChatRequest
import com.darkroom.programa.wire.GlobalChatResponse
import kotlinx.coroutines.launch

private data class CommentAnchor(val path: String, val line: Int)
private data class RevertTarget(val path: String, val revision: String)

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun DiffScreen(
    store: CompanionStore,
    actionsEnabled: Boolean,
    workspaceID: String,
    surfaceID: String,
    onBack: () -> Unit
) {
    val scope = rememberCoroutineScope()
    val snackbarHostState = remember { SnackbarHostState() }

    var response by remember { mutableStateOf<GlobalChatResponse?>(null) }
    var working by remember { mutableStateOf(false) }
    var commentAnchor by remember { mutableStateOf<CommentAnchor?>(null) }
    var commentDraft by remember { mutableStateOf("") }
    var revertTarget by remember { mutableStateOf<RevertTarget?>(null) }

    LaunchedEffect(workspaceID, surfaceID) {
        response = store.global(GlobalChatRequest.Diff(workspaceID = workspaceID, surfaceID = surfaceID))
    }

    fun runAction(request: GlobalChatRequest, sentNotice: String? = null, onSuccess: (() -> Unit)? = null) {
        if (working) return
        working = true
        scope.launch {
            val result = store.global(request)
            working = false
            when (result) {
                is GlobalChatResponse.Diff -> {
                    response = result
                    onSuccess?.invoke()
                    if (sentNotice != null) {
                        snackbarHostState.showSnackbar(sentNotice)
                    }
                }
                is GlobalChatResponse.Failure -> {
                    snackbarHostState.showSnackbar(diffActionErrorLabel(result.issue))
                }
                else -> {
                    snackbarHostState.showSnackbar(diffActionErrorLabel(GlobalChatIssue.UNAVAILABLE))
                }
            }
        }
    }

    val diff = (response as? GlobalChatResponse.Diff)?.diff
    val pendingComments = diff?.comments.orEmpty()

    Scaffold(
        topBar = {
            TopAppBar(
                title = { Text("Changes") },
                navigationIcon = {
                    IconButton(onClick = onBack) {
                        Icon(Icons.AutoMirrored.Filled.ArrowBack, contentDescription = "Back")
                    }
                }
            )
        },
        snackbarHost = { SnackbarHost(snackbarHostState) },
        bottomBar = {
            if (actionsEnabled && pendingComments.isNotEmpty()) {
                Surface(tonalElevation = 3.dp) {
                    Button(
                        onClick = {
                            runAction(
                                GlobalChatRequest.ReviewSend(workspaceID = workspaceID, surfaceID = surfaceID),
                                sentNotice = "Sent to the agent."
                            )
                        },
                        enabled = !working,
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
    ) { padding ->
        Box(
            modifier = Modifier
                .fillMaxSize()
                .padding(padding)
        ) {
            when (val current = response) {
                null -> CircularProgressIndicator(modifier = Modifier.align(Alignment.Center))
                is GlobalChatResponse.Failure -> {
                    val label = if (current.issue == GlobalChatIssue.DISABLED) {
                        "Enable Global Chat access in Programa on your Mac."
                    } else {
                        "The changes are unavailable. Try again."
                    }
                    Text(
                        text = label,
                        style = MaterialTheme.typography.bodyMedium,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                        modifier = Modifier
                            .align(Alignment.Center)
                            .padding(24.dp)
                    )
                }
                is GlobalChatResponse.Diff -> {
                    val d = current.diff
                    when {
                        d.note != null -> {
                            val noteText = if (d.note == GlobalChatDiff.Note.NOT_REPOSITORY) {
                                "This terminal isn't in a git repository."
                            } else {
                                "Programa couldn't read the changes. Try again."
                            }
                            Text(
                                text = noteText,
                                style = MaterialTheme.typography.bodyMedium,
                                color = MaterialTheme.colorScheme.onSurfaceVariant,
                                modifier = Modifier
                                    .align(Alignment.Center)
                                    .padding(24.dp)
                            )
                        }
                        d.files.isEmpty() && d.comments.isNullOrEmpty() -> {
                            Text(
                                text = "No uncommitted changes.",
                                style = MaterialTheme.typography.bodyMedium,
                                color = MaterialTheme.colorScheme.onSurfaceVariant,
                                modifier = Modifier
                                    .align(Alignment.Center)
                                    .padding(24.dp)
                            )
                        }
                        else -> {
                            val shownPaths = remember(d.files) { d.files.map { it.path }.toSet() }
                            val otherComments = remember(d.comments, shownPaths) {
                                d.comments.orEmpty().filterNot { shownPaths.contains(it.filePath) }
                            }
                            LazyColumn(
                                modifier = Modifier.fillMaxSize(),
                                contentPadding = PaddingValues(vertical = 8.dp)
                            ) {
                                items(d.files, key = { it.path }) { file ->
                                    DiffFileSection(
                                        file = file,
                                        comments = d.comments.orEmpty().filter { it.filePath == file.path },
                                        actionsEnabled = actionsEnabled && !working,
                                        onTapLine = { line ->
                                            commentAnchor = CommentAnchor(path = file.path, line = line)
                                        },
                                        onAskToFix = {
                                            runAction(
                                                GlobalChatRequest.AskToFix(
                                                    workspaceID = workspaceID,
                                                    surfaceID = surfaceID,
                                                    filePath = file.path
                                                ),
                                                sentNotice = "Sent to the agent."
                                            )
                                        },
                                        onRevert = { revision ->
                                            revertTarget = RevertTarget(path = file.path, revision = revision)
                                        },
                                        onDeleteComment = { commentID ->
                                            runAction(
                                                GlobalChatRequest.ReviewRemoveComment(
                                                    workspaceID = workspaceID,
                                                    surfaceID = surfaceID,
                                                    commentID = commentID
                                                )
                                            )
                                        }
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
                                            enabled = !working,
                                            onDelete = {
                                                runAction(
                                                    GlobalChatRequest.ReviewRemoveComment(
                                                        workspaceID = workspaceID,
                                                        surfaceID = surfaceID,
                                                        commentID = comment.id
                                                    )
                                                )
                                            }
                                        )
                                    }
                                }

                                if (d.omittedFiles > 0) {
                                    item(key = "omitted-files") {
                                        Text(
                                            text = "${d.omittedFiles} more changed files not shown. Open the Review panel on your Mac to see them.",
                                            style = MaterialTheme.typography.bodySmall,
                                            color = MaterialTheme.colorScheme.onSurfaceVariant,
                                            modifier = Modifier.padding(16.dp)
                                        )
                                    }
                                }
                            }
                        }
                    }
                }
                else -> CircularProgressIndicator(modifier = Modifier.align(Alignment.Center))
            }
        }
    }

    val anchor = commentAnchor
    if (anchor != null) {
        AlertDialog(
            onDismissRequest = { commentAnchor = null },
            title = { Text("${anchor.path}:${anchor.line}") },
            text = {
                OutlinedTextField(
                    value = commentDraft,
                    onValueChange = { commentDraft = it },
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
                        commentAnchor = null
                        runAction(
                            GlobalChatRequest.ReviewComment(
                                workspaceID = workspaceID,
                                surfaceID = surfaceID,
                                filePath = anchor.path,
                                startLine = anchor.line,
                                endLine = anchor.line,
                                text = text
                            ),
                            onSuccess = { commentDraft = "" }
                        )
                    },
                    enabled = commentDraft.trim().isNotEmpty()
                ) {
                    Text("Add")
                }
            },
            dismissButton = {
                TextButton(onClick = { commentAnchor = null }) {
                    Text("Cancel")
                }
            }
        )
    }

    val target = revertTarget
    if (target != null) {
        AlertDialog(
            onDismissRequest = { revertTarget = null },
            title = { Text("Revert this file?") },
            text = {
                Text("This discards your changes to ${target.path} and restores the last commit. It can't be undone.")
            },
            confirmButton = {
                Button(
                    onClick = {
                        revertTarget = null
                        runAction(
                            GlobalChatRequest.RevertFile(
                                workspaceID = workspaceID,
                                surfaceID = surfaceID,
                                filePath = target.path,
                                revision = target.revision
                            )
                        )
                    },
                    colors = ButtonDefaults.buttonColors(
                        containerColor = MaterialTheme.colorScheme.error,
                        contentColor = MaterialTheme.colorScheme.onError
                    )
                ) {
                    Text("Revert")
                }
            },
            dismissButton = {
                TextButton(onClick = { revertTarget = null }) {
                    Text("Cancel")
                }
            }
        )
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
                    DropdownMenu(
                        expanded = menuExpanded,
                        onDismissRequest = { menuExpanded = false }
                    ) {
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
                fontSize = 11.sp,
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
                        fontSize = 12.sp,
                        lineHeight = 16.sp,
                        softWrap = false,
                        modifier = rowModifier
                    )
                }
            }
        }

        val skip = file.skip
        if (skip != null) {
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
        IconButton(onClick = onDelete, enabled = enabled) {
            Icon(
                Icons.Default.Delete,
                contentDescription = "Delete Comment",
                tint = MaterialTheme.colorScheme.error
            )
        }
    }
}

private fun skipLabel(skip: GlobalChatDiff.Skip): String = when (skip) {
    GlobalChatDiff.Skip.BINARY -> "Binary file. Its contents aren't shown."
    GlobalChatDiff.Skip.TOO_LARGE -> "This file is too large to show here."
    GlobalChatDiff.Skip.UNTRACKED -> "New file, not tracked by git yet. Its contents aren't shown."
    GlobalChatDiff.Skip.TRUNCATED -> "The rest of this file's changes are cut off to keep this short."
}

private fun diffActionErrorLabel(issue: GlobalChatIssue): String = when (issue) {
    GlobalChatIssue.BUSY ->
        "The agent can't take this right now. It may be waiting on an approval, or you may have unsent text in the terminal."
    GlobalChatIssue.STALE ->
        "This changed since you opened it. Reopen Changes and look again."
    else -> "That didn't work. Try again."
}
