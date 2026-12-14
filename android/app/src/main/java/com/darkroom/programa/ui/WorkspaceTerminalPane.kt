package com.darkroom.programa.ui

import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Lock
import androidx.compose.material.icons.filled.Terminal
import androidx.compose.material3.Button
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.minimumInteractiveComponentSize
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.repeatOnLifecycle
import com.darkroom.programa.store.CompanionStore
import com.darkroom.programa.wire.GlobalChatTerminal
import com.darkroom.programa.wire.LiveTerminalEnd
import com.darkroom.programa.wire.LiveTerminalFrame
import com.darkroom.programa.wire.RemoteSurface
import com.darkroom.programa.wire.WorkspaceIssue
import com.darkroom.programa.wire.WorkspaceRequest
import com.darkroom.programa.wire.WorkspaceResponse
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive

/** How the terminal text reaches the phone; one state, so "live" and "locked" can't both be true. */
private sealed interface TerminalFeed {
    data object Connecting : TerminalFeed
    data object Live : TerminalFeed
    data object Reconnecting : TerminalFeed
    data object Polling : TerminalFeed
    data object AuthLocked : TerminalFeed
    data class Unavailable(val issue: WorkspaceIssue) : TerminalFeed
}

private const val POLL_MS = 2_000L
private const val MAX_STREAM_FAILURES = 3

/**
 * The Terminal tab: streams the surface live when the host supports it (reconnecting with backoff), falls back
 * to polling `.workspace(.terminal)`, and hides the screen while a sign-in prompt is open.
 */
@Composable
fun WorkspaceTerminalPane(
    store: CompanionStore,
    workspaceID: String,
    surface: RemoteSurface,
    supportsLiveTerminal: Boolean,
    canControl: Boolean,
    runner: WorkspaceActionRunner,
    modifier: Modifier = Modifier
) {
    val lifecycleOwner = LocalLifecycleOwner.current
    var feed by remember(surface.id) { mutableStateOf<TerminalFeed>(TerminalFeed.Connecting) }
    var text by remember(surface.id) { mutableStateOf<String?>(null) }
    var cutOff by remember(surface.id) { mutableStateOf(true) }
    var restart by remember(surface.id) { mutableIntStateOf(0) }
    val promptID = surface.prompt?.id

    suspend fun poll(): Boolean {
        when (val response = store.workspace(WorkspaceRequest.Terminal(workspaceID, surface.id, promptID))) {
            is WorkspaceResponse.Terminal -> {
                text = response.terminal.text
                cutOff = response.terminal.cutOff ?: true
                if (feed !is TerminalFeed.Live) feed = TerminalFeed.Polling
            }
            is WorkspaceResponse.Failure -> when {
                response.issue == WorkspaceIssue.AUTH_PROMPT -> {
                    text = null
                    feed = TerminalFeed.AuthLocked
                    return false
                }
                text == null -> feed = TerminalFeed.Unavailable(response.issue)
            }
            else -> Unit
        }
        return true
    }

    LaunchedEffect(surface.id, supportsLiveTerminal, restart, lifecycleOwner) {
        lifecycleOwner.lifecycle.repeatOnLifecycle(Lifecycle.State.STARTED) {
            // A waiting prompt needs a whole-screen read so Allow can tell whether the command was cut off.
            if (promptID != null && !poll()) return@repeatOnLifecycle
            var failures = 0
            var pauseMs = 1_000L
            while (isActive && supportsLiveTerminal && failures < MAX_STREAM_FAILURES) {
                val flow = store.liveTerminal(workspaceID, surface.id) ?: break
                var ended: LiveTerminalEnd? = null
                try {
                    flow.collect { frame ->
                        when (frame) {
                            is LiveTerminalFrame.Screen -> {
                                failures = 0
                                pauseMs = 1_000L
                                text = frame.screen.text
                                feed = TerminalFeed.Live
                            }
                            LiveTerminalFrame.Heartbeat -> Unit
                            is LiveTerminalFrame.End -> ended = frame.reason
                        }
                    }
                } catch (e: CancellationException) {
                    throw e
                } catch (_: Throwable) {
                    failures += 1
                }
                if (ended == LiveTerminalEnd.AUTH_PROMPT) {
                    text = null
                    feed = TerminalFeed.AuthLocked
                    return@repeatOnLifecycle
                }
                if (ended != null) break
                feed = TerminalFeed.Reconnecting
                delay(pauseMs)
                pauseMs = (pauseMs * 2).coerceAtMost(15_000L)
            }
            while (isActive) {
                if (!poll()) return@repeatOnLifecycle
                delay(POLL_MS)
            }
        }
    }

    Column(modifier = modifier.fillMaxSize()) {
        Box(
            modifier = Modifier
                .weight(1f)
                .fillMaxWidth()
        ) {
            when (val current = feed) {
                TerminalFeed.AuthLocked -> TerminalPlaceholder(
                    icon = { Icon(Icons.Default.Lock, contentDescription = null, modifier = Modifier.size(32.dp)) },
                    title = "Sign In on Your Computer",
                    detail = "A sign-in prompt is open in this terminal. The phone doesn’t show it or type into it.",
                    action = "Check Again"
                ) { restart += 1 }
                is TerminalFeed.Unavailable -> TerminalPlaceholder(
                    icon = { Icon(Icons.Default.Terminal, contentDescription = null, modifier = Modifier.size(32.dp)) },
                    title = "Terminal Unavailable",
                    detail = current.issue.label,
                    action = "Retry"
                ) {
                    feed = TerminalFeed.Connecting
                    restart += 1
                }
                else -> TerminalText(text = text, reconnecting = current == TerminalFeed.Reconnecting)
            }
        }
        HorizontalDivider()
        Surface(tonalElevation = 2.dp) {
            if (canControl && feed != TerminalFeed.AuthLocked) {
                TerminalDock(
                    store = store,
                    workspaceID = workspaceID,
                    surface = surface,
                    screenCutOff = cutOff && feed != TerminalFeed.Live,
                    runner = runner
                )
            } else if (!canControl) {
                AccessNotice(
                    title = READ_ONLY_TITLE,
                    detail = READ_ONLY_DETAIL,
                    modifier = Modifier.padding(12.dp)
                )
            }
        }
    }
}

@Composable
private fun TerminalText(text: String?, reconnecting: Boolean) {
    val vertical = rememberScrollState()
    val horizontal = rememberScrollState()
    val rendered = remember(text) { text?.let { GlobalChatTerminal.recent(it) } }
    LaunchedEffect(rendered) { if (rendered != null) vertical.scrollTo(vertical.maxValue) }
    Box(modifier = Modifier.fillMaxSize()) {
        if (rendered == null) {
            CircularProgressIndicator(modifier = Modifier.align(Alignment.Center))
        } else {
            SelectionContainer {
                Text(
                    text = rendered,
                    fontFamily = FontFamily.Monospace,
                    style = MaterialTheme.typography.bodySmall,
                    softWrap = false,
                    modifier = Modifier
                        .fillMaxSize()
                        .verticalScroll(vertical)
                        .horizontalScroll(horizontal)
                        .padding(horizontal = 14.dp, vertical = 12.dp)
                )
            }
        }
        if (reconnecting) {
            Surface(
                shape = MaterialTheme.shapes.extraLarge,
                tonalElevation = 4.dp,
                modifier = Modifier
                    .align(Alignment.TopCenter)
                    .padding(top = 8.dp)
            ) {
                Text(
                    "Reconnecting…",
                    style = MaterialTheme.typography.labelMedium,
                    modifier = Modifier.padding(horizontal = 12.dp, vertical = 4.dp)
                )
            }
        }
    }
}

@Composable
private fun TerminalPlaceholder(
    icon: @Composable () -> Unit,
    title: String,
    detail: String,
    action: String,
    onAction: () -> Unit
) {
    Column(
        modifier = Modifier
            .fillMaxSize()
            .padding(24.dp),
        horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.spacedBy(10.dp, Alignment.CenterVertically)
    ) {
        icon()
        Text(title, style = MaterialTheme.typography.titleMedium)
        Text(
            detail,
            style = MaterialTheme.typography.bodyMedium,
            color = MaterialTheme.colorScheme.onSurfaceVariant,
            textAlign = TextAlign.Center
        )
        Button(onClick = onAction, modifier = Modifier.minimumInteractiveComponentSize()) { Text(action) }
    }
}
