package com.darkroom.programa.ui

import com.darkroom.programa.wire.GlobalChatPrompt
import com.darkroom.programa.wire.LiveTerminalScreen
import com.darkroom.programa.wire.LiveTerminalStyledScreen
import kotlinx.serialization.json.Json
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class TerminalPromptParserTest {
    @Test
    fun parsesClaudeNumberedMenuWithCursorAndSubtitles() {
        val screen = """
            Which approach should we use?

            ❯ 1. Server-side rendering
                 Renders HTML on the server with zero client JS
              2. Static generation
                 Pre-builds pages at deploy time
              3. Type something.

            Enter to select · ↑/↓ to navigate · Esc to cancel
        """.trimIndent()

        val parsed = TerminalPromptParser.parse(screen, null)
        assertNotNull(parsed)
        assertEquals(DetectedPromptSource.SCREEN_MENU, parsed!!.source)
        assertEquals("Which approach should we use?", parsed.question)
        assertTrue(parsed.supportsEscapeCancel)
        assertEquals(3, parsed.options.size)
        assertEquals(TerminalChoiceAction.CursorDelta(0), parsed.options[0].action)
        assertEquals(TerminalChoiceAction.CursorDelta(1), parsed.options[1].action)
        assertEquals(TerminalChoiceAction.FocusReply(2), parsed.options[2].action)
        assertTrue(parsed.options[2].isCustomReply)
    }

    @Test
    fun enrichesHookQuestionWithoutLabels() {
        val hookPrompt = GlobalChatPrompt(
            id = "prompt-1",
            kind = GlobalChatPrompt.Kind.QUESTION,
            text = "Choose target",
            optionCount = 3,
            optionLabels = null
        )
        val screen = """
            Choose target
            ❯ 1. Preview
              2. Staging
              3. Production
            Enter to select
        """.trimIndent()

        val parsed = TerminalPromptParser.parse(screen, hookPrompt)
        assertNotNull(parsed)
        assertEquals(listOf("Preview", "Staging", "Production"), parsed!!.options.map { it.title })
        assertEquals(TerminalChoiceAction.HookPick("prompt-1", 2), parsed.options[1].action)
    }

    @Test
    fun parsesYesNoAndRejectsOrdinaryLogs() {
        val confirm = TerminalPromptParser.parse("Proceed with installation? [Y/n]", null)
        assertNotNull(confirm)
        assertEquals(DetectedPromptSource.SCREEN_CONFIRMATION, confirm!!.source)
        assertEquals("Proceed with installation?", confirm.question)
        assertEquals(TerminalChoiceAction.Text("y\r"), confirm.options[0].action)
        assertTrue(confirm.options[0].isHighlighted)

        val sshConfirm = TerminalPromptParser.parse(
            "Are you sure you want to continue connecting (yes/no/[fingerprint])?",
            null
        )
        assertNotNull(sshConfirm)
        assertEquals(TerminalChoiceAction.Text("yes\r"), sshConfirm!!.options[0].action)
        assertEquals(TerminalChoiceAction.Text("no\r"), sshConfirm.options[1].action)

        val logs = """
            Here is what I fixed:
            1. Updated the wire codec
            2. Added unit tests

            All checks are green.
            frz@mac programa %
        """.trimIndent()
        assertNull(TerminalPromptParser.parse(logs, null))

        val trailingSummary = """
            Summary:
            1. Updated the wire codec
            2. Added unit tests
        """.trimIndent()
        assertNull(TerminalPromptParser.parse(trailingSummary, null))
    }

    @Test
    fun styledScreenRoundTripsThroughJson() {
        val json = Json { ignoreUnknownKeys = true; encodeDefaults = false }
        val screen = LiveTerminalScreen(
            surfaceID = "00000000-0000-0000-0000-000000000001",
            title = "zsh",
            text = "+added",
            columns = 80,
            rows = 24,
            styled = LiveTerminalStyledScreen(
                fg = "#E6EDF3",
                bg = "#0F1117",
                altScreen = false,
                cursor = LiveTerminalStyledScreen.Cursor(row = 0, column = 6, visible = true),
                palette = listOf(
                    LiveTerminalStyledScreen.Style(),
                    LiveTerminalStyledScreen.Style(fg = "#3FB950", flags = LiveTerminalStyledScreen.Style.BOLD)
                ),
                lines = listOf(listOf(LiveTerminalStyledScreen.Run(t = "+added", s = 1)))
            )
        )
        val encoded = json.encodeToString(LiveTerminalScreen.serializer(), screen)
        val decoded = json.decodeFromString(LiveTerminalScreen.serializer(), encoded)
        assertEquals(screen, decoded)
    }
}
