package com.darkroom.programa.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.ArrowDownward
import androidx.compose.material.icons.filled.Lock
import androidx.compose.material.icons.filled.Terminal
import androidx.compose.material3.Button
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.SmallFloatingActionButton
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.minimumInteractiveComponentSize
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextDecoration
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.repeatOnLifecycle
import com.darkroom.programa.store.CompanionStore
import com.darkroom.programa.wire.GlobalChatTerminal
import com.darkroom.programa.wire.LiveTerminalEnd
import com.darkroom.programa.wire.LiveTerminalFrame
import com.darkroom.programa.wire.LiveTerminalStyledScreen
import com.darkroom.programa.wire.RemoteSurface
import com.darkroom.programa.wire.WorkspaceIssue
import com.darkroom.programa.wire.WorkspaceRequest
import com.darkroom.programa.wire.WorkspaceResponse
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch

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

private val DefaultCanvasBg = Color(0xFF0F1117)
private val DefaultCanvasFg = Color(0xFFE6EDF3)
private val DiffGreen = Color(0xFF3FB950)
private val DiffRed = Color(0xFFF85149)
private val AccentBlue = Color(0xFF79C0FF)
private val WarnAmber = Color(0xFFE5AD4C)
private val SubtleMuted = Color(0xFF7C8694)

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
    var styled by remember(surface.id) { mutableStateOf<LiveTerminalStyledScreen?>(null) }
    var cutOff by remember(surface.id) { mutableStateOf(true) }
    var restart by remember(surface.id) { mutableIntStateOf(0) }
    var readerMode by rememberSaveable { mutableStateOf(true) }
    var userOverrodeMode by remember(surface.id) { mutableStateOf(false) }
    var fontSizeSp by rememberSaveable { mutableStateOf(12.5f) }
    val promptID = surface.prompt?.id

    val effectiveReaderMode = if (!userOverrodeMode && styled?.altScreen == true) false else readerMode
    val detectedChoice = remember(text, surface.prompt) {
        if (feed == TerminalFeed.AuthLocked) null else TerminalPromptParser.parse(text, surface.prompt)
    }

    suspend fun poll(): Boolean {
        when (val response = store.workspace(WorkspaceRequest.Terminal(workspaceID, surface.id, promptID))) {
            is WorkspaceResponse.Terminal -> {
                if (text != response.terminal.text) {
                    styled = null
                }
                text = response.terminal.text
                cutOff = response.terminal.cutOff ?: true
                if (feed !is TerminalFeed.Live) feed = TerminalFeed.Polling
            }
            is WorkspaceResponse.Failure -> when {
                response.issue == WorkspaceIssue.AUTH_PROMPT -> {
                    text = null
                    styled = null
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
                                styled = frame.screen.styled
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
                    styled = null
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
                else -> StyledTerminalCanvas(
                    text = text,
                    styled = styled,
                    readerMode = effectiveReaderMode,
                    fontSizeSp = fontSizeSp,
                    reconnecting = current == TerminalFeed.Reconnecting
                )
            }
        }
        HorizontalDivider()
        Surface(tonalElevation = 2.dp) {
            if (canControl && feed != TerminalFeed.AuthLocked) {
                TerminalDock(
                    store = store,
                    workspaceID = workspaceID,
                    surface = surface,
                    detectedChoice = detectedChoice,
                    screenCutOff = cutOff && feed != TerminalFeed.Live,
                    readerMode = effectiveReaderMode,
                    onToggleReaderMode = {
                        userOverrodeMode = true
                        readerMode = !effectiveReaderMode
                    },
                    onAdjustFontSize = { delta ->
                        fontSizeSp = (fontSizeSp + delta).coerceIn(9f, 20f)
                    },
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
private fun StyledTerminalCanvas(
    text: String?,
    styled: LiveTerminalStyledScreen?,
    readerMode: Boolean,
    fontSizeSp: Float,
    reconnecting: Boolean
) {
    val vertical = rememberScrollState()
    val horizontal = rememberScrollState()
    val scope = rememberCoroutineScope()
    val canvasBg = remember(styled?.bg) { parseHexColor(styled?.bg) ?: DefaultCanvasBg }
    val rendered = remember(text, styled, readerMode) {
        when {
            styled != null && styled.lines.isNotEmpty() -> buildStyledAnnotated(styled, readerMode)
            text != null -> buildSemanticAnnotated(text, readerMode)
            else -> null
        }
    }
    val nearBottom by remember {
        derivedStateOf { vertical.maxValue - vertical.value <= 80 }
    }
    var followBottom by remember { mutableStateOf(true) }
    LaunchedEffect(nearBottom) { followBottom = nearBottom }
    LaunchedEffect(rendered) {
        if (rendered != null && followBottom) {
            vertical.scrollTo(vertical.maxValue)
        }
    }

    Box(
        modifier = Modifier
            .fillMaxSize()
            .background(canvasBg)
    ) {
        if (rendered == null) {
            CircularProgressIndicator(
                color = DefaultCanvasFg,
                modifier = Modifier.align(Alignment.Center)
            )
        } else {
            val scrollModifier = if (readerMode) {
                Modifier
                    .fillMaxSize()
                    .verticalScroll(vertical)
                    .padding(horizontal = 12.dp, vertical = 10.dp)
            } else {
                Modifier
                    .fillMaxSize()
                    .verticalScroll(vertical)
                    .horizontalScroll(horizontal)
                    .padding(horizontal = 12.dp, vertical = 10.dp)
            }
            SelectionContainer {
                Text(
                    text = rendered,
                    fontFamily = FontFamily.Monospace,
                    fontSize = fontSizeSp.sp,
                    lineHeight = (fontSizeSp * if (readerMode) 1.42f else 1.28f).sp,
                    softWrap = readerMode,
                    modifier = scrollModifier
                )
            }
        }

        if (!nearBottom && rendered != null) {
            SmallFloatingActionButton(
                onClick = {
                    followBottom = true
                    scope.launch { vertical.animateScrollTo(vertical.maxValue) }
                },
                containerColor = Color(0xCC1E2430),
                contentColor = Color.White,
                modifier = Modifier
                    .align(Alignment.BottomEnd)
                    .padding(12.dp)
            ) {
                Icon(Icons.Default.ArrowDownward, contentDescription = "Jump to latest")
            }
        }

        if (reconnecting) {
            Surface(
                shape = RoundedCornerShape(999.dp),
                color = Color(0xCC000000),
                contentColor = Color.White,
                modifier = Modifier
                    .align(Alignment.TopCenter)
                    .padding(top = 8.dp)
            ) {
                Row(
                    modifier = Modifier.padding(horizontal = 12.dp, vertical = 4.dp),
                    horizontalArrangement = Arrangement.spacedBy(6.dp),
                    verticalAlignment = Alignment.CenterVertically
                ) {
                    Text("Reconnecting…", style = MaterialTheme.typography.labelMedium)
                }
            }
        }
    }
}

private fun buildStyledAnnotated(screen: LiveTerminalStyledScreen, readerMode: Boolean): AnnotatedString {
    val baseFg = parseHexColor(screen.fg) ?: DefaultCanvasFg
    val baseBg = parseHexColor(screen.bg) ?: DefaultCanvasBg

    val resolvedStyles = screen.palette.map { style ->
        val isBold = (style.flags and LiveTerminalStyledScreen.Style.BOLD) != 0
        val isFaint = (style.flags and LiveTerminalStyledScreen.Style.FAINT) != 0
        val isItalic = (style.flags and LiveTerminalStyledScreen.Style.ITALIC) != 0
        val isUnderline = (style.flags and LiveTerminalStyledScreen.Style.UNDERLINE) != 0
        val isInverse = (style.flags and LiveTerminalStyledScreen.Style.INVERSE) != 0
        val isStrike = (style.flags and LiveTerminalStyledScreen.Style.STRIKETHROUGH) != 0

        var fg = parseHexColor(style.fg) ?: baseFg
        var bg = parseHexColor(style.bg)
        if (isInverse) {
            val swappedFg = bg ?: baseBg
            val swappedBg = fg
            fg = swappedFg
            bg = swappedBg
        }
        if (isFaint) fg = fg.copy(alpha = 0.58f)
        val decoration = when {
            isUnderline && isStrike -> TextDecoration.combine(listOf(TextDecoration.Underline, TextDecoration.LineThrough))
            isUnderline -> TextDecoration.Underline
            isStrike -> TextDecoration.LineThrough
            else -> TextDecoration.None
        }
        SpanStyle(
            color = fg,
            background = bg ?: Color.Unspecified,
            fontWeight = if (isBold) FontWeight.SemiBold else FontWeight.Normal,
            fontStyle = if (isItalic) FontStyle.Italic else FontStyle.Normal,
            textDecoration = decoration
        )
    }

    return buildAnnotatedString {
        var emitted = false
        var consecutiveBlanks = 0
        screen.lines.forEachIndexed { rowIdx, runs ->
            if (readerMode) {
                val plain = runs.joinToString("") { it.t }
                val stripped = TerminalReaderFormatter.stripTUIFrame(plain) ?: return@forEachIndexed
                if (stripped.isBlank()) {
                    consecutiveBlanks += 1
                    if (consecutiveBlanks > 1 || !emitted) return@forEachIndexed
                    append("\n")
                    emitted = true
                    return@forEachIndexed
                }
                consecutiveBlanks = 0
            }
            if (emitted) append("\n")
            emitted = true
            val cursorCol = if (!readerMode && screen.cursor?.visible == true && screen.cursor.row == rowIdx) {
                screen.cursor.column
            } else {
                null
            }
            var cursorRendered = false
            if (runs.isEmpty()) {
                if (cursorCol != null) {
                    if (cursorCol > 0) append(" ".repeat(cursorCol))
                    pushStyle(SpanStyle(background = baseFg.copy(alpha = 0.85f)))
                    append(" ")
                    pop()
                } else {
                    append(" ")
                }
                return@forEachIndexed
            }
            var col = 0
            runs.forEachIndexed { runIdx, run ->
                val targetCol = run.c
                if (targetCol != null && targetCol > col) {
                    val gap = if (readerMode) (targetCol - col).coerceAtMost(4) else (targetCol - col)
                    if (cursorCol != null && !cursorRendered && cursorCol in col until targetCol) {
                        val before = cursorCol - col
                        if (before > 0) append(" ".repeat(before))
                        pushStyle(SpanStyle(background = baseFg.copy(alpha = 0.85f)))
                        append(" ")
                        pop()
                        val after = targetCol - cursorCol - 1
                        if (after > 0) append(" ".repeat(after))
                        cursorRendered = true
                    } else if (gap > 0) {
                        append(" ".repeat(gap))
                    }
                    col = targetCol
                }
                var piece = run.t
                if (readerMode && runIdx == runs.lastIndex) piece = piece.trimEnd(' ')
                if (readerMode && runIdx == 0 && piece.startsWith("│ ")) piece = piece.drop(2)
                if (readerMode && runIdx == runs.lastIndex && piece.endsWith(" │")) piece = piece.dropLast(2)
                if (piece.isEmpty()) return@forEachIndexed
                val runWidth = run.w ?: piece.length
                val style = resolvedStyles.getOrNull(run.s) ?: SpanStyle(color = baseFg)
                if (cursorCol != null && !cursorRendered && cursorCol in col until (col + runWidth)) {
                    val localIdx = (cursorCol - col).coerceIn(0, (piece.length - 1).coerceAtLeast(0))
                    if (localIdx > 0) {
                        pushStyle(style)
                        append(piece.substring(0, localIdx))
                        pop()
                    }
                    pushStyle(style.copy(color = baseBg, background = baseFg.copy(alpha = 0.9f)))
                    append(piece[localIdx].toString())
                    pop()
                    if (localIdx + 1 < piece.length) {
                        pushStyle(style)
                        append(piece.substring(localIdx + 1))
                        pop()
                    }
                    cursorRendered = true
                } else {
                    pushStyle(style)
                    append(piece)
                    pop()
                }
                col += runWidth
            }
            if (cursorCol != null && !cursorRendered && cursorCol >= col) {
                val pad = cursorCol - col
                if (pad > 0) append(" ".repeat(pad))
                pushStyle(SpanStyle(background = baseFg.copy(alpha = 0.85f)))
                append(" ")
                pop()
            }
        }
    }
}

private fun buildSemanticAnnotated(raw: String, readerMode: Boolean): AnnotatedString {
    val lines = if (readerMode) {
        TerminalReaderFormatter.formatLines(raw)
    } else {
        GlobalChatTerminal.recent(raw).split("\n")
    }
    return buildAnnotatedString {
        lines.forEachIndexed { index, line ->
            if (index > 0) append("\n")
            val trimmed = line.trim()
            val style = when {
                trimmed.startsWith("+") && !trimmed.startsWith("+++") ->
                    SpanStyle(color = DiffGreen, background = DiffGreen.copy(alpha = 0.10f))
                trimmed.startsWith("-") && !trimmed.startsWith("---") ->
                    SpanStyle(color = DiffRed, background = DiffRed.copy(alpha = 0.10f))
                trimmed.startsWith("@@") || trimmed.startsWith("diff --git") ->
                    SpanStyle(color = AccentBlue, fontWeight = FontWeight.SemiBold)
                trimmed.startsWith("❯ ") || trimmed.startsWith("› ") || trimmed.startsWith("● ") ->
                    SpanStyle(color = AccentBlue, fontWeight = FontWeight.SemiBold)
                trimmed.startsWith("✓") || trimmed.startsWith("✔") || trimmed.startsWith("PASS ") ->
                    SpanStyle(color = DiffGreen, fontWeight = FontWeight.SemiBold)
                trimmed.startsWith("✗") || trimmed.startsWith("✘") || trimmed.startsWith("FAIL ") ||
                    trimmed.lowercase().startsWith("error:") ->
                    SpanStyle(color = DiffRed, fontWeight = FontWeight.SemiBold)
                trimmed.lowercase().startsWith("warning:") || trimmed.startsWith("⚠") ->
                    SpanStyle(color = WarnAmber, fontWeight = FontWeight.SemiBold)
                trimmed.isNotEmpty() && trimmed.all { it in "─━═╭╮╰╯┌┐└┘│├┤-=· " } ->
                    SpanStyle(color = SubtleMuted)
                else -> SpanStyle(color = DefaultCanvasFg)
            }
            pushStyle(style)
            append(line.ifEmpty { " " })
            pop()
        }
    }
}

private fun parseHexColor(hex: String?): Color? {
    if (hex == null) return null
    val cleaned = hex.removePrefix("#")
    if (cleaned.length != 6) return null
    val rgb = cleaned.toLongOrNull(16) ?: return null
    return Color((0xFF000000L or rgb).toInt())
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
