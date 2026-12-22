package com.darkroom.programa.ui

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.items
import androidx.compose.material3.Button
import androidx.compose.material3.Card
import androidx.compose.material3.CardDefaults
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.minimumInteractiveComponentSize
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalUriHandler
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.darkroom.programa.store.CompanionStore
import com.darkroom.programa.ui.theme.ProgramaColors
import com.darkroom.programa.wire.WorkspaceAttentionItem

/**
 * Everything waiting on the owner across workspaces, answerable without opening a workspace: prompts,
 * agent asks, usage limits and pull requests ready to ship.
 */
@Composable
fun AttentionStrip(
    items: List<WorkspaceAttentionItem>,
    store: CompanionStore,
    canControl: Boolean,
    runner: WorkspaceActionRunner,
    onOpen: (workspaceID: String, surfaceID: String?, tab: WorkspaceDetailTab) -> Unit,
    modifier: Modifier = Modifier
) {
    Column(modifier = modifier.fillMaxWidth(), verticalArrangement = Arrangement.spacedBy(8.dp)) {
        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            Text("Needs Attention", style = MaterialTheme.typography.titleSmall, fontWeight = FontWeight.SemiBold)
            StatusPill(label = items.size.toString(), color = ProgramaColors.StatusNeedsYou)
        }
        LazyRow(
            horizontalArrangement = Arrangement.spacedBy(10.dp),
            contentPadding = PaddingValues(end = 16.dp)
        ) {
            items(items, key = { it.id }) { item ->
                AttentionCard(
                    item = item,
                    store = store,
                    enabled = canControl && !runner.isBusy(item.id),
                    runner = runner,
                    onOpen = onOpen
                )
            }
        }
    }
}

@Composable
private fun AttentionCard(
    item: WorkspaceAttentionItem,
    store: CompanionStore,
    enabled: Boolean,
    runner: WorkspaceActionRunner,
    onOpen: (workspaceID: String, surfaceID: String?, tab: WorkspaceDetailTab) -> Unit
) {
    val uriHandler = LocalUriHandler.current
    val (kindLabel, color) = when (item.kind) {
        WorkspaceAttentionItem.Kind.PROMPT -> "Waiting" to ProgramaColors.StatusNeedsYou
        WorkspaceAttentionItem.Kind.ASK -> "Question" to ProgramaColors.StatusNeedsYou
        WorkspaceAttentionItem.Kind.USAGE_LIMIT -> "Usage Limit" to MaterialTheme.colorScheme.error
        WorkspaceAttentionItem.Kind.READY_PR -> "Ready to Ship" to ProgramaColors.StatusPrReady
    }
    val openTab = if (item.kind == WorkspaceAttentionItem.Kind.READY_PR) WorkspaceDetailTab.INFO else WorkspaceDetailTab.TERMINAL
    Card(
        modifier = Modifier
            .width(300.dp)
            .clickable { onOpen(item.workspaceID, item.surfaceID, openTab) },
        colors = CardDefaults.cardColors(containerColor = MaterialTheme.colorScheme.surfaceVariant)
    ) {
        Column(modifier = Modifier.padding(14.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                StatusPill(label = kindLabel, color = color)
                Text(
                    text = listOfNotNull(item.workspaceTitle, item.surfaceTitle).joinToString(" · "),
                    style = MaterialTheme.typography.labelMedium,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.weight(1f)
                )
                Text(
                    formatAppleRelativeDate(item.date),
                    style = MaterialTheme.typography.labelSmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant
                )
            }
            when (item.kind) {
                WorkspaceAttentionItem.Kind.PROMPT -> item.prompt?.let { prompt ->
                    // Allow never sits beside a cut-off command; the page scrolls to the buttons.
                    AttentionBody(prompt.command ?: prompt.text, whole = prompt.reportsWholeCommand)
                    PromptActions(
                        prompt = prompt,
                        enabled = enabled,
                        onAnswer = { allow -> runner.run(item.id) { store.answerPrompt(prompt.id, allow) } },
                        onPick = { number -> runner.run(item.id) { store.pickPrompt(prompt.id, number) } },
                        onAllowUnverified = { onOpen(item.workspaceID, item.surfaceID, WorkspaceDetailTab.TERMINAL) }
                    )
                }
                WorkspaceAttentionItem.Kind.ASK -> item.ask?.let { ask ->
                    AttentionBody(ask.question)
                    OptionChips(
                        labels = ask.options,
                        enabled = enabled,
                        onPick = { index -> runner.run(item.id) { store.chooseAsk(item.id, index) } }
                    )
                }
                WorkspaceAttentionItem.Kind.USAGE_LIMIT -> item.usageLimit?.let { limit ->
                    AttentionBody(limit.notice)
                    val resumeAt = limit.resumeAt
                    val resetsAt = limit.resetsAt
                    Text(
                        text = when {
                            resumeAt != null -> "Resumes at ${formatAppleClockTime(resumeAt)}"
                            resetsAt != null -> "${limit.provider.title} resets at ${formatAppleClockTime(resetsAt)}"
                            else -> "${limit.provider.title} stopped at its usage limit"
                        },
                        style = MaterialTheme.typography.labelMedium,
                        color = MaterialTheme.colorScheme.onSurfaceVariant
                    )
                    Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        if (resumeAt == null) {
                            Button(
                                onClick = { runner.run(item.id) { store.scheduleUsageLimitResume(item.id) } },
                                enabled = enabled,
                                contentPadding = CompactButtonPadding,
                                modifier = Modifier.minimumInteractiveComponentSize()
                            ) { Text("Resume") }
                        }
                        TextButton(
                            onClick = { runner.run(item.id) { store.dismissAttention(item.id) } },
                            enabled = enabled,
                            modifier = Modifier.minimumInteractiveComponentSize()
                        ) { Text("Dismiss") }
                    }
                }
                WorkspaceAttentionItem.Kind.READY_PR -> item.pullRequest?.let { pr ->
                    AttentionBody("${pr.label} · ${pr.checksLabel}")
                    Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        val headSHA = pr.headSHA
                        if (pr.canShip && headSHA != null) {
                            Button(
                                onClick = { runner.run(item.id) { store.shipPR(item.workspaceID, headSHA) } },
                                enabled = enabled,
                                contentPadding = CompactButtonPadding,
                                modifier = Modifier.minimumInteractiveComponentSize()
                            ) { Text("Ship") }
                        }
                        val url = pr.url
                        OutlinedButton(
                            onClick = {
                                if (url != null) uriHandler.openUri(url) else onOpen(item.workspaceID, item.surfaceID, openTab)
                            },
                            contentPadding = CompactButtonPadding,
                            modifier = Modifier.minimumInteractiveComponentSize()
                        ) { Text("Open") }
                    }
                }
            }
        }
    }
}

@Composable
private fun AttentionBody(text: String, whole: Boolean = false) {
    Text(
        text = text.trim(),
        style = MaterialTheme.typography.bodyMedium,
        maxLines = if (whole) Int.MAX_VALUE else 3,
        overflow = TextOverflow.Ellipsis
    )
}
