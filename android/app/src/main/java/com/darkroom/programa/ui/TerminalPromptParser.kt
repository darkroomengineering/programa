package com.darkroom.programa.ui

import com.darkroom.programa.wire.GlobalChatPrompt
import com.darkroom.programa.wire.GlobalChatTerminal

sealed interface TerminalChoiceAction {
    data class HookPick(val promptID: String, val number: Int) : TerminalChoiceAction
    data class CursorDelta(val delta: Int) : TerminalChoiceAction
    data class Text(val value: String) : TerminalChoiceAction
    data class FocusReply(val cursorDelta: Int?) : TerminalChoiceAction
}

enum class DetectedPromptSource {
    HOOK,
    SCREEN_MENU,
    SCREEN_CONFIRMATION
}

data class DetectedTerminalOption(
    val id: String,
    val badge: String?,
    val title: String,
    val detail: String?,
    val isHighlighted: Boolean,
    val isCustomReply: Boolean,
    val action: TerminalChoiceAction
)

data class DetectedTerminalPrompt(
    val source: DetectedPromptSource,
    val question: String?,
    val options: List<DetectedTerminalOption>,
    val supportsEscapeCancel: Boolean
)

object TerminalPromptParser {
    private val verticalBorders = setOf('│', '┃', '║')
    private val cursorMarkers = setOf('❯', '›', '>', '▸', '▶', '→', '●')
    private val arrowOnlyMarkers = setOf('❯', '›', '▸', '▶', '●')
    private val ruleChars = setOf(
        '─', '━', '═', '╌', '╍', '┄', '┅',
        '╭', '╮', '╰', '╯', '┌', '┐', '└', '┘', '├', '┤', '┬', '┴', '┼',
        '-', '=', '·', ' '
    )
    private val footerSignals = listOf(
        "esc to cancel", "escape to cancel", "enter to select", "enter to confirm",
        "press enter", "to navigate", "↑/↓", "tab to amend", "tab to switch",
        "space to select", "space to toggle", "ctrl+c to cancel", "? for shortcuts",
        "shift+tab", "accept edits", "bypass permissions"
    )
    private val inputCues = listOf(
        "enter choice", "select option", "choose", "your choice",
        "enter number", "pick one", "option ["
    )

    fun parse(screenText: String?, explicitPrompt: GlobalChatPrompt?): DetectedTerminalPrompt? {
        if (explicitPrompt != null) {
            return when (explicitPrompt.kind) {
                GlobalChatPrompt.Kind.PERMISSION -> null
                GlobalChatPrompt.Kind.QUESTION -> parseHookQuestion(explicitPrompt, screenText)
            }
        }
        if (screenText.isNullOrEmpty()) return null
        return parseScreenTail(screenText)
    }

    private fun parseHookQuestion(prompt: GlobalChatPrompt, screenText: String?): DetectedTerminalPrompt? {
        val parsedScreen = screenText?.let { parseNumberedBlock(cleanedTailLines(it)) }
        val matchedScreen = parsedScreen?.takeIf { block ->
            val isVerifiedMenu = block.hasCursorMarker || block.hasFooterHint || block.hasExplicitPromptLine
            if (!isVerifiedMenu) return@takeIf false
            val expectedCount = prompt.optionCount
            if (expectedCount != null && block.options.size != expectedCount) return@takeIf false
            questionMatches(prompt.text, block.question)
        }
        val labels: List<String> = when {
            !prompt.optionLabels.isNullOrEmpty() -> prompt.optionLabels
            (prompt.optionCount ?: 0) > 0 -> {
                val count = prompt.optionCount!!.coerceAtMost(9)
                if (matchedScreen != null && matchedScreen.options.size == count) {
                    matchedScreen.options.map { it.title }
                } else {
                    (1..count).map { "Option $it" }
                }
            }
            matchedScreen != null -> matchedScreen.options.map { it.title }
            else -> return null
        }

        val options = labels.mapIndexed { index, label ->
            val number = index + 1
            DetectedTerminalOption(
                id = "hook-${prompt.id}-$number",
                badge = number.toString(),
                title = label,
                detail = matchedScreen?.options?.getOrNull(index)?.detail,
                isHighlighted = matchedScreen?.selectedIndex == index,
                isCustomReply = looksLikeCustomReply(label),
                action = TerminalChoiceAction.HookPick(prompt.id, number)
            )
        }
        if (options.isEmpty()) return null
        val question = prompt.text.trim().ifEmpty { matchedScreen?.question }
        return DetectedTerminalPrompt(
            source = DetectedPromptSource.HOOK,
            question = question,
            options = options,
            supportsEscapeCancel = true
        )
    }

    private fun questionMatches(hookText: String, screenQuestion: String?): Boolean {
        val hookNorm = normalizePromptText(hookText)
        if (hookNorm.isEmpty() || screenQuestion == null) return true
        val screenNorm = normalizePromptText(screenQuestion)
        if (screenNorm.isEmpty()) return true
        if (hookNorm.contains(screenNorm) || screenNorm.contains(hookNorm)) return true
        val hookTokens = hookNorm.split(' ').filter { it.length >= 3 }.toSet()
        val screenTokens = screenNorm.split(' ').filter { it.length >= 3 }.toSet()
        if (hookTokens.isEmpty() || screenTokens.isEmpty()) return true
        return hookTokens.any { it in screenTokens }
    }

    private fun normalizePromptText(text: String): String =
        text.lowercase()
            .map { if (it.isLetterOrDigit()) it else ' ' }
            .joinToString("")
            .replace(Regex("\\s+"), " ")
            .trim()

    private data class RawNumberedOption(
        val number: Int,
        val title: String,
        val detail: String?,
        val hasCursor: Boolean,
        val lineIndex: Int,
        val indent: Int
    )

    private data class ParsedNumberedBlock(
        val question: String?,
        val options: List<RawNumberedOption>,
        val selectedIndex: Int?,
        val hasCursorMarker: Boolean,
        val hasFooterHint: Boolean,
        val hasExplicitPromptLine: Boolean
    )

    private data class NumberMatch(
        val lineIndex: Int,
        val number: Int,
        val title: String,
        val hasCursor: Boolean,
        val indent: Int
    )

    private fun cleanedTailLines(text: String): List<String> {
        val lines = text.split("\n").map { raw ->
            stripOuterBoxBorders(raw.trimEnd(' ', '\t', '\r'))
        }.toMutableList()
        while (lines.isNotEmpty() && lines.last().isBlank()) {
            lines.removeAt(lines.lastIndex)
        }
        return if (lines.size > 45) lines.takeLast(45) else lines
    }

    private fun stripOuterBoxBorders(line: String): String {
        val trimmed = line.trim()
        if (trimmed.length < 2) return line
        if (trimmed.first() in verticalBorders && trimmed.last() in verticalBorders) {
            return trimmed.substring(1, trimmed.length - 1).trim()
        }
        if (trimmed.first() in verticalBorders) {
            return trimmed.substring(1)
        }
        return line
    }

    private fun parseScreenTail(text: String): DetectedTerminalPrompt? {
        val lines = cleanedTailLines(text)
        if (lines.isEmpty()) return null

        parseNumberedBlock(lines)?.let { block ->
            val hasStrongSignal = block.hasCursorMarker
                || block.hasFooterHint
                || block.hasExplicitPromptLine
                || (block.question?.endsWith("?") == true)
            if (hasStrongSignal) {
                val activeIdx = block.selectedIndex ?: 0
                val options = block.options.mapIndexed { index, raw ->
                    val isCustom = looksLikeCustomReply(raw.title)
                    val action = when {
                        block.hasCursorMarker -> {
                            val delta = index - activeIdx
                            if (isCustom) TerminalChoiceAction.FocusReply(delta) else TerminalChoiceAction.CursorDelta(delta)
                        }
                        isCustom -> TerminalChoiceAction.FocusReply(null)
                        else -> TerminalChoiceAction.Text("${raw.number}\r")
                    }
                    DetectedTerminalOption(
                        id = "screen-num-${raw.number}-${raw.title.take(24)}",
                        badge = raw.number.toString(),
                        title = raw.title,
                        detail = raw.detail,
                        isHighlighted = block.selectedIndex == index,
                        isCustomReply = isCustom,
                        action = action
                    )
                }
                return DetectedTerminalPrompt(
                    source = DetectedPromptSource.SCREEN_MENU,
                    question = block.question,
                    options = options,
                    supportsEscapeCancel = block.hasCursorMarker || block.hasFooterHint
                )
            }
        }

        parseArrowOnlyMenu(lines)?.let { return it }
        parseYesNoPrompt(lines)?.let { return it }
        return null
    }

    private fun parseNumberedBlock(lines: List<String>): ParsedNumberedBlock? {
        var scanEnd = lines.lastIndex
        var footerCount = 0
        var hasFooterHint = false
        var hasExplicitPromptLine = false

        while (scanEnd >= 0 && footerCount < 7) {
            val trimmed = lines[scanEnd].trim()
            if (trimmed.isEmpty() || isDecorativeRule(trimmed)) {
                scanEnd -= 1
                continue
            }
            if (isFooterHint(trimmed)) {
                hasFooterHint = true
                footerCount += 1
                scanEnd -= 1
                continue
            }
            if (isSelectionInputPrompt(trimmed)) {
                hasExplicitPromptLine = true
                footerCount += 1
                scanEnd -= 1
                continue
            }
            break
        }
        if (scanEnd < 1) return null

        val searchStart = (scanEnd - 22).coerceAtLeast(0)
        val matches = mutableListOf<NumberMatch>()
        for (idx in searchStart..scanEnd) {
            matchNumberedOption(lines[idx], idx)?.let { matches.add(it) }
        }
        if (matches.size < 2) return null

        val lastMatch = matches.last()
        if (scanEnd - lastMatch.lineIndex > 4) return null

        val chain = mutableListOf(lastMatch)
        var expected = lastMatch.number - 1
        for (candidate in matches.dropLast(1).asReversed()) {
            if (candidate.number == expected) {
                chain.add(candidate)
                expected -= 1
                if (expected == 0) break
            } else if (candidate.number < expected) {
                break
            }
        }
        chain.reverse()

        if (chain.size < 2 || chain.first().number != 1 || chain.size > 9) return null

        val options = mutableListOf<RawNumberedOption>()
        for (i in chain.indices) {
            val item = chain[i]
            val nextStart = if (i + 1 < chain.size) chain[i + 1].lineIndex else (scanEnd + 1)
            val detailParts = mutableListOf<String>()
            for (subIdx in (item.lineIndex + 1) until nextStart) {
                val rawSub = lines[subIdx]
                val subTrimmed = rawSub.trim()
                if (subTrimmed.isEmpty() || isDecorativeRule(subTrimmed) || isFooterHint(subTrimmed) || isSelectionInputPrompt(subTrimmed)) continue
                val subIndent = leadingSpaces(rawSub)
                if (subIndent > item.indent && detailParts.size < 2) {
                    detailParts.add(subTrimmed)
                } else {
                    return null
                }
            }
            options.add(
                RawNumberedOption(
                    number = item.number,
                    title = item.title,
                    detail = detailParts.takeIf { it.isNotEmpty() }?.joinToString(" "),
                    hasCursor = item.hasCursor,
                    lineIndex = item.lineIndex,
                    indent = item.indent
                )
            )
        }

        val selectedIndex = options.indexOfFirst { it.hasCursor }.takeIf { it >= 0 }
        val question = extractQuestionAbove(chain.first().lineIndex, lines)
        return ParsedNumberedBlock(
            question = question,
            options = options,
            selectedIndex = selectedIndex,
            hasCursorMarker = selectedIndex != null,
            hasFooterHint = hasFooterHint,
            hasExplicitPromptLine = hasExplicitPromptLine
        )
    }

    private fun parseArrowOnlyMenu(lines: List<String>): DetectedTerminalPrompt? {
        var scanEnd = lines.lastIndex
        var hasFooterHint = false
        var footerCount = 0
        while (scanEnd >= 0 && footerCount < 6) {
            val trimmed = lines[scanEnd].trim()
            if (trimmed.isEmpty() || isDecorativeRule(trimmed)) {
                scanEnd -= 1
                continue
            }
            if (isFooterHint(trimmed)) {
                hasFooterHint = true
                footerCount += 1
                scanEnd -= 1
                continue
            }
            break
        }
        if (!hasFooterHint || scanEnd < 1) return null

        val windowStart = (scanEnd - 10).coerceAtLeast(0)
        var cursorIdx: Int? = null
        for (idx in scanEnd downTo windowStart) {
            if (stripLeadingCursorMarker(lines[idx]) != null) {
                cursorIdx = idx
                break
            }
        }
        val activeLine = cursorIdx ?: return null

        var startIdx = activeLine
        while (startIdx > windowStart) {
            val prev = lines[startIdx - 1].trim()
            if (prev.isEmpty() || isDecorativeRule(prev) || prev.endsWith("?") || prev.endsWith(":") || prev.length > 90) break
            startIdx -= 1
        }
        var endIdx = activeLine
        while (endIdx < scanEnd) {
            val next = lines[endIdx + 1].trim()
            if (next.isEmpty() || isDecorativeRule(next) || isFooterHint(next) || next.length > 90) break
            endIdx += 1
        }
        val count = endIdx - startIdx + 1
        if (count !in 2..8) return null

        val selectedOffset = activeLine - startIdx
        val options = (startIdx..endIdx).map { idx ->
            val title = stripLeadingCursorMarker(lines[idx]) ?: lines[idx].trim()
            if (title.isEmpty()) return null
            val optionIndex = idx - startIdx
            val delta = optionIndex - selectedOffset
            val isCustom = looksLikeCustomReply(title)
            DetectedTerminalOption(
                id = "screen-arrow-$optionIndex-${title.take(24)}",
                badge = null,
                title = title,
                detail = null,
                isHighlighted = optionIndex == selectedOffset,
                isCustomReply = isCustom,
                action = if (isCustom) TerminalChoiceAction.FocusReply(delta) else TerminalChoiceAction.CursorDelta(delta)
            )
        }
        return DetectedTerminalPrompt(
            source = DetectedPromptSource.SCREEN_MENU,
            question = extractQuestionAbove(startIdx, lines),
            options = options,
            supportsEscapeCancel = true
        )
    }

    private data class YesNoPattern(
        val suffix: String,
        val defaultYes: Boolean?,
        val yesReply: String,
        val noReply: String
    )

    private fun parseYesNoPrompt(lines: List<String>): DetectedTerminalPrompt? {
        val lastLine = lines.lastOrNull()?.trim()?.takeIf { it.isNotEmpty() } ?: return null
        val patterns = listOf(
            YesNoPattern("[Y/n]", true, "y\r", "n\r"),
            YesNoPattern("[y/N]", false, "y\r", "n\r"),
            YesNoPattern("[y/n]", null, "y\r", "n\r"),
            YesNoPattern("(Y/n)", true, "y\r", "n\r"),
            YesNoPattern("(y/N)", false, "y\r", "n\r"),
            YesNoPattern("(y/n)", null, "y\r", "n\r"),
            YesNoPattern("(yes/no)", null, "yes\r", "no\r"),
            YesNoPattern("[yes/no]", null, "yes\r", "no\r"),
            YesNoPattern("[Yes/No]", null, "yes\r", "no\r"),
            YesNoPattern("(yes/no/[fingerprint])", null, "yes\r", "no\r")
        )
        val cleaned = lastLine.trimEnd(':', ' ', '?')
        val match = patterns.firstOrNull { cleaned.endsWith(it.suffix) } ?: return null
        val questionText = cleaned.removeSuffix(match.suffix).trim().ifEmpty { lastLine }
        return DetectedTerminalPrompt(
            source = DetectedPromptSource.SCREEN_CONFIRMATION,
            question = questionText,
            options = listOf(
                DetectedTerminalOption(
                    id = "confirm-yes",
                    badge = if (match.defaultYes == true) "Y" else "y",
                    title = "Yes",
                    detail = if (match.defaultYes == true) "Default" else null,
                    isHighlighted = match.defaultYes == true,
                    isCustomReply = false,
                    action = TerminalChoiceAction.Text(match.yesReply)
                ),
                DetectedTerminalOption(
                    id = "confirm-no",
                    badge = if (match.defaultYes == false) "N" else "n",
                    title = "No",
                    detail = if (match.defaultYes == false) "Default" else null,
                    isHighlighted = match.defaultYes == false,
                    isCustomReply = false,
                    action = TerminalChoiceAction.Text(match.noReply)
                )
            ),
            supportsEscapeCancel = false
        )
    }

    private fun extractQuestionAbove(lineIndex: Int, lines: List<String>): String? {
        var idx = lineIndex - 1
        var skipped = 0
        while (idx >= 0 && skipped < 4) {
            val trimmed = lines[idx].trim()
            if (trimmed.isEmpty() || isDecorativeRule(trimmed)) {
                idx -= 1
                skipped += 1
                continue
            }
            return if (trimmed.length <= 140) trimmed else trimmed.take(137) + "…"
        }
        return null
    }

    private fun matchNumberedOption(line: String, lineIndex: Int): NumberMatch? {
        val indent = leadingSpaces(line)
        var rest = line.drop(indent)
        if (rest.isEmpty()) return null

        var hasCursor = false
        if (rest.first() in cursorMarkers && rest.length >= 2 && (rest[1] == ' ' || rest[1] == '\t')) {
            hasCursor = true
            rest = rest.drop(1).trimStart(' ', '\t')
        }

        val number: Int
        val remainder: String
        if (rest.length >= 4 && rest[0] == '[' && rest[1] in '1'..'9' && rest[2] == ']') {
            number = rest[1] - '0'
            remainder = rest.drop(3)
        } else if (rest.length >= 3 && rest[0] in '1'..'9' && (rest[1] == '.' || rest[1] == ')')) {
            number = rest[0] - '0'
            remainder = rest.drop(2)
        } else {
            return null
        }

        if (remainder.isEmpty() || (remainder[0] != ' ' && remainder[0] != '\t')) return null
        val title = remainder.trim()
        if (title.isEmpty() || title.length > 160) return null
        return NumberMatch(lineIndex, number, title, hasCursor, indent)
    }

    private fun stripLeadingCursorMarker(line: String): String? {
        val trimmed = line.trim()
        if (trimmed.length < 2 || trimmed.first() !in arrowOnlyMarkers) return null
        if (trimmed[1] != ' ' && trimmed[1] != '\t') return null
        return trimmed.drop(1).trim().takeIf { it.isNotEmpty() }
    }

    private fun leadingSpaces(line: String): Int = line.takeWhile { it == ' ' || it == '\t' }.length

    private fun isDecorativeRule(trimmed: String): Boolean =
        trimmed.isNotEmpty() && trimmed.all { it in ruleChars }

    private fun isFooterHint(trimmed: String): Boolean {
        val lower = trimmed.lowercase()
        return footerSignals.any { lower.contains(it) }
    }

    private fun isSelectionInputPrompt(trimmed: String): Boolean {
        val lower = trimmed.lowercase()
        if (lower == ">" || lower == "?" || lower == "❯") return true
        return inputCues.any { lower.contains(it) }
    }

    private fun looksLikeCustomReply(label: String): Boolean {
        val lower = label.lowercase()
        return lower.startsWith("type something")
            || lower.startsWith("other")
            || lower.contains("tell claude what to do")
            || lower.contains("tell codex what to do")
            || lower.contains("custom response")
            || lower.contains("something else")
    }
}

object TerminalReaderFormatter {
    private val boxCaps = setOf('╭', '╮', '╰', '╯', '┌', '┐', '└', '┘', '├', '┤', '─', '━', '═', ' ')
    private val vertical = setOf('│', '┃', '║')

    fun formatLines(text: String): List<String> {
        val rawLines = GlobalChatTerminal.recent(text).split("\n")
        val output = mutableListOf<String>()
        var consecutiveBlanks = 0
        for (line in rawLines) {
            val trimmedRight = line.trimEnd(' ', '\t', '\r')
            val stripped = stripTUIFrame(trimmedRight) ?: continue
            if (stripped.isBlank()) {
                consecutiveBlanks += 1
                if (consecutiveBlanks <= 1 && output.isNotEmpty()) {
                    output.add("")
                }
            } else {
                consecutiveBlanks = 0
                output.add(stripped)
            }
        }
        while (output.lastOrNull() == "") {
            output.removeAt(output.lastIndex)
        }
        return output
    }

    fun stripTUIFrame(line: String): String? {
        val trimmed = line.trim()
        if (trimmed.isEmpty()) return ""
        if (trimmed.length >= 4 && trimmed.all { it in boxCaps }) {
            val isCorner = trimmed.any { it == '╭' || it == '╰' || it == '┌' || it == '└' }
            return if (isCorner) null else "────────"
        }
        if (trimmed.length >= 2 && trimmed.first() in vertical && trimmed.last() in vertical) {
            val inner = trimmed.substring(1, trimmed.length - 1).trim()
            return inner.ifEmpty { "" }
        }
        return line
    }
}
