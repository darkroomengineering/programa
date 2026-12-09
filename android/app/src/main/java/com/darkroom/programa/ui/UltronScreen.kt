package com.darkroom.programa.ui

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.Send
import androidx.compose.material.icons.filled.MoreVert
import androidx.compose.material.icons.filled.Refresh
import androidx.compose.material.icons.filled.Stop
import androidx.compose.material.icons.outlined.Settings
import androidx.compose.material3.Button
import androidx.compose.material3.Card
import androidx.compose.material3.CardDefaults
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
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
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.unit.dp
import com.darkroom.programa.store.CompanionStore
import com.darkroom.programa.store.CompanionUiState
import com.darkroom.programa.transport.PairedMac
import com.darkroom.programa.wire.GlobalChatCard
import com.darkroom.programa.wire.GlobalChatIdentity
import com.darkroom.programa.wire.GlobalChatMessage
import com.darkroom.programa.wire.GlobalChatPersona
import com.darkroom.programa.wire.GlobalChatRequest
import com.darkroom.programa.wire.GlobalChatTaskProposal
import com.darkroom.programa.wire.MobileChatWire
import kotlinx.coroutines.launch

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun UltronScreen(
    store: CompanionStore,
    uiState: CompanionUiState,
    mac: PairedMac,
    onOpenSettings: () -> Unit,
    onForgetMac: () -> Unit
) {
    val scope = rememberCoroutineScope()
    val snapshot = uiState.globalSnapshot
    val identity = snapshot?.identity ?: GlobalChatIdentity.STANDARD
    val persona = snapshot?.persona ?: GlobalChatPersona.OVERSEER
    val listState = rememberLazyListState()

    var draft by remember { mutableStateOf("") }
    var sending by remember { mutableStateOf(false) }
    var menuExpanded by remember { mutableStateOf(false) }

    LaunchedEffect(snapshot == null) {
        if (snapshot == null) {
            store.refreshGlobalSnapshot()
        }
    }

    val messages = snapshot?.messages.orEmpty()
    val pendingCards = remember(snapshot?.cards) {
        snapshot?.cards.orEmpty().filter {
            it.state.isPending && it.content !is GlobalChatCard.Content.Unsupported
        }
    }

    LaunchedEffect(messages.size, pendingCards.size) {
        val total = messages.size + pendingCards.size
        if (total > 0) {
            listState.animateScrollToItem(total - 1)
        }
    }

    fun sendMessage() {
        val text = draft.trim()
        val revision = snapshot?.providerRevision ?: return
        if (text.isEmpty() || sending) return
        draft = ""
        sending = true
        scope.launch {
            store.global(
                GlobalChatRequest.Send(
                    id = MobileChatWire.newUuid(),
                    text = text,
                    workspaceID = null,
                    providerRevision = revision
                )
            )
            sending = false
        }
    }

    Scaffold(
        modifier = Modifier.imePadding(),
        topBar = {
            TopAppBar(
                title = {
                    val label = if (identity.emoji.isNotEmpty()) "${identity.emoji} ${identity.name}" else "Ultron"
                    Text(label)
                },
                actions = {
                    IconButton(
                        onClick = onOpenSettings,
                        modifier = Modifier.minimumInteractiveComponentSize()
                    ) {
                        Icon(Icons.Outlined.Settings, contentDescription = "Settings")
                    }
                    Box {
                        IconButton(
                            onClick = { menuExpanded = true },
                            modifier = Modifier.minimumInteractiveComponentSize()
                        ) {
                            Icon(Icons.Default.MoreVert, contentDescription = mac.name)
                        }
                        DropdownMenu(
                            expanded = menuExpanded,
                            onDismissRequest = { menuExpanded = false }
                        ) {
                            DropdownMenuItem(
                                text = { Text("Refresh") },
                                leadingIcon = { Icon(Icons.Default.Refresh, contentDescription = null) },
                                onClick = {
                                    menuExpanded = false
                                    scope.launch { store.refreshGlobalSnapshot() }
                                }
                            )
                            if (snapshot?.supportsClear == true) {
                                DropdownMenuItem(
                                    text = { Text("Clear Chat") },
                                    onClick = {
                                        menuExpanded = false
                                        scope.launch {
                                            store.global(GlobalChatRequest.Clear(id = MobileChatWire.newUuid()))
                                        }
                                    }
                                )
                            }
                            DropdownMenuItem(
                                text = { Text("Forget ${mac.name}…", color = MaterialTheme.colorScheme.error) },
                                onClick = {
                                    menuExpanded = false
                                    onForgetMac()
                                }
                            )
                        }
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
                when {
                    snapshot == null -> {
                        CircularProgressIndicator(modifier = Modifier.align(Alignment.Center))
                    }
                    messages.isEmpty() && pendingCards.isEmpty() -> {
                        Column(
                            modifier = Modifier
                                .align(Alignment.Center)
                                .padding(horizontal = 32.dp),
                            horizontalAlignment = Alignment.CenterHorizontally,
                            verticalArrangement = Arrangement.spacedBy(8.dp)
                        ) {
                            Text(
                                text = persona.emptyTitle(identity.name),
                                style = MaterialTheme.typography.headlineSmall
                            )
                            Text(
                                text = persona.emptySubtitle,
                                style = MaterialTheme.typography.bodyMedium,
                                color = MaterialTheme.colorScheme.onSurfaceVariant
                            )
                        }
                    }
                    else -> {
                        LazyColumn(
                            state = listState,
                            modifier = Modifier.fillMaxSize(),
                            contentPadding = PaddingValues(horizontal = 16.dp, vertical = 12.dp),
                            verticalArrangement = Arrangement.spacedBy(10.dp)
                        ) {
                            items(messages, key = { it.id }) { message ->
                                ChatMessageBubble(message)
                            }
                            items(pendingCards, key = { "card-${it.id}" }) { card ->
                                PendingCardView(
                                    card = card,
                                    onAction = { req ->
                                        scope.launch { store.global(req) }
                                    }
                                )
                            }
                        }
                    }
                }
            }

            HorizontalDivider()
            Surface(tonalElevation = 2.dp) {
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(horizontal = 12.dp, vertical = 8.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(8.dp)
                ) {
                    OutlinedTextField(
                        value = draft,
                        onValueChange = { draft = it },
                        placeholder = { Text(persona.composerPlaceholder(identity.name)) },
                        maxLines = 4,
                        keyboardOptions = KeyboardOptions(imeAction = ImeAction.Send),
                        keyboardActions = KeyboardActions(onSend = { sendMessage() }),
                        modifier = Modifier.weight(1f)
                    )
                    val runningTurn = snapshot?.runningTurn
                    if (runningTurn != null) {
                        IconButton(
                            onClick = {
                                scope.launch {
                                    store.global(GlobalChatRequest.Stop(turnID = runningTurn))
                                }
                            }
                        ) {
                            Icon(Icons.Default.Stop, contentDescription = "Stop")
                        }
                    } else {
                        IconButton(
                            onClick = { sendMessage() },
                            enabled = !sending && draft.trim().isNotEmpty() && snapshot != null
                        ) {
                            Icon(Icons.AutoMirrored.Filled.Send, contentDescription = "Send")
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun ChatMessageBubble(message: GlobalChatMessage) {
    when (message.role) {
        GlobalChatMessage.Role.USER -> {
            Row(modifier = Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.End) {
                Surface(
                    color = MaterialTheme.colorScheme.primary,
                    contentColor = MaterialTheme.colorScheme.onPrimary,
                    shape = RoundedCornerShape(16.dp),
                    modifier = Modifier.widthIn(max = 300.dp)
                ) {
                    Text(
                        text = message.text,
                        style = MaterialTheme.typography.bodyMedium,
                        modifier = Modifier.padding(horizontal = 14.dp, vertical = 10.dp)
                    )
                }
            }
        }
        GlobalChatMessage.Role.ASSISTANT -> {
            Row(modifier = Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.Start) {
                Surface(
                    color = MaterialTheme.colorScheme.surfaceVariant,
                    contentColor = MaterialTheme.colorScheme.onSurfaceVariant,
                    shape = RoundedCornerShape(16.dp),
                    modifier = Modifier.widthIn(max = 320.dp)
                ) {
                    Text(
                        text = message.text,
                        style = MaterialTheme.typography.bodyMedium,
                        modifier = Modifier.padding(horizontal = 14.dp, vertical = 10.dp)
                    )
                }
            }
        }
        GlobalChatMessage.Role.ACTIVITY -> {
            Box(modifier = Modifier.fillMaxWidth(), contentAlignment = Alignment.Center) {
                Text(
                    text = message.text,
                    style = MaterialTheme.typography.labelSmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant
                )
            }
        }
    }
}

@Composable
private fun PendingCardView(
    card: GlobalChatCard,
    onAction: (GlobalChatRequest) -> Unit
) {
    Card(
        modifier = Modifier.fillMaxWidth(),
        colors = CardDefaults.cardColors(containerColor = MaterialTheme.colorScheme.secondaryContainer)
    ) {
        Column(
            modifier = Modifier.padding(14.dp),
            verticalArrangement = Arrangement.spacedBy(8.dp)
        ) {
            when (val content = card.content) {
                is GlobalChatCard.Content.FollowUp -> {
                    Text(
                        text = content.action.workspaceTitle,
                        style = MaterialTheme.typography.titleSmall,
                        fontWeight = FontWeight.SemiBold
                    )
                    Text(text = content.action.text, style = MaterialTheme.typography.bodyMedium)
                    Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        OutlinedButton(onClick = { onAction(GlobalChatRequest.Dismiss(content.action.id)) }) {
                            Text("Don't Send")
                        }
                        Button(onClick = { onAction(GlobalChatRequest.Deliver(content.action.id)) }) {
                            Text("Send")
                        }
                    }
                }
                is GlobalChatCard.Content.Task -> {
                    val proposal = content.proposal
                    Text(
                        text = "${proposal.repositoryName} · ${proposal.title}",
                        style = MaterialTheme.typography.titleSmall,
                        fontWeight = FontWeight.SemiBold
                    )
                    Text(text = proposal.prompt, style = MaterialTheme.typography.bodyMedium)
                    Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        OutlinedButton(onClick = { onAction(GlobalChatRequest.Dismiss(proposal.id)) }) {
                            Text("Cancel")
                        }
                        if (proposal.source !is GlobalChatTaskProposal.Source.Unsupported) {
                            Button(
                                onClick = {
                                    onAction(GlobalChatRequest.StartTask(proposal.id, proposal.source))
                                }
                            ) {
                                Text("Start")
                            }
                        }
                    }
                }
                is GlobalChatCard.Content.Ship -> {
                    Text(
                        text = "${content.ship.workspaceTitle} · ${content.ship.label}",
                        style = MaterialTheme.typography.titleSmall,
                        fontWeight = FontWeight.SemiBold
                    )
                    Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        OutlinedButton(onClick = { onAction(GlobalChatRequest.Dismiss(card.id)) }) {
                            Text("Hold")
                        }
                        Button(onClick = { onAction(GlobalChatRequest.Deliver(card.id)) }) {
                            Text("Ship")
                        }
                    }
                }
                is GlobalChatCard.Content.Ask -> {
                    Text(
                        text = content.ask.workspaceTitle,
                        style = MaterialTheme.typography.titleSmall,
                        fontWeight = FontWeight.SemiBold
                    )
                    Text(text = content.ask.question, style = MaterialTheme.typography.bodyMedium)
                    Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
                        content.ask.options.forEachIndexed { idx, option ->
                            OutlinedButton(
                                onClick = { onAction(GlobalChatRequest.Choose(card.id, idx)) },
                                modifier = Modifier.fillMaxWidth()
                            ) {
                                Text(option)
                            }
                        }
                    }
                }
                GlobalChatCard.Content.Unsupported -> Unit
            }
        }
    }
}
