import XCTest

#if canImport(Programa_DEV)
@testable import Programa_DEV
#elseif canImport(Programa)
@testable import Programa
#endif

final class WorkspaceCIFailureTriggerTests: XCTestCase {
    private let shaA = String(repeating: "a", count: 40)
    private let shaB = String(repeating: "b", count: 40)

    // MARK: - Deduplication

    func testDeduplicatesPerWorkspaceAndHeadSHA() {
        var dedup = CIFailureDeduplicator()
        let ws1 = UUID()
        let ws2 = UUID()

        XCTAssertEqual(
            dedup.evaluate(workspaceID: ws1, status: .open, checks: .fail, headSHA: shaA),
            .trigger(headSHA: shaA)
        )
        XCTAssertEqual(
            dedup.evaluate(workspaceID: ws1, status: .open, checks: .fail, headSHA: shaA),
            .deduplicated
        )
        // Same SHA in a different workspace triggers independently.
        XCTAssertEqual(
            dedup.evaluate(workspaceID: ws2, status: .open, checks: .fail, headSHA: shaA),
            .trigger(headSHA: shaA)
        )
        // Flapping pending on the same failing SHA does not reset deduplication.
        XCTAssertEqual(
            dedup.evaluate(workspaceID: ws1, status: .open, checks: .pending, headSHA: shaA),
            .ignore
        )
        XCTAssertEqual(
            dedup.evaluate(workspaceID: ws1, status: .open, checks: .fail, headSHA: shaA),
            .deduplicated
        )
    }

    func testResetsWhenNewCommitLandsOrChecksPassOrPRCloses() {
        var dedup = CIFailureDeduplicator()
        let ws = UUID()

        XCTAssertEqual(
            dedup.evaluate(workspaceID: ws, status: .open, checks: .fail, headSHA: shaA),
            .trigger(headSHA: shaA)
        )
        // New failing commit triggers immediately.
        XCTAssertEqual(
            dedup.evaluate(workspaceID: ws, status: .open, checks: .fail, headSHA: shaB),
            .trigger(headSHA: shaB)
        )
        XCTAssertEqual(dedup.lastTriggeredSHA(for: ws), shaB)

        // Passing checks reset state so a subsequent failure on the same SHA triggers again.
        XCTAssertEqual(
            dedup.evaluate(workspaceID: ws, status: .open, checks: .pass, headSHA: shaB),
            .reset
        )
        XCTAssertNil(dedup.lastTriggeredSHA(for: ws))
        XCTAssertEqual(
            dedup.evaluate(workspaceID: ws, status: .open, checks: .fail, headSHA: shaB),
            .trigger(headSHA: shaB)
        )

        // New commit arriving as pending resets prior failing SHA.
        XCTAssertEqual(
            dedup.evaluate(workspaceID: ws, status: .open, checks: .pending, headSHA: shaA),
            .reset
        )
        XCTAssertNil(dedup.lastTriggeredSHA(for: ws))

        // Merging or closing resets state.
        XCTAssertEqual(
            dedup.evaluate(workspaceID: ws, status: .open, checks: .fail, headSHA: shaA),
            .trigger(headSHA: shaA)
        )
        XCTAssertEqual(
            dedup.evaluate(workspaceID: ws, status: .merged, checks: .fail, headSHA: shaA),
            .reset
        )
        XCTAssertNil(dedup.lastTriggeredSHA(for: ws))
    }

    func testIgnoresMissingOrMalformedSHA() {
        var dedup = CIFailureDeduplicator()
        let ws = UUID()
        XCTAssertEqual(dedup.evaluate(workspaceID: ws, status: .open, checks: .fail, headSHA: nil), .ignore)
        XCTAssertEqual(dedup.evaluate(workspaceID: ws, status: .open, checks: .fail, headSHA: "not-hex"), .ignore)
        XCTAssertEqual(dedup.evaluate(workspaceID: ws, status: .open, checks: .fail, headSHA: "abc"), .ignore)
    }

    // MARK: - Log Tail Extraction, Byte Capping & Scrubbing

    func testScrubsSecretsTokensURLsPathsAndANSI() {
        let raw = """
        \u{001B}[31mFAIL\u{001B}[0m testAuthFlow
        ghp_1234567890abcdef1234567890abcdef1234
        github_pat_11ABCDEFGH0123456789_secretValueHere
        sk-proj-abcdefghijklmnopqrstuvwxyz123456
        AKIAIOSFODNN7EXAMPLE
        Authorization: Bearer eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTYifQ.signaturevalue12345
        API_KEY=super_secret_value_99
        "password": "hunter2-secret"
        -----BEGIN RSA PRIVATE KEY-----
        MIIEowIBAAKCAQEAsecretkeymaterialhere
        -----END RSA PRIVATE KEY-----
        https://alice:topsecret@ci.example.com/run/42?token=abc
        /Users/alice/dev/private-repo/Sources/Auth.swift:42
        ~/secret/.env
        C:\\Users\\runner\\secret\\key.pem
        opaqueTokenValue0123456789abcdef
        AssertionError: expected 200 got 500
        """

        let scrubbed = CIFailureLogScrubber.scrub(raw)

        XCTAssertFalse(scrubbed.contains("\u{001B}"))
        XCTAssertFalse(scrubbed.contains("ghp_1234567890"))
        XCTAssertFalse(scrubbed.contains("github_pat_"))
        XCTAssertFalse(scrubbed.contains("sk-proj-"))
        XCTAssertFalse(scrubbed.contains("AKIAIOSFODNN7EXAMPLE"))
        XCTAssertFalse(scrubbed.contains("eyJhbGciOiJIUzI1NiJ9"))
        XCTAssertFalse(scrubbed.contains("super_secret_value_99"))
        XCTAssertFalse(scrubbed.contains("hunter2-secret"))
        XCTAssertFalse(scrubbed.contains("MIIEowIBAAKCAQEA"))
        XCTAssertFalse(scrubbed.contains("topsecret"))
        XCTAssertFalse(scrubbed.contains("/Users/alice"))
        XCTAssertFalse(scrubbed.contains("~/secret/.env"))
        XCTAssertFalse(scrubbed.contains("C:\\Users\\runner"))
        XCTAssertFalse(scrubbed.contains("opaqueTokenValue0123456789abcdef"))
        XCTAssertTrue(scrubbed.contains("[REDACTED]"))
        XCTAssertTrue(scrubbed.contains("FAIL testAuthFlow"))
        XCTAssertTrue(scrubbed.contains("AssertionError: expected 200 got 500"))
    }

    func testLogTailExtractionCapsUTF8BytesAndPreservesTail() {
        let lines = (1...200).map { "line \($0): failure detail payload padding text" }
        let fullLog = lines.joined(separator: "\n")

        let tailDefault = CIFailureLogScrubber.extractTail(fullLog)
        XCTAssertLessThanOrEqual(tailDefault.utf8.count, CIFailureLogScrubber.maxLogExcerptBytes)
        XCTAssertTrue(tailDefault.hasPrefix("…\n"))
        XCTAssertTrue(tailDefault.contains("line 200: failure detail payload padding text"))
        XCTAssertFalse(tailDefault.contains("line 1: failure detail"))

        // Single huge multibyte line stays strictly within small byte cap and valid UTF-8.
        let multibyte = String(repeating: "テスト失敗🔥", count: 500)
        let capped = CIFailureLogScrubber.extractTail(multibyte, maxBytes: 128)
        XCTAssertLessThanOrEqual(capped.utf8.count, 128)
        XCTAssertTrue(capped.hasPrefix("…"))
        XCTAssertNotNil(String(data: Data(capped.utf8), encoding: .utf8))
    }

    func testBuildPromptTextRespectsFollowUpContractAndByteCap() {
        let hugeLog = (1...300).map { "step \($0): AssertionError expected true" }.joined(separator: "\n")
        let prompt = CIFailureLogScrubber.buildPromptText(
            prNumber: 123,
            headSHA: shaA,
            failingChecks: ["macOS Build", "Unit Tests"],
            logExcerpt: hugeLog
        )

        XCTAssertLessThanOrEqual(prompt.utf8.count, CIFailureLogScrubber.maxPromptBytes)
        XCTAssertTrue(GlobalWorkspaceAccess.acceptsFollowUp(prompt))
        XCTAssertTrue(prompt.contains("PR #123"))
        XCTAssertTrue(prompt.contains("macOS Build"))
        XCTAssertTrue(prompt.contains("step 300: AssertionError expected true"))
    }

    // MARK: - Fetcher Parsing & Bounded Fallback

    func testFetcherParsesFailingChecksRunsLogFailedAndScrubsOutput() {
        let checksJSON = """
        [
          {"name":"Lint","bucket":"pass","state":"SUCCESS","link":"https://github.com/org/repo/actions/runs/111/job/1"},
          {"name":"Unit Tests","bucket":"fail","state":"FAILURE","link":"https://github.com/org/repo/actions/runs/987654321/job/2"},
          {"name":"Build","bucket":"fail","state":"FAILURE","link":"https://github.com/org/repo/actions/runs/987654321/job/3"}
        ]
        """
        let failedLog = """
        Running tests in /Users/ci/work/org/repo
        TOKEN=ghp_1234567890abcdef1234567890abcdef1234
        XCTAssertEqual failed: ("1") is not equal to ("2")
        """

        final class ArgRecorder: @unchecked Sendable {
            private let lock = NSLock()
            private var entries: [[String]] = []
            func append(_ args: [String]) {
                lock.lock()
                entries.append(args)
                lock.unlock()
            }
            var values: [[String]] {
                lock.lock()
                defer { lock.unlock() }
                return entries
            }
        }

        let ws = UUID()
        let surface = UUID()
        let recordedArgs = ArgRecorder()
        let packet = CIFailureFetcher.fetchPacket(
            workspaceID: ws,
            surfaceID: surface,
            prNumber: 77,
            repoSlug: "org/repo",
            headSHA: shaA,
            directory: "/tmp",
            runner: { args, _, timeout, stdoutLimit, _ in
                recordedArgs.append(args)
                XCTAssertEqual(timeout, CIFailureFetcher.defaultTimeout)
                XCTAssertEqual(stdoutLimit, CIFailureFetcher.defaultStdoutLimit)
                if args.first == "pr" {
                    return CanonicalSubprocessResult(stdout: checksJSON, stderr: "", exitStatus: 8, outcome: .exited)
                }
                return CanonicalSubprocessResult(stdout: failedLog, stderr: "", exitStatus: 0, outcome: .exited)
            }
        )

        XCTAssertEqual(recordedArgs.values.count, 2)
        XCTAssertEqual(recordedArgs.values[1], ["run", "view", "987654321", "--repo", "org/repo", "--log-failed"])
        XCTAssertEqual(packet.workspaceID, ws)
        XCTAssertEqual(packet.surfaceID, surface)
        XCTAssertEqual(packet.prNumber, 77)
        XCTAssertEqual(packet.headSHA, shaA)
        XCTAssertEqual(packet.failingChecks, ["Unit Tests", "Build"])
        XCTAssertFalse(packet.logExcerpt.contains("ghp_1234567890"))
        XCTAssertFalse(packet.logExcerpt.contains("/Users/ci"))
        XCTAssertTrue(packet.logExcerpt.contains("XCTAssertEqual failed"))
        XCTAssertTrue(GlobalWorkspaceAccess.acceptsFollowUp(packet.promptText))
    }

    func testFetcherFallsBackToSummaryOnLogTimeoutAndRejectsMalformedRunID() {
        XCTAssertNil(CIFailureFetcher.extractRunID(from: "https://github.com/org/repo/actions/runs/--flag/job/1"))
        XCTAssertEqual(CIFailureFetcher.extractRunID(from: "https://github.com/org/repo/actions/runs/424242/job/9"), "424242")

        let checksJSON = """
        [{"name":"CI Build","bucket":"fail","state":"FAILURE","link":"https://github.com/org/repo/actions/runs/555/job/1"}]
        """
        let packet = CIFailureFetcher.fetchPacket(
            workspaceID: UUID(),
            surfaceID: UUID(),
            prNumber: 9,
            repoSlug: "org/repo",
            headSHA: shaB,
            directory: "/tmp",
            runner: { args, _, _, _, _ in
                if args.first == "pr" {
                    return CanonicalSubprocessResult(stdout: checksJSON, stderr: "", exitStatus: 8, outcome: .exited)
                }
                return CanonicalSubprocessResult(stdout: nil, stderr: nil, exitStatus: nil, outcome: .timedOut)
            }
        )

        XCTAssertEqual(packet.failingChecks, ["CI Build"])
        XCTAssertTrue(packet.logExcerpt.contains("CI Build"))
        XCTAssertTrue(packet.logExcerpt.contains("unavailable"))
        XCTAssertTrue(GlobalWorkspaceAccess.acceptsFollowUp(packet.promptText))
    }

    // MARK: - Safe Delivery Guard

    private func readyState(
        isPrivate: Bool = false,
        surfaceExists: Bool = true,
        isAuth: Bool = false,
        hasOtherPrompt: Bool = false,
        agentState: AgentActivityState? = .idle,
        canAutoSubmit: Bool = true,
        hasDraft: Bool = false,
        isShellPromptIdle: Bool = false
    ) -> CIFailureDeliveryReadiness {
        CIFailureDeliveryReadiness(
            isPrivateWorkspace: isPrivate,
            surfaceExists: surfaceExists,
            isShowingAuthPrompt: isAuth,
            hasOtherPromptHold: hasOtherPrompt,
            agentState: agentState,
            canAutoSubmit: canAutoSubmit,
            hasUnsentDraft: hasDraft,
            isShellPromptIdle: isShellPromptIdle
        )
    }

    func testDeliveryGuardRefusesBusyAuthPrivateDraftAndNonReadyTargets() {
        let validPrompt = "CI checks failed on PR #42. Please investigate."

        XCTAssertNil(CIFailureDeliveryGuard.refusal(for: readyState(), promptText: validPrompt))
        XCTAssertEqual(
            CIFailureDeliveryGuard.refusal(for: readyState(isPrivate: true), promptText: validPrompt),
            .privateWorkspace
        )
        XCTAssertEqual(
            CIFailureDeliveryGuard.refusal(for: readyState(isAuth: true), promptText: validPrompt),
            .authPromptShowing
        )
        XCTAssertEqual(
            CIFailureDeliveryGuard.refusal(for: readyState(agentState: .working), promptText: validPrompt),
            .agentBusy
        )
        XCTAssertEqual(
            CIFailureDeliveryGuard.refusal(for: readyState(hasOtherPrompt: true), promptText: validPrompt),
            .promptHoldShowing
        )
        XCTAssertEqual(
            CIFailureDeliveryGuard.refusal(for: readyState(agentState: nil), promptText: validPrompt),
            .agentNotReady
        )
        XCTAssertEqual(
            CIFailureDeliveryGuard.refusal(for: readyState(agentState: .blocked), promptText: validPrompt),
            .agentNotReady
        )
        XCTAssertEqual(
            CIFailureDeliveryGuard.refusal(for: readyState(canAutoSubmit: false), promptText: validPrompt),
            .agentNotReady
        )
        XCTAssertEqual(
            CIFailureDeliveryGuard.refusal(for: readyState(isShellPromptIdle: true), promptText: validPrompt),
            .agentNotReady
        )
        XCTAssertEqual(
            CIFailureDeliveryGuard.refusal(for: readyState(hasDraft: true), promptText: validPrompt),
            .draftInProgress
        )
        XCTAssertEqual(
            CIFailureDeliveryGuard.refusal(for: readyState(), promptText: "/dangerous-slash-command"),
            .invalidPrompt
        )
    }

    // MARK: - Coordinator & Event Route Integration

    @MainActor
    func testCoordinatorRefusesUnsafeDeliveryAndDeliversWhenIdle() {
        let ws = UUID()
        let surface = UUID()
        var currentReadiness = readyState(agentState: .working)
        var deliveredPrompts: [(UUID, UUID, String)] = []
        var postedNotifications: [(UUID, String, String)] = []
        var emittedEvents: [RouteEvent] = []
        var isPrivate = false

        let coordinator = WorkspaceCIFailureTrigger(environment: .init(
            isPrivateWorkspace: { _ in isPrivate },
            workspaceTitle: { _ in "programa" },
            surfaceTitle: { _, _ in "claude" },
            deliveryReadiness: { _, _ in currentReadiness },
            deliverPrompt: { w, s, text in
                deliveredPrompts.append((w, s, text))
                return true
            },
            postNotification: { w, _, title, _, body in
                postedNotifications.append((w, title, body))
            },
            emitRouteEvent: { emittedEvents.append($0) },
            noteChange: {},
            fetchPacket: { w, s, pr, _, sha, _ in
                CIFailurePacket(
                    workspaceID: w, surfaceID: s, prNumber: pr, headSHA: sha,
                    failingChecks: ["Unit Tests"], logExcerpt: "AssertionError",
                    promptText: "CI checks failed on PR #\(pr)."
                )
            },
            now: { Date(timeIntervalSince1970: 1_700_000_000) }
        ))

        let packet = CIFailurePacket(
            workspaceID: ws,
            surfaceID: surface,
            prNumber: 42,
            headSHA: shaA,
            failingChecks: ["Unit Tests"],
            logExcerpt: "AssertionError: boom",
            promptText: "CI checks failed on PR #42. Please investigate."
        )

        XCTAssertTrue(coordinator.completeCIFailureFetch(packet))
        XCTAssertEqual(postedNotifications.count, 1)
        XCTAssertEqual(emittedEvents.first?.topic, "ci/\(ws.uuidString)/failed")

        let attention = coordinator.attentionItems(visibleWorkspaceIDs: [ws])
        XCTAssertEqual(attention.count, 1)
        XCTAssertEqual(attention[0].kind, .ask)
        XCTAssertEqual(attention[0].ask?.options, [WorkspaceCIFailureTrigger.defaultFeedActionLabel])

        let itemID = attention[0].id

        // Busy agent -> refused, item stays pending, nothing typed.
        XCTAssertEqual(coordinator.handleAskOption(itemID: itemID, option: 0), .refused(.agentBusy))
        XCTAssertTrue(deliveredPrompts.isEmpty)
        XCTAssertTrue(coordinator.hasPendingItem(itemID))

        // Auth prompt showing -> refused, item stays pending, nothing typed.
        currentReadiness = readyState(isAuth: true)
        XCTAssertEqual(coordinator.handleAskOption(itemID: itemID, option: 0), .refused(.authPromptShowing))
        XCTAssertTrue(deliveredPrompts.isEmpty)
        XCTAssertTrue(coordinator.hasPendingItem(itemID))

        // Idle ready agent -> delivered once, item settled.
        currentReadiness = readyState()
        XCTAssertEqual(coordinator.handleAskOption(itemID: itemID, option: 0), .delivered)
        XCTAssertEqual(deliveredPrompts.count, 1)
        XCTAssertEqual(deliveredPrompts[0].2, packet.promptText)
        XCTAssertFalse(coordinator.hasPendingItem(itemID))

        // Private workspace refuses enqueue and delivery.
        isPrivate = true
        XCTAssertFalse(coordinator.completeCIFailureFetch(packet))
        XCTAssertTrue(coordinator.pendingItems.isEmpty)
    }

    @MainActor
    func testEventRouteAttentionActionEnqueuesWithoutStealingFocus() throws {
        let ws = UUID()
        let surface = UUID()
        let json = """
        {
          "routes": [
            {
              "name": "ci-attention",
              "on": "ci/+/failed",
              "attention": {
                "title": "CI failed on PR #{{pr_number}}",
                "body": "{{failing_checks}}",
                "actionLabel": "Feed CI failure to agent",
                "prompt": "Fix CI on PR #{{pr_number}} commit {{head_sha}}"
              }
            }
          ]
        }
        """
        let config = try ProgramaConfigStore.decodeConfig(Data(json.utf8))
        XCTAssertTrue(config.routeIssues.isEmpty)
        XCTAssertEqual(config.routes.count, 1)

        var enqueued: [WorkspaceAttentionTriggerPayload] = []
        let engine = RouteEngine(
            now: { Date(timeIntervalSince1970: 1_700_000_000) },
            scheduleWake: { _, _ in },
            modelFields: { _ in [:] },
            deferWork: { $0() },
            blockedSurfaces: { [] }
        )
        let actions = RouteActions(environment: RouteActionEnvironment(
            notify: { _ in },
            postAppNotification: { _, _ in },
            hasReviewPanel: { _, _ in false },
            agentTarget: { _, _ in nil },
            openReview: { _ in nil },
            run: { _ in CanonicalSubprocessResult(stdout: "", stderr: "", exitStatus: 0, outcome: .exited) },
            offMain: { $0() },
            onMain: { body in MainActor.assumeIsolated { body() } },
            loginShell: { "/bin/zsh" },
            now: { Date(timeIntervalSince1970: 1_700_000_000) },
            enqueueAttention: { enqueued.append($0) }
        ))
        engine.executor = actions
        engine.install(routes: config.routes, issues: config.routeIssues, source: .debugOverride)

        engine.ingest(RouteEvent(
            topic: "ci/\(ws.uuidString)/failed",
            fields: [
                "workspace_id": ws.uuidString,
                "surface_id": surface.uuidString,
                "pr_number": "88",
                "head_sha": shaA,
                "failing_checks": "macOS Build",
            ]
        ))

        XCTAssertEqual(enqueued.count, 1)
        XCTAssertEqual(enqueued[0].workspaceID, ws)
        XCTAssertEqual(enqueued[0].surfaceID, surface)
        XCTAssertEqual(enqueued[0].title, "CI failed on PR #88")
        XCTAssertEqual(enqueued[0].summary, "macOS Build")
        XCTAssertEqual(enqueued[0].actionLabel, "Feed CI failure to agent")
        XCTAssertEqual(enqueued[0].promptText, "Fix CI on PR #88 commit \(shaA)")

        // Free-text field in attention.prompt is rejected at load time (untrusted-text guard).
        let badJSON = """
        {
          "routes": [
            {
              "name": "unsafe-attention",
              "on": "ci/+/failed",
              "attention": {
                "title": "CI failed",
                "prompt": "Fix {{body}}"
              }
            }
          ]
        }
        """
        let badConfig = try ProgramaConfigStore.decodeConfig(Data(badJSON.utf8))
        XCTAssertTrue(badConfig.routes.isEmpty)
        XCTAssertEqual(badConfig.routeIssues.count, 1)
        XCTAssertTrue(badConfig.routeIssues[0].message.contains("free-text field"))
    }
}
