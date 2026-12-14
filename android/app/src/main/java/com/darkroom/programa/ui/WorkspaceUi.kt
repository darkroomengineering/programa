package com.darkroom.programa.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.ErrorOutline
import androidx.compose.material.icons.filled.Refresh
import androidx.compose.material.icons.filled.Visibility
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.Card
import androidx.compose.material3.CardDefaults
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.minimumInteractiveComponentSize
import androidx.compose.material3.SnackbarHostState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.Stable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import com.darkroom.programa.wire.WorkspaceIssue
import com.darkroom.programa.wire.WorkspaceResponse
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.launch
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.darkroom.programa.ui.theme.ProgramaColors
import com.darkroom.programa.wire.GlobalChatIssue
import com.darkroom.programa.wire.GlobalChatPrompt
import com.darkroom.programa.wire.MobileChatWire
import com.darkroom.programa.wire.MobileChatWorkspace
import com.darkroom.programa.wire.RemotePullRequest
import com.darkroom.programa.wire.RemoteSurface
import com.darkroom.programa.wire.RemoteWorkspace
import java.time.Instant
import java.time.ZoneId
import java.time.format.DateTimeFormatter
import java.time.format.FormatStyle

/**
 * Runs one workspace action at a time per key, tracks which keys are in flight, and reports a failure's
 * reason through [onFailure] (usually a snackbar).
 */
@Stable
class WorkspaceActionRunner(
    private val scope: CoroutineScope,
    private val onFailure: suspend (WorkspaceIssue) -> Unit
) {
    var busy by mutableStateOf(emptySet<String>())
        private set

    fun isBusy(key: String) = key in busy

    fun run(key: String, onResult: (WorkspaceResponse) -> Unit = {}, action: suspend () -> WorkspaceResponse) {
        if (key in busy) return
        busy = busy + key
        scope.launch {
            val response = try {
                action()
            } finally {
                busy = busy - key
            }
            if (response is WorkspaceResponse.Failure) onFailure(response.issue)
            onResult(response)
        }
    }
}

@Composable
fun rememberWorkspaceActionRunner(snackbar: SnackbarHostState): WorkspaceActionRunner {
    val scope = rememberCoroutineScope()
    return remember(scope, snackbar) {
        WorkspaceActionRunner(scope) { issue -> snackbar.showSnackbar(issue.label) }
    }
}

/** What a workspace is doing, worst first. One rule shared by the cards, filters and detail header. */
enum class WorkspaceStatus(val label: String) {
    NEEDS_YOU("Needs You"),
    WORKING("Working"),
    READY("Ready"),
    IDLE("Idle")
}

val RemoteWorkspace.status: WorkspaceStatus
    get() = when {
        surfaces.any { it.status == WorkspaceStatus.NEEDS_YOU } -> WorkspaceStatus.NEEDS_YOU
        surfaces.any { it.status == WorkspaceStatus.WORKING } -> WorkspaceStatus.WORKING
        pullRequest?.isReady == true -> WorkspaceStatus.READY
        else -> WorkspaceStatus.IDLE
    }

val RemoteSurface.status: WorkspaceStatus
    get() = when {
        prompt != null || activity == MobileChatWorkspace.Activity.BLOCKED -> WorkspaceStatus.NEEDS_YOU
        activity == MobileChatWorkspace.Activity.WORKING -> WorkspaceStatus.WORKING
        else -> WorkspaceStatus.IDLE
    }

val RemotePullRequest.isReady: Boolean
    get() = canShip || (status == RemotePullRequest.Status.OPEN && checks == RemotePullRequest.Checks.PASS)

@Composable
fun WorkspaceStatus.color(): Color = when (this) {
    WorkspaceStatus.NEEDS_YOU -> ProgramaColors.StatusNeedsYou
    WorkspaceStatus.WORKING -> ProgramaColors.StatusWorking
    WorkspaceStatus.READY -> ProgramaColors.StatusPrReady
    WorkspaceStatus.IDLE -> MaterialTheme.colorScheme.onSurfaceVariant
}

/** `@seat · Provider`, or the terminal's title when it runs no agent. */
val RemoteSurface.displayLabel: String
    get() {
        val seat = seatName?.trim()?.takeIf { it.isNotEmpty() }?.let { "@$it" }
        val provider = provider?.title
        return when {
            seat != null && provider != null -> "$seat · $provider"
            seat != null -> seat
            provider != null -> provider
            else -> title.ifBlank { "Terminal" }
        }
    }

/** Where a workspace lives, shortest form first: the repository folder name, else the directory. */
val RemoteWorkspace.locationLabel: String?
    get() = (repoRoot ?: directory)?.trimEnd('/')?.substringAfterLast('/')?.takeIf { it.isNotEmpty() }

val RemotePullRequest.checksLabel: String
    get() = when (checks) {
        RemotePullRequest.Checks.PASS -> "Checks passed"
        RemotePullRequest.Checks.FAIL -> "Checks failed"
        RemotePullRequest.Checks.PENDING -> "Checks running"
        RemotePullRequest.Checks.UNKNOWN -> "Checks unknown"
    }

@Composable
fun RemotePullRequest.color(): Color = when {
    status == RemotePullRequest.Status.MERGED -> MaterialTheme.colorScheme.tertiary
    status == RemotePullRequest.Status.CLOSED -> MaterialTheme.colorScheme.onSurfaceVariant
    checks == RemotePullRequest.Checks.FAIL -> ProgramaColors.DiffRemove
    isReady -> ProgramaColors.StatusPrReady
    else -> ProgramaColors.StatusNeedsYou
}

/** Swift encodes `Date` as seconds since 2001-01-01. */
fun appleSecondsToInstant(seconds: Double): Instant =
    Instant.ofEpochMilli(((seconds + MobileChatWire.APPLE_REFERENCE_EPOCH_OFFSET_SECONDS) * 1000).toLong())

fun formatAppleClockTime(seconds: Double): String =
    DateTimeFormatter.ofLocalizedTime(FormatStyle.SHORT)
        .withZone(ZoneId.systemDefault())
        .format(appleSecondsToInstant(seconds))

fun formatAppleRelativeDate(seconds: Double, now: Instant = Instant.now()): String {
    val instant = appleSecondsToInstant(seconds)
    val diffSeconds = (now.epochSecond - instant.epochSecond).coerceAtLeast(0L)
    return when {
        diffSeconds < 60L -> "Just now"
        diffSeconds < 3_600L -> "${diffSeconds / 60L}m ago"
        diffSeconds < 86_400L -> "${diffSeconds / 3_600L}h ago"
        else -> DateTimeFormatter.ofPattern("MMM d").withZone(ZoneId.systemDefault()).format(instant)
    }
}

@Composable
fun StatusPill(label: String, color: Color, modifier: Modifier = Modifier) {
    Text(
        text = label,
        style = MaterialTheme.typography.labelSmall,
        fontWeight = FontWeight.SemiBold,
        color = color,
        maxLines = 1,
        overflow = TextOverflow.Ellipsis,
        modifier = modifier
            .background(color.copy(alpha = 0.16f), RoundedCornerShape(50))
            .padding(horizontal = 8.dp, vertical = 3.dp)
    )
}

@Composable
fun StatusDot(color: Color, modifier: Modifier = Modifier) {
    Box(
        modifier = modifier
            .size(8.dp)
            .background(color, CircleShape)
    )
}

/**
 * Allow, Deny, or the numbered options of a waiting prompt. Allow answers from the card only when the hook
 * reported the whole command; otherwise [onAllowUnverified] runs (the detail screen types Enter on a screen
 * the owner can see; the home strip opens the terminal).
 */
@Composable
fun PromptActions(
    prompt: GlobalChatPrompt,
    enabled: Boolean,
    onAnswer: (allow: Boolean) -> Unit,
    onPick: (number: Int) -> Unit,
    onAllowUnverified: () -> Unit,
    unverifiedAllowLabel: String = "Review & Allow"
) {
    val labels = prompt.optionLabels.orEmpty()
    when {
        prompt.kind == GlobalChatPrompt.Kind.PERMISSION -> Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            OutlinedButton(
                onClick = { onAnswer(false) },
                enabled = enabled,
                contentPadding = CompactButtonPadding,
                modifier = Modifier.minimumInteractiveComponentSize()
            ) { Text("Deny") }
            if (prompt.reportsWholeCommand) {
                Button(
                    onClick = { onAnswer(true) },
                    enabled = enabled,
                    contentPadding = CompactButtonPadding,
                    modifier = Modifier.minimumInteractiveComponentSize()
                ) { Text("Allow") }
            } else {
                Button(
                    onClick = onAllowUnverified,
                    enabled = enabled,
                    contentPadding = CompactButtonPadding,
                    modifier = Modifier.minimumInteractiveComponentSize()
                ) { Text(unverifiedAllowLabel) }
            }
        }
        labels.isNotEmpty() -> OptionChips(labels = labels, enabled = enabled, onPick = { onPick(it + 1) }, numbered = true)
        else -> Button(
            onClick = onAllowUnverified,
            enabled = enabled,
            contentPadding = CompactButtonPadding,
            modifier = Modifier.minimumInteractiveComponentSize()
        ) { Text("Open to Reply") }
    }
}

/** A row of option buttons; [onPick] receives the zero-based index. */
@Composable
fun OptionChips(labels: List<String>, enabled: Boolean, onPick: (index: Int) -> Unit, numbered: Boolean = false) {
    Row(
        modifier = Modifier.horizontalScroll(rememberScrollState()),
        horizontalArrangement = Arrangement.spacedBy(8.dp)
    ) {
        labels.forEachIndexed { index, label ->
            OutlinedButton(
                onClick = { onPick(index) },
                enabled = enabled,
                contentPadding = CompactButtonPadding,
                modifier = Modifier.minimumInteractiveComponentSize()
            ) {
                Text(if (numbered) "${index + 1}. $label" else label, maxLines = 1, overflow = TextOverflow.Ellipsis)
            }
        }
    }
}

val CompactButtonPadding = PaddingValues(horizontal = 14.dp, vertical = 6.dp)

/** A tonal notice that explains why controls are missing and where on the computer to change it. */
@Composable
fun AccessNotice(title: String, detail: String, modifier: Modifier = Modifier, action: (@Composable () -> Unit)? = null) {
    Card(
        modifier = modifier.fillMaxWidth(),
        colors = CardDefaults.cardColors(containerColor = MaterialTheme.colorScheme.secondaryContainer)
    ) {
        Row(
            modifier = Modifier.padding(14.dp),
            horizontalArrangement = Arrangement.spacedBy(12.dp),
            verticalAlignment = Alignment.Top
        ) {
            Icon(
                Icons.Default.Visibility,
                contentDescription = null,
                tint = MaterialTheme.colorScheme.onSecondaryContainer
            )
            Column(modifier = Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                Text(
                    title,
                    style = MaterialTheme.typography.titleSmall,
                    color = MaterialTheme.colorScheme.onSecondaryContainer
                )
                Text(
                    detail,
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSecondaryContainer
                )
                action?.invoke()
            }
        }
    }
}

const val READ_ONLY_TITLE = "View Only"
const val READ_ONLY_DETAIL =
    "To answer prompts, type, or change workspaces from this phone, open Programa Settings → Mobile Access on your " +
        "computer and choose Control Workspaces."

@Composable
fun RenameWorkspaceDialog(currentTitle: String, onRename: (String) -> Unit, onDismiss: () -> Unit) {
    var title by remember(currentTitle) { mutableStateOf(currentTitle) }
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text("Rename Workspace") },
        text = {
            OutlinedTextField(
                value = title,
                onValueChange = { title = it },
                singleLine = true,
                label = { Text("Name") },
                modifier = Modifier.fillMaxWidth()
            )
        },
        confirmButton = {
            Button(onClick = { onRename(title.trim()) }, enabled = title.isNotBlank() && title.trim() != currentTitle) {
                Text("Rename")
            }
        },
        dismissButton = { TextButton(onClick = onDismiss) { Text("Cancel") } }
    )
}

@Composable
fun ConfirmDestructiveDialog(
    title: String,
    detail: String,
    confirmLabel: String,
    onConfirm: () -> Unit,
    onDismiss: () -> Unit
) {
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text(title) },
        text = { Text(detail) },
        confirmButton = {
            Button(
                onClick = onConfirm,
                colors = ButtonDefaults.buttonColors(
                    containerColor = MaterialTheme.colorScheme.error,
                    contentColor = MaterialTheme.colorScheme.onError
                )
            ) { Text(confirmLabel) }
        },
        dismissButton = { TextButton(onClick = onDismiss) { Text("Cancel") } }
    )
}

@Composable
fun CloseWorkspaceDialog(workspaceTitle: String, onConfirm: () -> Unit, onDismiss: () -> Unit) =
    ConfirmDestructiveDialog(
        title = "Close “$workspaceTitle”?",
        detail = "This closes the workspace and every terminal in it on your computer. Running agents stop.",
        confirmLabel = "Close Workspace",
        onConfirm = onConfirm,
        onDismiss = onDismiss
    )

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
    IssueStateCard(
        title = title,
        detail = detailOverride ?: defaultDetail,
        retrying = retrying,
        onRetry = onRetry,
        modifier = modifier
    )
}

@Composable
fun IssueStateCard(
    title: String,
    detail: String,
    retrying: Boolean,
    onRetry: (() -> Unit)?,
    modifier: Modifier = Modifier
) {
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
                text = detail,
                style = MaterialTheme.typography.bodyMedium,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
                textAlign = TextAlign.Center
            )
            if (onRetry != null) {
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
}
