package com.darkroom.programa.wire

import com.darkroom.programa.store.CompanionStore
import com.darkroom.programa.store.InMemoryKeystoreStorage
import com.darkroom.programa.transport.CompanionIssue
import com.darkroom.programa.transport.CompanionTransport
import com.darkroom.programa.transport.PairedMac
import com.darkroom.programa.transport.StreamFramer
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.async
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.emptyFlow
import kotlinx.coroutines.flow.receiveAsFlow
import kotlinx.coroutines.test.runTest
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.jsonObject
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
    fun globalReviewActionsRoundTripTheDisplayedWorktreeAndAcceptOlderRequests() {
        val json = MobileChatWire.json
        val id = "89abcdef0123456789abcdef01234567"
        val response = json.decodeFromString(
            GlobalChatResponse.serializer(),
            """{"diff":{"_0":{"workspaceID":"w","surfaceID":"s","files":[],"omittedFiles":0,"worktree":"$id"}}}"""
        ) as GlobalChatResponse.Diff
        val tree = response.diff.worktree
        assertEquals(id, tree)
        val requests = listOf(
            GlobalChatRequest.ReviewComment("w", "s", "a.kt", 1, 2, "hi", tree),
            GlobalChatRequest.ReviewRemoveComment("w", "s", "c", tree),
            GlobalChatRequest.ReviewSend("w", "s", tree),
            GlobalChatRequest.AskToFix("w", "s", "a.kt", tree),
            GlobalChatRequest.RevertFile("w", "s", "a.kt", "r1", tree)
        )
        for (request in requests) {
            val encoded = json.encodeToString(GlobalChatRequest.serializer(), request)
            val body = json.parseToJsonElement(encoded).jsonObject.values.single().jsonObject
            assertEquals(JsonPrimitive(id), body["worktree"])
            assertEquals(request, json.decodeFromString(GlobalChatRequest.serializer(), encoded))
        }
        val legacy = """{"reviewSend":{"workspaceID":"w","surfaceID":"s"}}"""
        val decoded = json.decodeFromString(GlobalChatRequest.serializer(), legacy)
        assertEquals(GlobalChatRequest.ReviewSend("w", "s"), decoded)
        assertEquals(legacy, json.encodeToString(GlobalChatRequest.serializer(), decoded))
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

    @Test
    fun globalChatDigest_decodesProofVerdictsAndReceiptsFromSwiftPayload() {
        val swiftPayload = """
            {
              "global": {
                "_0": {
                  "snapshot": {
                    "_0": {
                      "messages": [],
                      "hasEarlier": false,
                      "workspaces": [],
                      "events": [],
                      "seenThrough": 12,
                      "provider": "claude",
                      "providerRevision": "REV-PROOF",
                      "persona": "overseer",
                      "busy": false,
                      "digest": {
                        "headline": "1 ready · 1 unverified · 1 failed",
                        "needsYou": 0,
                        "inProgress": 0,
                        "done": 1,
                        "needsYouItems": [],
                        "inProgressItems": [],
                        "unverifiedDone": 1,
                        "failedProofs": 1,
                        "doneEntries": [
                          {
                            "id": "D-PASS",
                            "workspaceID": "W-1",
                            "surfaceID": "S-1",
                            "title": "checkout-fix",
                            "detail": "PR #42",
                            "seatName": "builder",
                            "proofVerdict": "pass",
                            "proofReceipts": [
                              {
                                "id": "R-BUILD",
                                "kind": "build",
                                "verdict": "pass",
                                "summary": "xcodebuild succeeded",
                                "command": "./scripts/reload.sh --tag checkout-fix",
                                "exitCode": 0,
                                "recordedAt": 760000001.5
                              },
                              {
                                "id": "R-BROWSEE",
                                "kind": "browsee",
                                "verdict": "pass",
                                "summary": "Verified checkout flow in Browsee",
                                "artifactPath": "/tmp/proof-checkout.png",
                                "recordedAt": 760000010.0
                              }
                            ]
                          },
                          {
                            "id": "D-FAIL",
                            "workspaceID": "W-2",
                            "surfaceID": "S-2",
                            "title": "billing-tests",
                            "proofVerdict": "fail",
                            "proofReceipts": [
                              {
                                "id": "R-TEST",
                                "kind": "test",
                                "verdict": "fail",
                                "summary": "2 unit tests failed",
                                "command": "./gradlew testDebugUnitTest",
                                "exitCode": 1,
                                "recordedAt": 760000020.0
                              }
                            ]
                          },
                          {
                            "id": "D-UNVERIFIED",
                            "workspaceID": "W-3",
                            "title": "ax-audit",
                            "proofVerdict": "cannot_tell",
                            "proofReceipts": [
                              {
                                "id": "R-AX",
                                "kind": "ax",
                                "verdict": "cannot_tell",
                                "summary": "Accessibility tree unavailable",
                                "recordedAt": 760000030.0
                              }
                            ]
                          }
                        ]
                      }
                    }
                  }
                }
              }
            }
        """.trimIndent()

        val decoded = MobileChatWire.json.decodeFromString(
            MobileChatResponse.serializer(),
            swiftPayload
        )
        val snapshot = ((decoded as MobileChatResponse.Global).response as GlobalChatResponse.Snapshot).snapshot
        val digest = snapshot.digest
        assertNotNull(digest)
        assertEquals(1, digest!!.done)
        assertEquals(1, digest.unverifiedDone)
        assertEquals(1, digest.failedProofs)

        val entries = digest.doneEntries
        assertNotNull(entries)
        assertEquals(3, entries!!.size)

        val passEntry = entries[0]
        assertEquals(UltronProofVerdict.PASS, passEntry.proofVerdict)
        assertEquals(2, passEntry.proofReceipts!!.size)
        val buildReceipt = passEntry.proofReceipts!![0]
        assertEquals("R-BUILD", buildReceipt.id)
        assertEquals(UltronProofKind.BUILD, buildReceipt.kind)
        assertEquals(UltronProofVerdict.PASS, buildReceipt.verdict)
        assertEquals("xcodebuild succeeded", buildReceipt.summary)
        assertEquals("./scripts/reload.sh --tag checkout-fix", buildReceipt.command)
        assertEquals(0, buildReceipt.exitCode)
        assertNull(buildReceipt.artifactPath)
        assertEquals(760000001.5, buildReceipt.recordedAt, 0.0001)

        val browseeReceipt = passEntry.proofReceipts!![1]
        assertEquals(UltronProofKind.BROWSEE, browseeReceipt.kind)
        assertEquals("/tmp/proof-checkout.png", browseeReceipt.artifactPath)
        assertNull(browseeReceipt.command)
        assertNull(browseeReceipt.exitCode)

        val failEntry = entries[1]
        assertEquals(UltronProofVerdict.FAIL, failEntry.proofVerdict)
        val testReceipt = failEntry.proofReceipts!!.single()
        assertEquals(UltronProofKind.TEST, testReceipt.kind)
        assertEquals(UltronProofVerdict.FAIL, testReceipt.verdict)
        assertEquals(1, testReceipt.exitCode)
        assertEquals("./gradlew testDebugUnitTest", testReceipt.command)

        val unverifiedEntry = entries[2]
        assertEquals(UltronProofVerdict.CANNOT_TELL, unverifiedEntry.proofVerdict)
        val axReceipt = unverifiedEntry.proofReceipts!!.single()
        assertEquals(UltronProofKind.AX, axReceipt.kind)
        assertEquals(UltronProofVerdict.CANNOT_TELL, axReceipt.verdict)
        assertEquals("Accessibility tree unavailable", axReceipt.summary)

        // Round-trip wire string values match Swift JSON contract.
        val encodedDigest = MobileChatWire.json.encodeToString(GlobalChatDigest.serializer(), digest)
        assertTrue(encodedDigest.contains("\"proofVerdict\":\"cannot_tell\""))
        assertTrue(encodedDigest.contains("\"kind\":\"browsee\""))
        assertTrue(encodedDigest.contains("\"unverifiedDone\":1"))
        assertTrue(encodedDigest.contains("\"failedProofs\":1"))
    }

    @Test
    fun globalChatDigest_legacyPayloadWithoutProofFieldsAndUnknownFutureEnums() {
        val legacyDigestJson = """
            {
              "headline": "1 ready",
              "needsYou": 0,
              "inProgress": 0,
              "done": 1,
              "doneEntries": [
                {
                  "id": "D-OLD",
                  "workspaceID": "W-OLD",
                  "title": "legacy-mac"
                }
              ]
            }
        """.trimIndent()

        val legacyDigest = MobileChatWire.json.decodeFromString(
            GlobalChatDigest.serializer(),
            legacyDigestJson
        )
        assertNull(legacyDigest.unverifiedDone)
        assertNull(legacyDigest.failedProofs)
        val legacyEntry = legacyDigest.doneEntries!!.single()
        assertNull(legacyEntry.proofVerdict)
        assertNull(legacyEntry.proofReceipts)

        // Unknown future proof enum values degrade safely instead of crashing snapshot decode.
        val futureReceiptJson = """
            {
              "id": "R-FUTURE",
              "kind": "quantum_verifier",
              "verdict": "inconclusive_v2",
              "summary": "Future check",
              "recordedAt": 760000100.0
            }
        """.trimIndent()
        val futureReceipt = MobileChatWire.json.decodeFromString(
            UltronProofReceipt.serializer(),
            futureReceiptJson
        )
        assertEquals(UltronProofKind.COMMAND, futureReceipt.kind)
        assertEquals(UltronProofVerdict.CANNOT_TELL, futureReceipt.verdict)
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

    @Test
    fun globalChatMessage_hasAttachedOutputRoundTrip() {
        val withOutput = GlobalChatMessage(
            id = "MSG-1",
            role = GlobalChatMessage.Role.USER,
            text = "Why did this fail?",
            date = 760000000.0,
            workspaceID = "W-1",
            surfaceID = "S-1",
            hasAttachedOutput = true
        )
        val encoded = MobileChatWire.json.encodeToString(GlobalChatMessage.serializer(), withOutput)
        assertTrue(encoded.contains("\"hasAttachedOutput\":true"))
        val decoded = MobileChatWire.json.decodeFromString(GlobalChatMessage.serializer(), encoded)
        assertEquals(withOutput, decoded)
        assertEquals(true, decoded.hasAttachedOutput)

        // Legacy payloads omitting hasAttachedOutput decode as null.
        val legacyJson = """{"id":"MSG-2","role":"user","text":"Hi","date":760000001.0}"""
        val decodedLegacy = MobileChatWire.json.decodeFromString(GlobalChatMessage.serializer(), legacyJson)
        assertNull(decodedLegacy.hasAttachedOutput)
    }

    @Test
    fun globalChatIssue_wireDecodingAndCompanionStoreLifecycle() = runTest {
        val disabledPayload = """{"global":{"_0":{"failure":{"_0":"disabled"}}}}"""
        val decodedDisabled = MobileChatWire.json.decodeFromString(
            MobileChatResponse.serializer(),
            disabledPayload
        )
        assertEquals(
            MobileChatResponse.Global(GlobalChatResponse.Failure(GlobalChatIssue.DISABLED)),
            decodedDisabled
        )

        val signInPayload = """{"global":{"_0":{"failure":{"_0":"signInRequired"}}}}"""
        val decodedSignIn = MobileChatWire.json.decodeFromString(
            MobileChatResponse.serializer(),
            signInPayload
        )
        assertEquals(
            MobileChatResponse.Global(GlobalChatResponse.Failure(GlobalChatIssue.SIGN_IN_REQUIRED)),
            decodedSignIn
        )

        val mac = PairedMac(ticket = "ticket-1", name = "Studio Mac")
        var nextGlobalResponse: GlobalChatResponse = GlobalChatResponse.Failure(GlobalChatIssue.DISABLED)
        val pushes = Channel<MobileChatPush>()
        var pending: CompletableDeferred<GlobalChatResponse>? = null
        var unauthorized = false
        val transport = object : CompanionTransport {
            override suspend fun savedMac(): PairedMac = mac
            override suspend fun pair(code: String, deviceName: String): PairedMac = mac
            override suspend fun forget() = Unit
            override suspend fun request(request: MobileChatRequest, mac: PairedMac): MobileChatResponse =
                when (request) {
                    MobileChatRequest.List -> MobileChatResponse.Snapshot(
                        MobileChatSnapshot(
                            repositories = listOf(MobileChatRepository("R1", "Synthetic")),
                            jobs = emptyList(),
                            supportsGlobalChat = true,
                            supportsLiveTerminal = true,
                            supportsPush = true
                        )
                    )
                    is MobileChatRequest.Global -> {
                        if (unauthorized) throw CompanionIssue.Refused(MobileChatFailure.UNAUTHORIZED)
                        MobileChatResponse.Global(pending?.await() ?: nextGlobalResponse)
                    }
                    else -> MobileChatResponse.Paired
                }
            override fun pushes(epoch: String?, after: Long?, mac: PairedMac): Flow<MobileChatPush> =
                pushes.receiveAsFlow()
            override fun liveTerminal(workspaceID: String, surfaceID: String?, mac: PairedMac): Flow<LiveTerminalFrame> =
                emptyFlow()
            override suspend fun disconnect() = Unit
        }

        val keystore = InMemoryKeystoreStorage()
        val store = CompanionStore(transport, keystore, backgroundScope)

        store.launch()
        assertNull(store.state.value.globalSnapshot)
        assertEquals(GlobalChatIssue.DISABLED, store.state.value.globalIssue)

        nextGlobalResponse = GlobalChatResponse.Failure(GlobalChatIssue.SIGN_IN_REQUIRED)
        store.refreshGlobalSnapshot()
        assertEquals(GlobalChatIssue.SIGN_IN_REQUIRED, store.state.value.globalIssue)

        val snapshot = GlobalChatSnapshot(
            messages = emptyList(),
            hasEarlier = false,
            workspaces = emptyList(),
            events = emptyList(),
            seenThrough = 0L,
            provider = GlobalChatProvider.CLAUDE,
            providerRevision = "REV-1",
            busy = false,
            supportsLiveTerminal = true,
            supportsDirectTaskLaunch = true,
            allowsTerminalControl = true
        )
        nextGlobalResponse = GlobalChatResponse.Snapshot(snapshot)
        store.refreshGlobalSnapshot()
        assertEquals(snapshot, store.state.value.globalSnapshot)
        assertNull(store.state.value.globalIssue)

        nextGlobalResponse = GlobalChatResponse.Failure(GlobalChatIssue.UNAVAILABLE)
        store.refreshGlobalSnapshot()
        assertEquals(GlobalChatIssue.UNAVAILABLE, store.state.value.globalIssue)
        assertEquals(snapshot, store.state.value.globalSnapshot)
        assertTrue(store.state.value.supportsLiveTerminal)
        assertTrue(store.state.value.canUseGlobalChat)

        val input = GlobalChatRequest.Input("workspace", "surface", text = "test")
        val fresh = GlobalChatResponse.Snapshot(snapshot.copy(providerRevision = "REV-2"))
        for (fromPush in listOf(true, false)) {
            val delayed = CompletableDeferred<GlobalChatResponse>()
            pending = delayed
            val typing = async(start = CoroutineStart.UNDISPATCHED) { store.global(input) }
            val poll = async(start = CoroutineStart.UNDISPATCHED) { store.global(GlobalChatRequest.Snapshot) }
            pending = null
            if (fromPush) {
                pushes.send(MobileChatPush("epoch", 1, MobileChatPush.Topic.GLOBAL, MobileChatResponse.Global(fresh)))
            } else {
                nextGlobalResponse = fresh
                store.refreshGlobalSnapshot()
            }
            delayed.complete(GlobalChatResponse.Failure(GlobalChatIssue.DISABLED))
            assertEquals(GlobalChatResponse.Failure(GlobalChatIssue.STALE), typing.await())
            assertEquals(fresh, poll.await())
            assertEquals(fresh.snapshot, store.state.value.globalSnapshot)
            assertNull(store.state.value.globalIssue)
        }

        // A refused command doesn't withdraw permission to read Global Chat.
        nextGlobalResponse = GlobalChatResponse.Failure(GlobalChatIssue.UNAVAILABLE)
        assertEquals(GlobalChatResponse.Failure(GlobalChatIssue.UNAVAILABLE), store.global(input))
        assertEquals(fresh.snapshot, store.state.value.globalSnapshot)
        assertNull(store.state.value.globalIssue)

        pending = CompletableDeferred<GlobalChatResponse>().apply { completeExceptionally(CompanionIssue.Unreachable) }
        store.refreshGlobalSnapshot()
        pending = null
        assertEquals(GlobalChatIssue.UNAVAILABLE, store.state.value.globalIssue)
        assertEquals(fresh.snapshot, store.state.value.globalSnapshot)

        fun assertAccessCleared() {
            assertEquals(GlobalChatIssue.DISABLED, store.state.value.globalIssue)
            assertNull(store.state.value.globalSnapshot)
            assertFalse(store.state.value.supportsLiveTerminal)
            assertFalse(store.state.value.canUseGlobalChat)
        }

        nextGlobalResponse = GlobalChatResponse.Failure(GlobalChatIssue.DISABLED)
        store.refreshGlobalSnapshot()
        assertAccessCleared()
        store.refresh()
        assertAccessCleared()
        nextGlobalResponse = GlobalChatResponse.Snapshot(snapshot)
        store.refreshGlobalSnapshot()
        assertNotNull(store.state.value.globalSnapshot)
        // An earlier poll completing first must not supersede a newer withdrawal.
        val earlier = CompletableDeferred<GlobalChatResponse>()
        pending = earlier
        val poll = async(start = CoroutineStart.UNDISPATCHED) { store.global(GlobalChatRequest.Snapshot) }
        val later = CompletableDeferred<GlobalChatResponse>()
        pending = later
        val command = async(start = CoroutineStart.UNDISPATCHED) { store.global(input) }
        pending = null
        earlier.complete(fresh)
        assertEquals(fresh, poll.await())
        nextGlobalResponse = GlobalChatResponse.Failure(GlobalChatIssue.DISABLED)
        later.complete(nextGlobalResponse)
        assertEquals(nextGlobalResponse, command.await())
        assertAccessCleared()
        nextGlobalResponse = GlobalChatResponse.Snapshot(snapshot)
        store.refreshGlobalSnapshot()
        unauthorized = true
        store.refreshGlobalSnapshot()
        assertAccessCleared()

        store.forgetMac()
        assertNull(store.state.value.globalIssue)
        assertNull(store.state.value.globalSnapshot)
    }
}
