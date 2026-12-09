package com.darkroom.programa.wire

import com.darkroom.programa.transport.CompanionIssue
import com.darkroom.programa.transport.StreamFramer
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream

class CompanionWireTest {

    @Test
    fun mobileChatRequest_matchesSwiftCodableEncoding() {
        val listJson = MobileChatWire.json.encodeToString(
            MobileChatRequest.serializer(),
            MobileChatRequest.List
        )
        assertEquals("""{"list":{}}""", listJson)
        assertEquals(
            MobileChatRequest.List,
            MobileChatWire.json.decodeFromString(MobileChatRequest.serializer(), listJson)
        )

        val globalSnapshotJson = MobileChatWire.json.encodeToString(
            MobileChatRequest.serializer(),
            MobileChatRequest.Global(GlobalChatRequest.Snapshot)
        )
        assertEquals("""{"global":{"_0":{"snapshot":{}}}}""", globalSnapshotJson)
        assertEquals(
            MobileChatRequest.Global(GlobalChatRequest.Snapshot),
            MobileChatWire.json.decodeFromString(MobileChatRequest.serializer(), globalSnapshotJson)
        )

        val pairJson = MobileChatWire.json.encodeToString(
            MobileChatRequest.serializer(),
            MobileChatRequest.Pair(code = "deadbeef", deviceName = "Pixel 9")
        )
        assertEquals("""{"pair":{"code":"deadbeef","deviceName":"Pixel 9"}}""", pairJson)

        val subscribeNilJson = MobileChatWire.json.encodeToString(
            MobileChatRequest.serializer(),
            MobileChatRequest.Subscribe(epoch = null, after = null)
        )
        assertEquals("""{"subscribe":{}}""", subscribeNilJson)

        val subscribeCursorJson = MobileChatWire.json.encodeToString(
            MobileChatRequest.serializer(),
            MobileChatRequest.Subscribe(epoch = "E1", after = 42L)
        )
        assertEquals("""{"subscribe":{"epoch":"E1","after":42}}""", subscribeCursorJson)
    }

    @Test
    fun globalChatRequest_matchesSwiftCodableEncoding() {
        val answerJson = MobileChatWire.json.encodeToString(
            GlobalChatRequest.serializer(),
            GlobalChatRequest.Answer(promptID = "P-1", allow = true)
        )
        assertEquals("""{"answer":{"promptID":"P-1","allow":true}}""", answerJson)
        assertEquals(
            GlobalChatRequest.Answer(promptID = "P-1", allow = true),
            MobileChatWire.json.decodeFromString(GlobalChatRequest.serializer(), answerJson)
        )

        val pickJson = MobileChatWire.json.encodeToString(
            GlobalChatRequest.serializer(),
            GlobalChatRequest.Pick(promptID = "P-2", number = 3)
        )
        assertEquals("""{"pick":{"promptID":"P-2","number":3}}""", pickJson)

        val inputJson = MobileChatWire.json.encodeToString(
            GlobalChatRequest.serializer(),
            GlobalChatRequest.Input(
                workspaceID = "W-1",
                surfaceID = "S-1",
                text = "yes",
                key = "enter",
                promptID = "P-3"
            )
        )
        assertEquals(
            """{"input":{"workspaceID":"W-1","surfaceID":"S-1","text":"yes","key":"enter","promptID":"P-3"}}""",
            inputJson
        )

        val terminalInputJson = MobileChatWire.json.encodeToString(
            GlobalChatRequest.serializer(),
            GlobalChatRequest.TerminalInput(
                workspaceID = "W-1",
                surfaceID = "S-1",
                input = LiveTerminalInput.Key(LiveTerminalKey.CTRL_C),
                id = "ID-1"
            )
        )
        assertEquals(
            """{"terminalInput":{"workspaceID":"W-1","surfaceID":"S-1","input":{"key":{"_0":"ctrlC"}},"id":"ID-1"}}""",
            terminalInputJson
        )

        val launchJson = MobileChatWire.json.encodeToString(
            GlobalChatRequest.serializer(),
            GlobalChatRequest.LaunchTask(
                id = "T-1",
                repositoryID = "R-1",
                title = "Fix tests",
                prompt = "Run unit tests",
                provider = GlobalChatProvider.CLAUDE
            )
        )
        val parsed = MobileChatWire.json.decodeFromString(GlobalChatRequest.serializer(), launchJson)
        assertEquals(
            GlobalChatRequest.LaunchTask(
                id = "T-1",
                repositoryID = "R-1",
                title = "Fix tests",
                prompt = "Run unit tests",
                provider = GlobalChatProvider.CLAUDE
            ),
            parsed
        )
    }

    @Test
    fun mobileChatResponse_decodesSwiftPayloads() {
        assertEquals(
            MobileChatResponse.Paired,
            MobileChatWire.json.decodeFromString(MobileChatResponse.serializer(), """{"paired":{}}""")
        )
        assertEquals(
            MobileChatResponse.Failure(MobileChatFailure.UNAUTHORIZED),
            MobileChatWire.json.decodeFromString(
                MobileChatResponse.serializer(),
                """{"failure":{"_0":"unauthorized"}}"""
            )
        )

        val swiftSnapshotPayload = """
            {
              "global": {
                "_0": {
                  "snapshot": {
                    "_0": {
                      "messages": [
                        {
                          "id": "M-1",
                          "role": "assistant",
                          "text": "Ready.",
                          "date": 755000000.0
                        }
                      ],
                      "hasEarlier": false,
                      "workspaces": [
                        {
                          "id": "W-1",
                          "title": "programa",
                          "surfaces": [
                            {
                              "id": "S-1",
                              "title": "claude",
                              "provider": "claude",
                              "activity": "blocked",
                              "prompt": {
                                "id": "P-1",
                                "kind": "permission",
                                "text": "Permission to run: git status"
                              }
                            }
                          ]
                        }
                      ],
                      "events": [],
                      "seenThrough": 10,
                      "provider": "claude",
                      "providerRevision": "REV-1",
                      "persona": "overseer",
                      "busy": false,
                      "supportsPick": true,
                      "supportsDiff": true,
                      "supportsDiffActions": true,
                      "supportsInput": true,
                      "supportsPush": true,
                      "supportsLiveTerminal": true,
                      "supportsDirectTaskLaunch": true,
                      "cards": [
                        {
                          "id": "C-UNKNOWN",
                          "date": 755000001.0,
                          "state": {"futureState": {}},
                          "content": {"futureCard": {"_0": {"x": 1}}}
                        }
                      ]
                    }
                  }
                }
              }
            }
        """.trimIndent()

        val decoded = MobileChatWire.json.decodeFromString(
            MobileChatResponse.serializer(),
            swiftSnapshotPayload
        )
        assertTrue(decoded is MobileChatResponse.Global)
        val globalResp = (decoded as MobileChatResponse.Global).response
        assertTrue(globalResp is GlobalChatResponse.Snapshot)
        val snapshot = (globalResp as GlobalChatResponse.Snapshot).snapshot

        assertEquals(1, snapshot.workspaces.size)
        val surface = snapshot.workspaces.first().surfaces.first()
        assertEquals(GlobalChatProvider.CLAUDE, surface.provider)
        assertEquals(MobileChatWorkspace.Activity.BLOCKED, surface.activity)
        assertNotNull(surface.prompt)
        assertTrue(surface.prompt!!.reportsWholeCommand)
        assertEquals("git status", surface.prompt!!.command)
        assertEquals(true, snapshot.supportsDirectTaskLaunch)

        // Unknown future card decodes gracefully as Unsupported + Superseded.
        val card = snapshot.cards!!.single()
        assertEquals(GlobalChatCard.Content.Unsupported, card.content)
        assertEquals(GlobalChatCardState.Superseded, card.state)
    }

    @Test
    fun pairingCode_parseMatchesSwiftValidation() {
        val validToken = "0123456789abcdef".repeat(4)
        val raw = "  programa-pair://pair?v=1&t=endpoint-ticket-123&k=$validToken&n=MacBook%20Pro  "
        val parsed = MobileChatPairingCode.parse(raw)
        assertNotNull(parsed)
        assertEquals("endpoint-ticket-123", parsed!!.ticket)
        assertEquals(validToken, parsed.token)
        assertEquals("MacBook Pro", parsed.macName)

        // Round-trip via toUrl()
        val reparsed = MobileChatPairingCode.parse(parsed.toUrl())
        assertEquals(parsed, reparsed)

        // Invalid cases
        assertNull(MobileChatPairingCode.parse("https://pair?v=1&t=a&k=$validToken&n=Mac"))
        assertNull(MobileChatPairingCode.parse("programa-pair://other?v=1&t=a&k=$validToken&n=Mac"))
        assertNull(MobileChatPairingCode.parse("programa-pair://pair/extra?v=1&t=a&k=$validToken&n=Mac"))
        assertNull(MobileChatPairingCode.parse("programa-pair://pair?v=2&t=a&k=$validToken&n=Mac"))
        assertNull(MobileChatPairingCode.parse("programa-pair://pair?v=1&t=a&k=${validToken.uppercase()}&n=Mac"))
        assertNull(MobileChatPairingCode.parse("programa-pair://pair?v=1&t=a&k=short&n=Mac"))
        assertNull(MobileChatPairingCode.parse("programa-pair://pair?v=1&t=a&k=$validToken&n=Mac#frag"))
        assertNull(MobileChatPairingCode.parse("programa-pair://pair:8080?v=1&t=a&k=$validToken&n=Mac"))
    }

    @Test
    fun promptReportsWholeCommand_rejectsTruncatedOrHiddenCharacters() {
        val clean = GlobalChatPrompt(
            id = "1",
            kind = GlobalChatPrompt.Kind.PERMISSION,
            text = "Permission to run: ls -la"
        )
        assertTrue(clean.reportsWholeCommand)

        val truncated = clean.copy(text = "Permission to run: ls -la …")
        assertFalse(truncated.reportsWholeCommand)

        val hidden = clean.copy(text = "Permission to run: ls⟨U+200B⟩ -la")
        assertFalse(hidden.reportsWholeCommand)

        val question = clean.copy(kind = GlobalChatPrompt.Kind.QUESTION)
        assertFalse(question.reportsWholeCommand)
    }

    @Test
    fun terminalRecent_trimsTrailingBlankLinesAndWhitespace() {
        val raw = "line 1   \nline 2\t\n   \n\n"
        assertEquals("line 1\nline 2", GlobalChatTerminal.recent(raw))
    }

    @Test
    fun diffHunk_computesNewLineNumbers() {
        val hunk = GlobalChatDiff.Hunk(
            header = "@@ -10,3 +20,4 @@",
            lines = listOf(" context", "-removed", "+added1", "+added2", " after")
        )
        assertEquals(listOf(20, 20, 21, 22, 23), hunk.newLineNumbers())
    }

    @Test
    fun streamFramer_roundTripsLengthPrefixedFrames() {
        val payload = """{"paired":{}}""".toByteArray()
        val framed = MobileChatWire.frame(payload)
        assertEquals(4 + payload.size, framed.size)
        assertEquals(payload.size, MobileChatWire.frameLength(framed.copyOfRange(0, 4)))

        val out = ByteArrayOutputStream()
        StreamFramer.writeFrame(out, payload)
        val input = ByteArrayInputStream(out.toByteArray())
        val read = StreamFramer.readFrame(input)
        assertArrayEquals(payload, read)
        assertNull(StreamFramer.readFrame(input))
    }

    @Test
    fun globalChatSurface_decodesAndSerializesOptionalSeatMetadata() {
        val withSeatJson = """
            {
              "id": "S-SEAT",
              "title": "claude",
              "provider": "claude",
              "activity": "working",
              "seatName": "builder",
              "seatRole": "Implements feature changes"
            }
        """.trimIndent()
        val decodedWithSeat = MobileChatWire.json.decodeFromString(
            GlobalChatSurface.serializer(),
            withSeatJson
        )
        assertEquals("builder", decodedWithSeat.seatName)
        assertEquals("Implements feature changes", decodedWithSeat.seatRole)

        val reencoded = MobileChatWire.json.encodeToString(
            GlobalChatSurface.serializer(),
            decodedWithSeat
        )
        assertTrue(reencoded.contains("\"seatName\":\"builder\""))
        assertTrue(reencoded.contains("\"seatRole\":\"Implements feature changes\""))

        val legacyJson = """{"id":"S-OLD","title":"zsh"}"""
        val decodedLegacy = MobileChatWire.json.decodeFromString(
            GlobalChatSurface.serializer(),
            legacyJson
        )
        assertNull(decodedLegacy.seatName)
        assertNull(decodedLegacy.seatRole)
    }

    @Test(expected = CompanionIssue.Refused::class)
    fun streamFramer_rejectsOversizedRequest() {
        val oversized = MobileChatRequest.Start(
            jobID = "J1",
            messageID = "M1",
            prompt = "a".repeat(MobileChatWire.MAXIMUM_REQUEST_BYTES + 100)
        )
        StreamFramer.encodeRequest(oversized)
    }
}
