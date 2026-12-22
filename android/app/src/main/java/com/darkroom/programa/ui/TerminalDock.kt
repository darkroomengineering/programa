package com.darkroom.programa.ui

import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.ScrollState
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.Send
import androidx.compose.material.icons.automirrored.filled.Subject
import androidx.compose.material.icons.filled.ExpandLess
import androidx.compose.material.icons.filled.ExpandMore
import androidx.compose.material.icons.filled.GridView
import androidx.compose.material.icons.filled.Keyboard
import androidx.compose.material.icons.filled.KeyboardHide
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.minimumInteractiveComponentSize
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.platform.LocalClipboardManager
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.darkroom.programa.store.CompanionStore
import com.darkroom.programa.wire.GlobalChatPrompt
import com.darkroom.programa.wire.LiveTerminalInput
import com.darkroom.programa.wire.LiveTerminalKey
import com.darkroom.programa.wire.RemoteSurface
import com.darkroom.programa.wire.WorkspaceResponse
import kotlinx.coroutines.delay

private val KeyPadding = PaddingValues(horizontal = 12.dp, vertical = 4.dp)

@Composable
fun TerminalDock(
    store: CompanionStore,
    workspaceID: String,
    surface: RemoteSurface,
    detectedChoice: DetectedTerminalPrompt?,
    screenCutOff: Boolean,
    readerMode: Boolean,
    onToggleReaderMode: () -> Unit,
    onAdjustFontSize: (Float) -> Unit,
    runner: WorkspaceActionRunner
) {
    val clipboard = LocalClipboardManager.current
    val focusRequester = remember { FocusRequester() }
    var draft by rememberSaveable(surface.id) { mutableStateOf("") }
    var keysOpen by rememberSaveable { mutableStateOf(false) }
    var ctrlArmed by remember(surface.id) { mutableStateOf(false) }
    var collapsedSignature by remember(surface.id) { mutableStateOf<String?>(null) }
    val inputKey = "input-${surface.id}"
    val busy = runner.isBusy(inputKey)
    val prompt = surface.prompt
    val choiceSignature = detectedChoice?.options?.joinToString("|") { it.id }
    val showingChoices = detectedChoice != null && collapsedSignature != choiceSignature

    fun send(input: LiveTerminalInput, promptID: String? = null, onFailed: () -> Unit = {}) {
        if (!input.isAcceptable) return
        runner.run(inputKey, onResult = { if (it is WorkspaceResponse.Failure) onFailed() }) {
            store.sendWorkspaceInput(workspaceID, surface.id, input, promptID)
        }
    }

    fun sendSequence(inputs: List<LiveTerminalInput>) {
        if (inputs.isEmpty()) return
        runner.run(inputKey) {
            var last: WorkspaceResponse = WorkspaceResponse.InputDelivered
            for ((idx, item) in inputs.withIndex()) {
                last = store.sendWorkspaceInput(workspaceID, surface.id, item, surface.prompt?.id)
                if (last is WorkspaceResponse.Failure) break
                if (idx + 1 < inputs.size) delay(35)
            }
            last
        }
    }

    fun executeOption(option: DetectedTerminalOption) {
        when (val action = option.action) {
            is TerminalChoiceAction.HookPick -> {
                runner.run(action.promptID) { store.pickPrompt(action.promptID, action.number) }
            }
            is TerminalChoiceAction.CursorDelta -> {
                val keys = buildList {
                    if (action.delta > 0) repeat(action.delta) { add(LiveTerminalInput.Key(LiveTerminalKey.DOWN)) }
                    else if (action.delta < 0) repeat(-action.delta) { add(LiveTerminalInput.Key(LiveTerminalKey.UP)) }
                    add(LiveTerminalInput.Key(LiveTerminalKey.ENTER))
                }
                sendSequence(keys)
            }
            is TerminalChoiceAction.Text -> send(LiveTerminalInput.Text(action.value))
            is TerminalChoiceAction.FocusReply -> {
                val delta = action.cursorDelta
                if (delta != null && delta != 0) {
                    val step = if (delta > 0) LiveTerminalInput.Key(LiveTerminalKey.DOWN) else LiveTerminalInput.Key(LiveTerminalKey.UP)
                    sendSequence(List(kotlin.math.abs(delta)) { step })
                }
                focusRequester.requestFocus()
            }
        }
    }

    fun submit(withEnter: Boolean) {
        val text = draft
        if (ctrlArmed) {
            ctrlArmed = false
            draft = ""
            text.lowercase().firstOrNull { it in 'a'..'z' }?.let { send(LiveTerminalInput.Control(it.toString())) }
            return
        }
        if (text.isEmpty()) {
            if (withEnter) send(LiveTerminalInput.Key(LiveTerminalKey.ENTER))
            return
        }
        draft = ""
        send(LiveTerminalInput.Text(if (withEnter) "$text\r" else text)) { if (draft.isEmpty()) draft = text }
    }

    fun key(key: LiveTerminalKey) {
        ctrlArmed = false
        send(LiveTerminalInput.Key(key))
    }

    Column(
        modifier = Modifier
            .fillMaxWidth()
            .padding(horizontal = 12.dp, vertical = 8.dp),
        verticalArrangement = Arrangement.spacedBy(8.dp)
    ) {
        if (prompt != null && prompt.kind == GlobalChatPrompt.Kind.PERMISSION) {
            // A long command scrolls with its buttons after it, so Allow follows all of it. The weight leaves
            // room for the keys and the reply field.
            Column(
                modifier = Modifier
                    .weight(1f, fill = false)
                    .heightIn(max = LocalConfiguration.current.screenHeightDp.dp / 2)
                    .verticalScroll(remember(prompt.id) { ScrollState(0) }),
                verticalArrangement = Arrangement.spacedBy(8.dp)
            ) {
                Text(
                    text = prompt.command ?: prompt.text,
                    style = MaterialTheme.typography.bodyMedium,
                    fontWeight = FontWeight.SemiBold
                )
                PromptActions(
                    prompt = prompt,
                    enabled = !runner.isBusy(prompt.id),
                    onAnswer = { allow ->
                        if (allow && screenCutOff) {
                            send(LiveTerminalInput.Key(LiveTerminalKey.ENTER), promptID = prompt.id)
                        } else {
                            runner.run(prompt.id) { store.answerPrompt(prompt.id, allow) }
                        }
                    },
                    onPick = { number -> runner.run(prompt.id) { store.pickPrompt(prompt.id, number) } },
                    onAllowUnverified = { send(LiveTerminalInput.Key(LiveTerminalKey.ENTER), promptID = prompt.id) },
                    unverifiedAllowLabel = "Allow (Enter)"
                )
            }
        } else if (detectedChoice != null && showingChoices) {
            ChoicePickerCard(
                prompt = detectedChoice,
                enabled = !busy,
                onSelect = ::executeOption,
                onEscape = { key(LiveTerminalKey.ESCAPE) },
                onCollapse = { collapsedSignature = choiceSignature }
            )
        } else if (detectedChoice != null) {
            Surface(
                onClick = { collapsedSignature = null },
                shape = RoundedCornerShape(999.dp),
                color = MaterialTheme.colorScheme.secondaryContainer,
                modifier = Modifier.fillMaxWidth()
            ) {
                Row(
                    modifier = Modifier.padding(horizontal = 14.dp, vertical = 8.dp),
                    verticalAlignment = Alignment.CenterVertically
                ) {
                    Text(
                        "Show ${detectedChoice.options.size} detected options",
                        style = MaterialTheme.typography.labelLarge,
                        color = MaterialTheme.colorScheme.onSecondaryContainer
                    )
                    Spacer(Modifier.weight(1f))
                    Icon(Icons.Default.ExpandLess, contentDescription = "Show options")
                }
            }
        }

        if (keysOpen) {
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .horizontalScroll(rememberScrollState()),
                horizontalArrangement = Arrangement.spacedBy(6.dp),
                verticalAlignment = Alignment.CenterVertically
            ) {
                KeyButton("Esc", "Escape", !busy) { key(LiveTerminalKey.ESCAPE) }
                KeyButton("Tab", "Tab", !busy) { key(LiveTerminalKey.TAB) }
                Button(
                    onClick = { ctrlArmed = !ctrlArmed },
                    colors = if (ctrlArmed) ButtonDefaults.buttonColors() else ButtonDefaults.filledTonalButtonColors(),
                    contentPadding = KeyPadding,
                    modifier = Modifier
                        .minimumInteractiveComponentSize()
                        .semantics { contentDescription = if (ctrlArmed) "Control, on" else "Control" }
                ) { Text("Ctrl", style = MaterialTheme.typography.labelMedium) }
                KeyButton("←", "Left arrow", !busy) { key(LiveTerminalKey.LEFT) }
                KeyButton("↓", "Down arrow", !busy) { key(LiveTerminalKey.DOWN) }
                KeyButton("↑", "Up arrow", !busy) { key(LiveTerminalKey.UP) }
                KeyButton("→", "Right arrow", !busy) { key(LiveTerminalKey.RIGHT) }
                KeyButton("Ctrl-C", "Interrupt", !busy) { key(LiveTerminalKey.CTRL_C) }
                KeyButton("⌫", "Backspace", !busy) { key(LiveTerminalKey.BACKSPACE) }
                KeyButton("⏎", "Enter", !busy) { key(LiveTerminalKey.ENTER) }
                KeyButton("A-", "Smaller text", true) { onAdjustFontSize(-1.5f) }
                KeyButton("A+", "Larger text", true) { onAdjustFontSize(1.5f) }
                KeyButton("Paste", "Paste from clipboard", !busy) {
                    clipboard.getText()?.text?.takeIf { it.isNotEmpty() }?.let { send(LiveTerminalInput.Paste(it)) }
                }
            }
        }

        Row(
            modifier = Modifier.fillMaxWidth(),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(4.dp)
        ) {
            IconButton(onClick = { keysOpen = !keysOpen }) {
                Icon(
                    if (keysOpen) Icons.Default.KeyboardHide else Icons.Default.Keyboard,
                    contentDescription = if (keysOpen) "Hide Terminal Keys" else "Show Terminal Keys"
                )
            }
            IconButton(onClick = onToggleReaderMode) {
                Icon(
                    if (readerMode) Icons.AutoMirrored.Filled.Subject else Icons.Default.GridView,
                    contentDescription = if (readerMode) "Switch to Raw Terminal" else "Switch to Reader View"
                )
            }
            OutlinedTextField(
                value = draft,
                onValueChange = { draft = it },
                placeholder = {
                    Text(
                        when {
                            ctrlArmed -> "Letter for Ctrl+key"
                            showingChoices -> "Or type a custom reply…"
                            else -> "Reply or type to terminal…"
                        }
                    )
                },
                singleLine = true,
                keyboardOptions = KeyboardOptions(autoCorrectEnabled = false, imeAction = ImeAction.Send),
                keyboardActions = KeyboardActions(onSend = { submit(withEnter = true) }),
                modifier = Modifier
                    .weight(1f)
                    .focusRequester(focusRequester)
            )
            if (draft.isNotEmpty() && !ctrlArmed) {
                TextButton(onClick = { submit(withEnter = false) }, enabled = !busy) { Text("Type") }
            }
            IconButton(onClick = { submit(withEnter = true) }, enabled = !busy) {
                Icon(Icons.AutoMirrored.Filled.Send, contentDescription = "Send")
            }
        }
    }
}

@Composable
private fun ChoicePickerCard(
    prompt: DetectedTerminalPrompt,
    enabled: Boolean,
    onSelect: (DetectedTerminalOption) -> Unit,
    onEscape: () -> Unit,
    onCollapse: () -> Unit
) {
    Surface(
        shape = RoundedCornerShape(14.dp),
        color = MaterialTheme.colorScheme.surfaceVariant.copy(alpha = 0.65f),
        border = BorderStroke(1.dp, MaterialTheme.colorScheme.outlineVariant),
        modifier = Modifier.fillMaxWidth()
    ) {
        Column(
            modifier = Modifier.padding(10.dp),
            verticalArrangement = Arrangement.spacedBy(6.dp)
        ) {
            Row(
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(6.dp)
            ) {
                Text(
                    text = prompt.question ?: "Choose an option",
                    style = MaterialTheme.typography.labelLarge,
                    fontWeight = FontWeight.SemiBold,
                    maxLines = 2,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.weight(1f)
                )
                if (prompt.supportsEscapeCancel) {
                    TextButton(onClick = onEscape, enabled = enabled, contentPadding = PaddingValues(horizontal = 8.dp, vertical = 2.dp)) {
                        Text("Esc", style = MaterialTheme.typography.labelMedium)
                    }
                }
                IconButton(onClick = onCollapse, modifier = Modifier.size(32.dp)) {
                    Icon(Icons.Default.ExpandMore, contentDescription = "Hide Options")
                }
            }

            if (prompt.source == DetectedPromptSource.SCREEN_CONFIRMATION && prompt.options.size == 2) {
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp), modifier = Modifier.fillMaxWidth()) {
                    prompt.options.forEach { option ->
                        ChoiceOptionButton(option, enabled, onSelect, Modifier.weight(1f))
                    }
                }
            } else {
                Column(
                    modifier = Modifier
                        .fillMaxWidth()
                        .heightIn(max = 200.dp)
                        .verticalScroll(rememberScrollState()),
                    verticalArrangement = Arrangement.spacedBy(6.dp)
                ) {
                    prompt.options.forEach { option ->
                        ChoiceOptionButton(option, enabled, onSelect, Modifier.fillMaxWidth())
                    }
                }
            }
        }
    }
}

@Composable
private fun ChoiceOptionButton(
    option: DetectedTerminalOption,
    enabled: Boolean,
    onSelect: (DetectedTerminalOption) -> Unit,
    modifier: Modifier = Modifier
) {
    val container = if (option.isHighlighted) {
        MaterialTheme.colorScheme.primaryContainer
    } else {
        MaterialTheme.colorScheme.surface
    }
    val border = if (option.isHighlighted) {
        BorderStroke(1.5.dp, MaterialTheme.colorScheme.primary)
    } else {
        BorderStroke(1.dp, MaterialTheme.colorScheme.outlineVariant)
    }
    Surface(
        onClick = { onSelect(option) },
        enabled = enabled,
        shape = RoundedCornerShape(10.dp),
        color = container,
        border = border,
        modifier = modifier.minimumInteractiveComponentSize()
    ) {
        Row(
            modifier = Modifier.padding(horizontal = 12.dp, vertical = 9.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(10.dp)
        ) {
            if (option.badge != null) {
                Surface(
                    shape = CircleShape,
                    color = if (option.isHighlighted) MaterialTheme.colorScheme.primary else MaterialTheme.colorScheme.secondaryContainer,
                    modifier = Modifier.size(24.dp)
                ) {
                    Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.Center) {
                        Text(
                            option.badge,
                            style = MaterialTheme.typography.labelMedium,
                            fontWeight = FontWeight.Bold,
                            color = if (option.isHighlighted) MaterialTheme.colorScheme.onPrimary else MaterialTheme.colorScheme.onSecondaryContainer
                        )
                    }
                }
            }
            Column(modifier = Modifier.weight(1f)) {
                Text(
                    option.title,
                    style = MaterialTheme.typography.bodyMedium,
                    fontWeight = if (option.isHighlighted) FontWeight.SemiBold else FontWeight.Medium,
                    maxLines = 2,
                    overflow = TextOverflow.Ellipsis
                )
                if (!option.detail.isNullOrBlank()) {
                    Text(
                        option.detail,
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                        maxLines = 2,
                        overflow = TextOverflow.Ellipsis
                    )
                }
            }
        }
    }
}

@Composable
private fun KeyButton(label: String, description: String, enabled: Boolean, onClick: () -> Unit) {
    OutlinedButton(
        onClick = onClick,
        enabled = enabled,
        contentPadding = KeyPadding,
        modifier = Modifier
            .minimumInteractiveComponentSize()
            .semantics { contentDescription = description }
    ) {
        Text(label, style = MaterialTheme.typography.labelMedium)
    }
}
