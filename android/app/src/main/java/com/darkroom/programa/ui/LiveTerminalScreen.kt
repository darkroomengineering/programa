package com.darkroom.programa.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.automirrored.filled.Send
import androidx.compose.material.icons.filled.Lock
import androidx.compose.material.icons.filled.Terminal
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBar
import androidx.compose.material3.minimumInteractiveComponentSize
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.repeatOnLifecycle
import com.darkroom.programa.store.CompanionStore
import com.darkroom.programa.ui.theme.ProgramaColors
import com.darkroom.programa.wire.GlobalChatRequest
import com.darkroom.programa.wire.GlobalChatResponse
import com.darkroom.programa.wire.GlobalChatTerminal
import com.darkroom.programa.wire.LiveTerminalEnd
import com.darkroom.programa.wire.LiveTerminalFrame
import com.darkroom.programa.wire.LiveTerminalInput
import com.darkroom.programa.wire.LiveTerminalKey
import com.darkroom.programa.wire.LiveTerminalScreen as WireLiveTerminalScreen
import com.darkroom.programa.wire.MobileChatWire
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch

private sealed interface LiveTerminalPhase {
    data class Connecting(val lastScreen: WireLiveTerminalScreen? = null) : LiveTerminalPhase
    data class Live(val liveScreen: WireLiveTerminalScreen) : LiveTerminalPhase
    data class Ended(val reason: LiveTerminalEnd) : LiveTerminalPhase
    data object Unsupported : LiveTerminalPhase

    val screen: WireLiveTerminalScreen?
        get() = when (this) {
            is Live -> liveScreen
            is Connecting -> lastScreen
            is Ended, Unsupported -> null
        }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun LiveTerminalScreen(
    store: CompanionStore,
    workspaceID: String,
    surfaceID: String?,
    onBack: () -> Unit
) {
    val scope = rememberCoroutineScope()
    val lifecycleOwner = LocalLifecycleOwner.current

    var phase by remember(workspaceID, surfaceID) {
        mutableStateOf<LiveTerminalPhase>(LiveTerminalPhase.Connecting(null))
    }
    var pinnedSurfaceID by remember(workspaceID, surfaceID) { mutableStateOf(surfaceID) }
    var reconnectAttempt by remember(workspaceID, surfaceID) { mutableIntStateOf(0) }
    var draft by remember { mutableStateOf("") }
    var controlArmed by remember { mutableStateOf(false) }
    var sending by remember { mutableStateOf(false) }
    var inputFailed by remember { mutableStateOf(false) }

    val verticalScroll = rememberScrollState()
    val horizontalScroll = rememberScrollState()

    LaunchedEffect(workspaceID, surfaceID, reconnectAttempt, lifecycleOwner) {
        lifecycleOwner.lifecycle.repeatOnLifecycle(Lifecycle.State.STARTED) {
            var pauseMs = 1_000L
            while (isActive) {
                val flow = store.liveTerminal(workspaceID, pinnedSurfaceID ?: surfaceID)
                if (flow == null) {
                    phase = LiveTerminalPhase.Unsupported
                    return@repeatOnLifecycle
                }
                var streamEnded = false
                try {
                    flow.collect { frame ->
                        pauseMs = 1_000L
                        when (frame) {
                            is LiveTerminalFrame.Screen -> {
                                pinnedSurfaceID = frame.screen.surfaceID
                                phase = LiveTerminalPhase.Live(frame.screen)
                            }
                            LiveTerminalFrame.Heartbeat -> Unit
                            is LiveTerminalFrame.End -> {
                                phase = LiveTerminalPhase.Ended(frame.reason)
                                streamEnded = true
                            }
                        }
                    }
                } catch (e: CancellationException) {
                    throw e
                } catch (_: Throwable) {
                    // Fall through to reconnect with backoff.
                }
                if (streamEnded) return@repeatOnLifecycle
                phase = LiveTerminalPhase.Connecting(lastScreen = phase.screen)
                delay(pauseMs)
                pauseMs = (pauseMs * 2).coerceAtMost(15_000L)
            }
        }
    }

    val activeScreen = phase.screen
    val renderedText = remember(activeScreen?.text) {
        activeScreen?.text?.let { GlobalChatTerminal.recent(it) }
    }

    LaunchedEffect(renderedText) {
        if (renderedText != null) {
            verticalScroll.scrollTo(verticalScroll.maxValue)
        }
    }

    fun deliver(input: LiveTerminalInput, onFailure: () -> Unit = {}) {
        val targetSurfaceID = activeScreen?.surfaceID ?: return
        if (!input.isAcceptable) {
            inputFailed = true
            onFailure()
            return
        }
        if (input is LiveTerminalInput.Key) {
            controlArmed = false
        }
        sending = true
        inputFailed = false
        scope.launch {
            val response = store.global(
                GlobalChatRequest.TerminalInput(
                    workspaceID = workspaceID,
                    surfaceID = targetSurfaceID,
                    input = input,
                    id = MobileChatWire.newUuid()
                )
            )
            val ok = response !is GlobalChatResponse.Failure
            if (!ok) {
                inputFailed = true
                onFailure()
            }
            sending = false
        }
    }

    fun submit(withEnter: Boolean) {
        val text = draft
        if (controlArmed) {
            controlArmed = false
            draft = ""
            val letter = text.lowercase().firstOrNull { it in 'a'..'z' }
            if (letter != null) {
                deliver(LiveTerminalInput.Control(letter.toString()))
            }
            return
        }
        if (text.isEmpty()) {
            if (withEnter) {
                deliver(LiveTerminalInput.Key(LiveTerminalKey.ENTER))
            }
            return
        }
        draft = ""
        val payload = if (withEnter) "$text\r" else text
        deliver(LiveTerminalInput.Text(payload)) {
            if (draft.isEmpty()) {
                draft = text
            }
        }
    }

    Scaffold(
        modifier = Modifier.imePadding(),
        topBar = {
            TopAppBar(
                title = {
                    Text(
                        text = activeScreen?.title?.takeIf { it.isNotBlank() } ?: "Live Terminal",
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis
                    )
                },
                navigationIcon = {
                    IconButton(
                        onClick = onBack,
                        modifier = Modifier.minimumInteractiveComponentSize()
                    ) {
                        Icon(Icons.AutoMirrored.Filled.ArrowBack, contentDescription = "Back")
                    }
                },
                actions = {
                    if (phase is LiveTerminalPhase.Live) {
                        Text(
                            text = "LIVE",
                            style = MaterialTheme.typography.labelSmall,
                            fontWeight = FontWeight.Bold,
                            color = ProgramaColors.StatusWorking,
                            modifier = Modifier
                                .padding(end = 12.dp)
                                .background(
                                    ProgramaColors.StatusWorking.copy(alpha = 0.16f),
                                    RoundedCornerShape(50)
                                )
                                .padding(horizontal = 8.dp, vertical = 3.dp)
                        )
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
            Box(
                modifier = Modifier
                    .weight(1f)
                    .fillMaxWidth()
            ) {
                when (val current = phase) {
                    is LiveTerminalPhase.Ended -> {
                        Column(
                            modifier = Modifier
                                .align(Alignment.Center)
                                .padding(24.dp),
                            horizontalAlignment = Alignment.CenterHorizontally,
                            verticalArrangement = Arrangement.spacedBy(10.dp)
                        ) {
                            Icon(
                                imageVector = if (current.reason == LiveTerminalEnd.AUTH_PROMPT) {
                                    Icons.Default.Lock
                                } else {
                                    Icons.Default.Terminal
                                },
                                contentDescription = null,
                                tint = MaterialTheme.colorScheme.onSurfaceVariant,
                                modifier = Modifier.size(32.dp)
                            )
                            Text(
                                text = if (current.reason == LiveTerminalEnd.AUTH_PROMPT) {
                                    "Sign in on your Mac"
                                } else {
                                    "Terminal Unavailable"
                                },
                                style = MaterialTheme.typography.titleMedium
                            )
                            Text(
                                text = if (current.reason == LiveTerminalEnd.AUTH_PROMPT) {
                                    "A sign-in prompt is open in this terminal. The phone does not display or type into it."
                                } else {
                                    "This terminal session ended or is no longer reachable."
                                },
                                style = MaterialTheme.typography.bodyMedium,
                                color = MaterialTheme.colorScheme.onSurfaceVariant
                            )
                            if (current.reason != LiveTerminalEnd.AUTH_PROMPT) {
                                Spacer(Modifier.height(4.dp))
                                Button(
                                    onClick = {
                                        phase = LiveTerminalPhase.Connecting(null)
                                        reconnectAttempt += 1
                                    },
                                    modifier = Modifier.minimumInteractiveComponentSize()
                                ) {
                                    Text("Reconnect")
                                }
                            }
                        }
                    }
                    LiveTerminalPhase.Unsupported -> {
                        Column(
                            modifier = Modifier
                                .align(Alignment.Center)
                                .padding(24.dp),
                            horizontalAlignment = Alignment.CenterHorizontally,
                            verticalArrangement = Arrangement.spacedBy(8.dp)
                        ) {
                            Icon(
                                Icons.Default.Terminal,
                                contentDescription = null,
                                tint = MaterialTheme.colorScheme.onSurfaceVariant,
                                modifier = Modifier.size(32.dp)
                            )
                            Text(
                                text = "Live Terminal Unavailable",
                                style = MaterialTheme.typography.titleMedium
                            )
                            Text(
                                text = "To stream live terminals, update Programa on your computer and turn on Share Global Chat under Mobile Access.",
                                style = MaterialTheme.typography.bodyMedium,
                                color = MaterialTheme.colorScheme.onSurfaceVariant
                            )
                        }
                    }
                    is LiveTerminalPhase.Connecting, is LiveTerminalPhase.Live -> {
                        if (renderedText == null) {
                            CircularProgressIndicator(modifier = Modifier.align(Alignment.Center))
                        } else {
                            SelectionContainer {
                                Text(
                                    text = renderedText,
                                    fontFamily = FontFamily.Monospace,
                                    fontSize = 12.sp,
                                    lineHeight = 17.sp,
                                    softWrap = false,
                                    modifier = Modifier
                                        .fillMaxSize()
                                        .verticalScroll(verticalScroll)
                                        .horizontalScroll(horizontalScroll)
                                        .padding(horizontal = 14.dp, vertical = 12.dp)
                                )
                            }
                            if (current is LiveTerminalPhase.Connecting) {
                                Surface(
                                    shape = RoundedCornerShape(50),
                                    tonalElevation = 4.dp,
                                    modifier = Modifier
                                        .align(Alignment.TopCenter)
                                        .padding(top = 8.dp)
                                ) {
                                    Text(
                                        text = "Reconnecting…",
                                        style = MaterialTheme.typography.labelMedium,
                                        modifier = Modifier.padding(horizontal = 12.dp, vertical = 4.dp)
                                    )
                                }
                            }
                        }
                    }
                }
            }

            if (activeScreen != null) {
                HorizontalDivider()
                Surface(tonalElevation = 2.dp) {
                    Column(
                        modifier = Modifier
                            .fillMaxWidth()
                            .padding(horizontal = 12.dp, vertical = 8.dp),
                        verticalArrangement = Arrangement.spacedBy(8.dp)
                    ) {
                        if (inputFailed) {
                            Text(
                                text = "The terminal didn’t accept that input. Check Allow Typing in Terminals under Mobile Access.",
                                style = MaterialTheme.typography.bodySmall,
                                color = MaterialTheme.colorScheme.error
                            )
                        }

                        Row(
                            modifier = Modifier
                                .fillMaxWidth()
                                .horizontalScroll(rememberScrollState()),
                            horizontalArrangement = Arrangement.spacedBy(6.dp),
                            verticalAlignment = Alignment.CenterVertically
                        ) {
                            LiveKeyButton("Esc", "Escape", enabled = !sending) {
                                deliver(LiveTerminalInput.Key(LiveTerminalKey.ESCAPE))
                            }
                            LiveKeyButton("Tab", "Tab", enabled = !sending) {
                                deliver(LiveTerminalInput.Key(LiveTerminalKey.TAB))
                            }
                            Button(
                                onClick = { controlArmed = !controlArmed },
                                enabled = !sending,
                                colors = if (controlArmed) {
                                    ButtonDefaults.buttonColors()
                                } else {
                                    ButtonDefaults.filledTonalButtonColors()
                                },
                                contentPadding = PaddingValues(horizontal = 12.dp, vertical = 4.dp),
                                modifier = Modifier.minimumInteractiveComponentSize()
                            ) {
                                Text("Ctrl", style = MaterialTheme.typography.labelMedium)
                            }
                            LiveKeyButton("Ctrl-C", "Interrupt", enabled = !sending) {
                                deliver(LiveTerminalInput.Key(LiveTerminalKey.CTRL_C))
                            }
                            LiveKeyButton("←", "Left arrow", enabled = !sending) {
                                deliver(LiveTerminalInput.Key(LiveTerminalKey.LEFT))
                            }
                            LiveKeyButton("↓", "Down arrow", enabled = !sending) {
                                deliver(LiveTerminalInput.Key(LiveTerminalKey.DOWN))
                            }
                            LiveKeyButton("↑", "Up arrow", enabled = !sending) {
                                deliver(LiveTerminalInput.Key(LiveTerminalKey.UP))
                            }
                            LiveKeyButton("→", "Right arrow", enabled = !sending) {
                                deliver(LiveTerminalInput.Key(LiveTerminalKey.RIGHT))
                            }
                            LiveKeyButton("⌫", "Backspace", enabled = !sending) {
                                deliver(LiveTerminalInput.Key(LiveTerminalKey.BACKSPACE))
                            }
                            LiveKeyButton("⏎", "Enter", enabled = !sending) {
                                deliver(LiveTerminalInput.Key(LiveTerminalKey.ENTER))
                            }
                        }

                        Row(
                            modifier = Modifier.fillMaxWidth(),
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(6.dp)
                        ) {
                            OutlinedTextField(
                                value = draft,
                                onValueChange = { draft = it },
                                placeholder = {
                                    Text(
                                        if (controlArmed) {
                                            "Type a letter for Ctrl+<key>"
                                        } else {
                                            "Type to the terminal"
                                        }
                                    )
                                },
                                singleLine = true,
                                keyboardOptions = KeyboardOptions(
                                    autoCorrectEnabled = false,
                                    imeAction = ImeAction.Send
                                ),
                                keyboardActions = KeyboardActions(onSend = { submit(withEnter = true) }),
                                modifier = Modifier.weight(1f)
                            )
                            if (draft.isNotEmpty() && !controlArmed) {
                                TextButton(
                                    onClick = { submit(withEnter = false) },
                                    enabled = !sending,
                                    modifier = Modifier.minimumInteractiveComponentSize()
                                ) {
                                    Text("Type")
                                }
                            }
                            IconButton(
                                onClick = { submit(withEnter = true) },
                                enabled = !sending,
                                modifier = Modifier.minimumInteractiveComponentSize()
                            ) {
                                Icon(Icons.AutoMirrored.Filled.Send, contentDescription = "Send")
                            }
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun LiveKeyButton(
    label: String,
    description: String,
    enabled: Boolean,
    onClick: () -> Unit
) {
    OutlinedButton(
        onClick = onClick,
        enabled = enabled,
        contentPadding = PaddingValues(horizontal = 12.dp, vertical = 4.dp),
        modifier = Modifier
            .minimumInteractiveComponentSize()
            .semantics { contentDescription = description }
    ) {
        Text(label, style = MaterialTheme.typography.labelMedium)
    }
}
