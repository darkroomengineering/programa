package com.darkroom.programa.ui

import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.Send
import androidx.compose.material.icons.filled.Keyboard
import androidx.compose.material.icons.filled.KeyboardHide
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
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
import androidx.compose.ui.platform.LocalClipboardManager
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.unit.dp
import com.darkroom.programa.store.CompanionStore
import com.darkroom.programa.wire.LiveTerminalInput
import com.darkroom.programa.wire.LiveTerminalKey
import com.darkroom.programa.wire.RemoteSurface
import com.darkroom.programa.wire.WorkspaceResponse

private val KeyPadding = PaddingValues(horizontal = 12.dp, vertical = 4.dp)

/**
 * Everything the owner can send to one terminal: the waiting prompt's answers up top, then a reply bar, and an
 * optional row of terminal keys. Rendered only when the device may control workspaces.
 */
@Composable
fun TerminalDock(
    store: CompanionStore,
    workspaceID: String,
    surface: RemoteSurface,
    screenCutOff: Boolean,
    runner: WorkspaceActionRunner
) {
    val clipboard = LocalClipboardManager.current
    var draft by rememberSaveable(surface.id) { mutableStateOf("") }
    var keysOpen by rememberSaveable { mutableStateOf(false) }
    var ctrlArmed by remember(surface.id) { mutableStateOf(false) }
    val inputKey = "input-${surface.id}"
    val busy = runner.isBusy(inputKey)
    val prompt = surface.prompt

    fun send(input: LiveTerminalInput, promptID: String? = null, onFailed: () -> Unit = {}) {
        if (!input.isAcceptable) return
        runner.run(inputKey, onResult = { if (it is WorkspaceResponse.Failure) onFailed() }) {
            store.sendWorkspaceInput(workspaceID, surface.id, input, promptID)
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
        if (prompt != null) {
            Text(
                text = prompt.command ?: prompt.text,
                style = MaterialTheme.typography.bodyMedium,
                fontWeight = FontWeight.SemiBold,
                maxLines = 3
            )
            PromptActions(
                prompt = prompt,
                enabled = !runner.isBusy(prompt.id),
                onAnswer = { allow ->
                    // A cut-off screen can't confirm the reported command, so Allow types Enter on what's visible.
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
            OutlinedTextField(
                value = draft,
                onValueChange = { draft = it },
                placeholder = { Text(if (ctrlArmed) "Letter for Ctrl+key" else "Reply to the terminal") },
                singleLine = true,
                keyboardOptions = KeyboardOptions(autoCorrectEnabled = false, imeAction = ImeAction.Send),
                keyboardActions = KeyboardActions(onSend = { submit(withEnter = true) }),
                modifier = Modifier.weight(1f)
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
