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
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.automirrored.filled.Send
import androidx.compose.material.icons.filled.ErrorOutline
import androidx.compose.material.icons.filled.Refresh
import androidx.compose.material.icons.filled.Terminal
import androidx.compose.material3.Button
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.FilterChip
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
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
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
import com.darkroom.programa.store.CompanionUiState
import com.darkroom.programa.ui.theme.ProgramaColors
import com.darkroom.programa.wire.GlobalChatIssue
import com.darkroom.programa.wire.GlobalChatPrompt
import com.darkroom.programa.wire.GlobalChatRequest
import com.darkroom.programa.wire.GlobalChatResponse
import com.darkroom.programa.wire.GlobalChatSurface
import com.darkroom.programa.wire.GlobalChatTerminal
import com.darkroom.programa.wire.GlobalChatWorkspace
import com.darkroom.programa.wire.LiveTerminalEnd
import com.darkroom.programa.wire.LiveTerminalFrame
import com.darkroom.programa.wire.LiveTerminalInput
import com.darkroom.programa.wire.LiveTerminalKey
import com.darkroom.programa.wire.MobileChatWire
import com.darkroom.programa.wire.MobileChatWorkspace
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun WorkspaceFocusScreen(
    store: CompanionStore,
    uiState: CompanionUiState,
    workspaceID: String,
    initialSurfaceID: String?,
    onBack: () -> Unit,
    onOpenDiff: (surfaceID: String) -> Unit,
    onOpenLiveTerminal: (surfaceID: String?) -> Unit
) {
    val scope = rememberCoroutineScope()
    val lifecycleOwner = LocalLifecycleOwner.current
    val workspace = remember(uiState.globalSnapshot, workspaceID) {
        uiState.globalSnapshot?.workspaces?.firstOrNull { it.id == workspaceID }
    }

    var selectedSurfaceID by remember(workspaceID) { mutableStateOf(initialSurfaceID) }
    val activeSurface = remember(workspace, selectedSurfaceID, initialSurfaceID) {
        resolveActiveSurface(workspace, selectedSurfaceID, initialSurfaceID)
    }

    var terminalText by remember(activeSurface?.id) { mutableStateOf<String?>(null) }
    var terminalCutOff by remember(activeSurface?.id) { mutableStateOf(true) }
    var loadError by remember(activeSurface?.id) { mutableStateOf<String?>(null) }
    var liveStreaming by remember(activeSurface?.id) { mutableStateOf(false) }
    var draft by remember { mutableStateOf("") }
    var sending by remember { mutableStateOf(false) }
    var actionFeedback by remember { mutableStateOf<String?>(null) }

    val scrollState = rememberScrollState()

    suspend fun refreshOutput() {
        val surface = activeSurface ?: return
        val response = store.global(
            GlobalChatRequest.Terminal(
                workspaceID = workspaceID,
                surfaceID = surface.id,
                promptID = surface.prompt?.id
            )
        )
        when (response) {
            is GlobalChatResponse.Terminal -> {
                terminalText = response.terminal.text
                terminalCutOff = response.terminal.cutOff ?: true
                loadError = null
            }
            is GlobalChatResponse.Failure -> {
                if (terminalText == null) {
                    loadError = if (response.issue == GlobalChatIssue.DISABLED) {
                        "Turn on Share Global Chat under Mobile Access on your computer."
                    } else {
                        "Terminal output unavailable."
                    }
                }
            }
            else -> Unit
        }
    }

    LaunchedEffect(activeSurface?.id, uiState.supportsLiveTerminal, lifecycleOwner) {
        if (selectedSurfaceID == null && activeSurface != null) {
            selectedSurfaceID = activeSurface.id
        }
        val surface = activeSurface ?: return@LaunchedEffect
        lifecycleOwner.lifecycle.repeatOnLifecycle(Lifecycle.State.STARTED) {
            if (uiState.supportsLiveTerminal) {
                if (surface.prompt != null) {
                    refreshOutput()
                }
                var streamFailures = 0
                while (isActive && streamFailures < 3) {
                    val flow = store.liveTerminal(workspaceID, surface.id) ?: break
                    var endedReason: LiveTerminalEnd? = null
                    try {
                        flow.collect { frame ->
                            streamFailures = 0
                            when (frame) {
                                is LiveTerminalFrame.Screen -> {
                                    liveStreaming = true
                                    terminalText = frame.screen.text
                                    loadError = null
                                }
                                LiveTerminalFrame.Heartbeat -> Unit
                                is LiveTerminalFrame.End -> {
                                    liveStreaming = false
                                    endedReason = frame.reason
                                }
                            }
                        }
                    } catch (e: CancellationException) {
                        liveStreaming = false
                        throw e
                    } catch (_: Throwable) {
                        liveStreaming = false
                        streamFailures += 1
                    }
                    if (endedReason == LiveTerminalEnd.AUTH_PROMPT) {
                        terminalText = null
                        loadError = "Sign in on your Mac — auth prompt is hidden on mobile."
                        return@repeatOnLifecycle
                    }
                    if (endedReason != null) {
                        break
                    }
                    refreshOutput()
                    delay(2_000L)
                }
            }
            liveStreaming = false
            while (isActive) {
                refreshOutput()
                delay(2_000L)
            }
        }
    }

    val renderedOutput = remember(terminalText) {
        terminalText?.let { GlobalChatTerminal.recent(it) }
    }

    LaunchedEffect(renderedOutput) {
        if (renderedOutput != null) {
            scrollState.scrollTo(scrollState.maxValue)
        }
    }

    fun sendPermission(prompt: GlobalChatPrompt, allow: Boolean, surface: GlobalChatSurface) {
        sending = true
        actionFeedback = null
        scope.launch {
            val response = if (!allow || (!terminalCutOff && prompt.reportsWholeCommand)) {
                store.global(GlobalChatRequest.Answer(promptID = prompt.id, allow = allow))
            } else {
                val inputResp = store.global(
                    GlobalChatRequest.Input(
                        workspaceID = workspaceID,
                        surfaceID = surface.id,
                        text = null,
                        key = "enter",
                        promptID = prompt.id
                    )
                )
                if (inputResp is GlobalChatResponse.Failure) {
                    store.global(
                        GlobalChatRequest.TerminalInput(
                            workspaceID = workspaceID,
                            surfaceID = surface.id,
                            input = LiveTerminalInput.Key(LiveTerminalKey.ENTER),
                            id = MobileChatWire.newUuid()
                        )
                    )
                } else {
                    inputResp
                }
            }
            if (response is GlobalChatResponse.Failure) {
                actionFeedback = "Couldn’t deliver the action. Check Mobile Access in Programa Settings → Integrations on your computer."
            }
            store.refreshGlobalSnapshot()
            refreshOutput()
            sending = false
        }
    }

    fun sendPick(prompt: GlobalChatPrompt, number: Int) {
        sending = true
        actionFeedback = null
        scope.launch {
            val response = store.global(GlobalChatRequest.Pick(promptID = prompt.id, number = number))
            if (response is GlobalChatResponse.Failure) {
                actionFeedback = "Couldn’t deliver the action. Check Mobile Access in Programa Settings → Integrations on your computer."
            }
            store.refreshGlobalSnapshot()
            refreshOutput()
            sending = false
        }
    }

    fun sendQuickKey(key: String, liveKey: LiveTerminalKey, surface: GlobalChatSurface) {
        sending = true
        actionFeedback = null
        scope.launch {
            var delivered = false
            if (surface.prompt != null || surface.activity == MobileChatWorkspace.Activity.BLOCKED) {
                val resp = store.global(
                    GlobalChatRequest.Input(
                        workspaceID = workspaceID,
                        surfaceID = surface.id,
                        text = null,
                        key = key,
                        promptID = surface.prompt?.id
                    )
                )
                delivered = resp !is GlobalChatResponse.Failure
            }
            if (!delivered) {
                val resp = store.global(
                    GlobalChatRequest.TerminalInput(
                        workspaceID = workspaceID,
                        surfaceID = surface.id,
                        input = LiveTerminalInput.Key(liveKey),
                        id = MobileChatWire.newUuid()
                    )
                )
                delivered = resp is GlobalChatResponse.LiveTerminal
            }
            if (!delivered) {
                actionFeedback = "Couldn’t deliver the action. Check Mobile Access in Programa Settings → Integrations on your computer."
            }
            store.refreshGlobalSnapshot()
            refreshOutput()
            sending = false
        }
    }

    fun sendText(text: String, surface: GlobalChatSurface) {
        sending = true
        actionFeedback = null
        scope.launch {
            var delivered = false
            if (surface.prompt != null || surface.activity == MobileChatWorkspace.Activity.BLOCKED) {
                val resp = store.global(
                    GlobalChatRequest.Input(
                        workspaceID = workspaceID,
                        surfaceID = surface.id,
                        text = text,
                        key = "enter",
                        promptID = surface.prompt?.id
                    )
                )
                delivered = resp !is GlobalChatResponse.Failure
            }
            if (!delivered) {
                val resp = store.global(
                    GlobalChatRequest.TerminalInput(
                        workspaceID = workspaceID,
                        surfaceID = surface.id,
                        input = LiveTerminalInput.Text("$text\n"),
                        id = MobileChatWire.newUuid()
                    )
                )
                delivered = resp is GlobalChatResponse.LiveTerminal
            }
            if (!delivered) {
                val revision = uiState.globalSnapshot?.providerRevision
                if (revision != null) {
                    val resp = store.global(
                        GlobalChatRequest.Send(
                            id = MobileChatWire.newUuid(),
                            text = text,
                            workspaceID = workspaceID,
                            providerRevision = revision
                        )
                    )
                    delivered = resp is GlobalChatResponse.Snapshot
                }
            }
            if (!delivered) {
                actionFeedback = "Couldn’t deliver the action. Check Mobile Access in Programa Settings → Integrations on your computer."
            }
            store.refreshGlobalSnapshot()
            refreshOutput()
            sending = false
        }
    }

    fun submitDraft(surface: GlobalChatSurface) {
        val text = draft.trim()
        if (text.isEmpty() || sending) return
        draft = ""
        sendText(text, surface)
    }

    Scaffold(
        modifier = Modifier.imePadding(),
        topBar = {
            TopAppBar(
                title = {
                    Text(
                        text = workspace?.title ?: "Workspace",
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis
                    )
                },
                navigationIcon = {
                    IconButton(onClick = onBack) {
                        Icon(Icons.AutoMirrored.Filled.ArrowBack, contentDescription = "Back")
                    }
                },
                actions = {
                    val surface = activeSurface
                    if (surface != null && uiState.supportsLiveTerminal) {
                        IconButton(
                            onClick = { onOpenLiveTerminal(surface.id) },
                            modifier = Modifier.minimumInteractiveComponentSize()
                        ) {
                            Icon(
                                imageVector = Icons.Default.Terminal,
                                contentDescription = "Open Live Terminal",
                                tint = if (liveStreaming) {
                                    ProgramaColors.StatusWorking
                                } else {
                                    MaterialTheme.colorScheme.onSurface
                                }
                            )
                        }
                    }
                    if (surface != null && uiState.globalSnapshot?.supportsDiff == true) {
                        TextButton(onClick = { onOpenDiff(surface.id) }) {
                            Text("Changes")
                        }
                    }
                    IconButton(onClick = { scope.launch { refreshOutput() } }) {
                        Icon(Icons.Default.Refresh, contentDescription = "Refresh")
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
            if (workspace != null && workspace.surfaces.size > 1) {
                SurfaceSwitcherRow(
                    surfaces = workspace.surfaces,
                    selectedId = activeSurface?.id,
                    onSelect = { id ->
                        selectedSurfaceID = id
                        terminalText = null
                        loadError = null
                    }
                )
            }

            if (activeSurface != null) {
                StatusBanner(surface = activeSurface)
            }

            Box(
                modifier = Modifier
                    .weight(1f)
                    .fillMaxWidth()
            ) {
                when {
                    renderedOutput != null -> {
                        SelectionContainer {
                            Text(
                                text = renderedOutput,
                                fontFamily = FontFamily.Monospace,
                                fontSize = 12.sp,
                                lineHeight = 17.sp,
                                modifier = Modifier
                                    .fillMaxSize()
                                    .verticalScroll(scrollState)
                                    .padding(horizontal = 14.dp, vertical = 12.dp)
                            )
                        }
                    }
                    loadError != null -> {
                        Column(
                            modifier = Modifier
                                .fillMaxSize()
                                .padding(24.dp),
                            verticalArrangement = Arrangement.Center,
                            horizontalAlignment = Alignment.CenterHorizontally
                        ) {
                            Text(loadError!!, style = MaterialTheme.typography.titleMedium)
                            Spacer(Modifier.size(6.dp))
                            Text(
                                "Tap Refresh to try again.",
                                style = MaterialTheme.typography.bodySmall,
                                color = MaterialTheme.colorScheme.onSurfaceVariant
                            )
                        }
                    }
                    else -> {
                        CircularProgressIndicator(modifier = Modifier.align(Alignment.Center))
                    }
                }
            }

            if (activeSurface != null) {
                HorizontalDivider()
                UnblockDock(
                    surface = activeSurface,
                    terminalCutOff = terminalCutOff,
                    draft = draft,
                    onDraftChange = { draft = it },
                    sending = sending,
                    actionFeedback = actionFeedback,
                    onPermission = { prompt, allow -> sendPermission(prompt, allow, activeSurface) },
                    onPick = { prompt, number -> sendPick(prompt, number) },
                    onQuickKey = { key, liveKey -> sendQuickKey(key, liveKey, activeSurface) },
                    onQuickText = { text -> sendText(text, activeSurface) },
                    onSendDraft = { submitDraft(activeSurface) }
                )
            }
        }
    }
}

@Composable
private fun SurfaceSwitcherRow(
    surfaces: List<GlobalChatSurface>,
    selectedId: String?,
    onSelect: (String) -> Unit
) {
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .horizontalScroll(rememberScrollState())
            .padding(horizontal = 12.dp, vertical = 6.dp),
        horizontalArrangement = Arrangement.spacedBy(8.dp)
    ) {
        surfaces.forEach { surface ->
            val selected = surface.id == selectedId
            val dotColor = when {
                surface.prompt != null || surface.activity == MobileChatWorkspace.Activity.BLOCKED ->
                    ProgramaColors.StatusNeedsYou
                surface.activity == MobileChatWorkspace.Activity.WORKING ->
                    ProgramaColors.StatusWorking
                else -> MaterialTheme.colorScheme.onSurfaceVariant.copy(alpha = 0.5f)
            }
            FilterChip(
                selected = selected,
                onClick = { onSelect(surface.id) },
                leadingIcon = {
                    Box(
                        modifier = Modifier
                            .size(8.dp)
                            .clip(CircleShape)
                            .background(dotColor)
                    )
                },
                label = {
                    val seatName = surface.seatName?.trim()?.takeIf { it.isNotEmpty() }
                    val seatRole = surface.seatRole?.trim()?.takeIf { it.isNotEmpty() }
                    val chipTitle = seatName ?: surface.provider?.title ?: surface.title
                    if (seatRole != null) {
                        Column {
                            Text(
                                text = chipTitle,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis
                            )
                            Text(
                                text = seatRole,
                                style = MaterialTheme.typography.labelSmall,
                                color = MaterialTheme.colorScheme.onSurfaceVariant,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis
                            )
                        }
                    } else {
                        Text(
                            text = chipTitle,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis
                        )
                    }
                }
            )
        }
    }
}

@Composable
private fun StatusBanner(surface: GlobalChatSurface) {
    val prompt = surface.prompt
    when {
        prompt != null -> {
            Column(
                modifier = Modifier
                    .fillMaxWidth()
                    .background(ProgramaColors.StatusNeedsYou.copy(alpha = 0.14f))
                    .padding(horizontal = 16.dp, vertical = 10.dp),
                verticalArrangement = Arrangement.spacedBy(4.dp)
            ) {
                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(6.dp)
                ) {
                    Icon(
                        Icons.Default.ErrorOutline,
                        contentDescription = null,
                        tint = ProgramaColors.StatusNeedsYou,
                        modifier = Modifier.size(16.dp)
                    )
                    Text(
                        text = if (prompt.kind == GlobalChatPrompt.Kind.PERMISSION) {
                            "Waiting for permission"
                        } else {
                            "Waiting for your answer"
                        },
                        style = MaterialTheme.typography.labelMedium,
                        fontWeight = FontWeight.SemiBold,
                        color = ProgramaColors.StatusNeedsYou
                    )
                }
                Text(
                    text = prompt.text,
                    style = MaterialTheme.typography.bodySmall
                )
            }
        }
        surface.activity == MobileChatWorkspace.Activity.WORKING -> {
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .background(ProgramaColors.StatusWorking.copy(alpha = 0.10f))
                    .padding(horizontal = 16.dp, vertical = 8.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(8.dp)
            ) {
                CircularProgressIndicator(
                    modifier = Modifier.size(14.dp),
                    strokeWidth = 2.dp,
                    color = ProgramaColors.StatusWorking
                )
                val seatName = surface.seatName?.trim()?.takeIf { it.isNotEmpty() }
                val activeLabel = when {
                    seatName != null && surface.provider != null -> "$seatName · ${surface.provider.title}"
                    seatName != null -> seatName
                    else -> surface.provider?.title
                }
                Text(
                    text = activeLabel?.let { "$it is working" } ?: "Agent is working",
                    style = MaterialTheme.typography.labelMedium,
                    color = MaterialTheme.colorScheme.onSurfaceVariant
                )
            }
        }
    }
}

@Composable
private fun UnblockDock(
    surface: GlobalChatSurface,
    terminalCutOff: Boolean,
    draft: String,
    onDraftChange: (String) -> Unit,
    sending: Boolean,
    actionFeedback: String?,
    onPermission: (GlobalChatPrompt, Boolean) -> Unit,
    onPick: (GlobalChatPrompt, Int) -> Unit,
    onQuickKey: (String, LiveTerminalKey) -> Unit,
    onQuickText: (String) -> Unit,
    onSendDraft: () -> Unit
) {
    Surface(tonalElevation = 2.dp) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .padding(horizontal = 12.dp, vertical = 10.dp),
            verticalArrangement = Arrangement.spacedBy(8.dp)
        ) {
            if (actionFeedback != null) {
                Text(
                    text = actionFeedback,
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.error
                )
            }

            val prompt = surface.prompt
            if (prompt != null) {
                when {
                    prompt.kind == GlobalChatPrompt.Kind.PERMISSION -> {
                        Row(
                            modifier = Modifier.fillMaxWidth(),
                            horizontalArrangement = Arrangement.spacedBy(10.dp)
                        ) {
                            OutlinedButton(
                                onClick = { onPermission(prompt, false) },
                                enabled = !sending,
                                modifier = Modifier.weight(1f)
                            ) {
                                Text("Deny")
                            }
                            Button(
                                onClick = { onPermission(prompt, true) },
                                enabled = !sending,
                                modifier = Modifier.weight(1f)
                            ) {
                                Text(
                                    if (!terminalCutOff && prompt.reportsWholeCommand) {
                                        "Allow"
                                    } else {
                                        "Allow (Enter)"
                                    }
                                )
                            }
                        }
                    }
                    prompt.kind == GlobalChatPrompt.Kind.QUESTION && !prompt.optionLabels.isNullOrEmpty() -> {
                        Row(
                            modifier = Modifier
                                .fillMaxWidth()
                                .horizontalScroll(rememberScrollState()),
                            horizontalArrangement = Arrangement.spacedBy(8.dp)
                        ) {
                            prompt.optionLabels.forEachIndexed { idx, label ->
                                Button(
                                    onClick = { onPick(prompt, idx + 1) },
                                    enabled = !sending,
                                    contentPadding = PaddingValues(horizontal = 12.dp, vertical = 6.dp)
                                ) {
                                    Text("${idx + 1}. $label")
                                }
                            }
                        }
                    }
                }
            }

            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .horizontalScroll(rememberScrollState()),
                horizontalArrangement = Arrangement.spacedBy(8.dp)
            ) {
                QuickKeyChip("Enter ⏎", enabled = !sending) { onQuickKey("enter", LiveTerminalKey.ENTER) }
                QuickKeyChip("Yes", enabled = !sending) { onQuickText("y") }
                QuickKeyChip("No", enabled = !sending) { onQuickText("n") }
                QuickKeyChip("Esc", enabled = !sending) { onQuickKey("escape", LiveTerminalKey.ESCAPE) }
                QuickKeyChip("Ctrl-C", enabled = !sending) { onQuickKey("ctrl-c", LiveTerminalKey.CTRL_C) }
            }

            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(8.dp)
            ) {
                OutlinedTextField(
                    value = draft,
                    onValueChange = onDraftChange,
                    placeholder = { Text("Reply or tell agent what to do…") },
                    maxLines = 4,
                    keyboardOptions = KeyboardOptions(imeAction = ImeAction.Send),
                    keyboardActions = KeyboardActions(onSend = { onSendDraft() }),
                    modifier = Modifier.weight(1f)
                )
                IconButton(
                    onClick = onSendDraft,
                    enabled = !sending && draft.trim().isNotEmpty()
                ) {
                    Icon(Icons.AutoMirrored.Filled.Send, contentDescription = "Send")
                }
            }
        }
    }
}

@Composable
private fun QuickKeyChip(
    label: String,
    enabled: Boolean,
    onClick: () -> Unit
) {
    OutlinedButton(
        onClick = onClick,
        enabled = enabled,
        contentPadding = PaddingValues(horizontal = 12.dp, vertical = 4.dp),
        modifier = Modifier.minimumInteractiveComponentSize()
    ) {
        Text(label, style = MaterialTheme.typography.labelMedium)
    }
}

private fun resolveActiveSurface(
    workspace: GlobalChatWorkspace?,
    selectedSurfaceID: String?,
    initialSurfaceID: String?
): GlobalChatSurface? {
    if (workspace == null) return null
    if (selectedSurfaceID != null) {
        workspace.surfaces.firstOrNull { it.id == selectedSurfaceID }?.let { return it }
    }
    if (initialSurfaceID != null) {
        workspace.surfaces.firstOrNull { it.id == initialSurfaceID }?.let { return it }
    }
    return workspace.surfaces.firstOrNull { it.prompt != null }
        ?: workspace.surfaces.firstOrNull { it.activity == MobileChatWorkspace.Activity.BLOCKED }
        ?: workspace.surfaces.firstOrNull { it.provider != null }
        ?: workspace.surfaces.firstOrNull()
}
