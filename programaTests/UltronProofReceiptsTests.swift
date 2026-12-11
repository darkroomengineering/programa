import XCTest

#if canImport(Programa_DEV)
@testable import Programa_DEV
#elseif canImport(Programa)
@testable import Programa
#endif

final class UltronProofReceiptsTests: XCTestCase {
    private var tempDirectories: [URL] = []

    override func tearDown() {
        for directory in tempDirectories {
            try? FileManager.default.removeItem(at: directory)
        }
        tempDirectories.removeAll()
        super.tearDown()
    }

    // MARK: - UltronProofReceipt.fromExitCode & rollup

    func testFromExitCodeMapsZeroNonZeroAndNil() {
        let recordedAt = Date(timeIntervalSince1970: 1_750_000_000)

        let passReceipt = UltronProofReceipt.fromExitCode(
            0,
            kind: .test,
            command: "cargo test",
            summary: "All 42 Rust tests passed",
            artifactPath: "/tmp/test.log",
            recordedAt: recordedAt
        )
        XCTAssertEqual(passReceipt.verdict, .pass)
        XCTAssertEqual(passReceipt.kind, .test)
        XCTAssertEqual(passReceipt.exitCode, 0)
        XCTAssertEqual(passReceipt.command, "cargo test")
        XCTAssertEqual(passReceipt.summary, "All 42 Rust tests passed")
        XCTAssertEqual(passReceipt.artifactPath, "/tmp/test.log")
        XCTAssertEqual(passReceipt.recordedAt, recordedAt)

        let failReceipt = UltronProofReceipt.fromExitCode(
            1,
            kind: .build,
            command: "swiftc -parse",
            summary: "Build exited with code 1",
            recordedAt: recordedAt
        )
        XCTAssertEqual(failReceipt.verdict, .fail)
        XCTAssertEqual(failReceipt.exitCode, 1)

        let unknownReceipt = UltronProofReceipt.fromExitCode(
            nil,
            kind: .command,
            command: "check-ui",
            summary: "Command timed out before exit code",
            recordedAt: recordedAt
        )
        XCTAssertEqual(unknownReceipt.verdict, .cannotTell)
        XCTAssertNil(unknownReceipt.exitCode)
    }

    func testRollupIsDeterministicAndFailClosed() throws {
        let t0 = Date(timeIntervalSince1970: 1_750_000_000)
        let buildPass = UltronProofReceipt(kind: .build, verdict: .pass, summary: "Build passed", recordedAt: t0)
        let testPass = UltronProofReceipt(kind: .test, verdict: .pass, summary: "Tests passed", recordedAt: t0)
        let browseeUnknown = UltronProofReceipt(kind: .browsee, verdict: .cannotTell, summary: "Browser unavailable", recordedAt: t0)
        let axFail = UltronProofReceipt(kind: .ax, verdict: .fail, summary: "AX button missing", recordedAt: t0)

        XCTAssertEqual(UltronProofReceipt.rollup([]), .cannotTell)
        XCTAssertEqual(UltronProofReceipt.rollup([buildPass]), .pass)
        XCTAssertEqual(UltronProofReceipt.rollup([buildPass, testPass]), .pass)
        XCTAssertEqual(UltronProofReceipt.rollup([buildPass, browseeUnknown]), .cannotTell)
        XCTAssertEqual(UltronProofReceipt.rollup([buildPass, axFail]), .fail)
        XCTAssertEqual(UltronProofReceipt.rollup([buildPass, browseeUnknown, axFail]), .fail)

        // Verify wire rawValue for cannotTell is "cannot_tell".
        let encoded = try JSONEncoder().encode(UltronProofVerdict.cannotTell)
        XCTAssertEqual(String(decoding: encoded, as: UTF8.self), "\"cannot_tell\"")
    }

    func testEffectiveProofVerdictPrefersReceiptsOverStoredVerdict() {
        let wsID = UUID()
        let surfaceID = UUID()
        let t0 = Date(timeIntervalSince1970: 1_750_000_000)

        let unannotated = UltronTurnTrace(
            workspaceID: wsID,
            surfaceID: surfaceID,
            provider: "claude",
            model: "claude-opus-4-6",
            startedAt: t0,
            endedAt: t0.addingTimeInterval(2),
            durationMs: 2_000,
            inputTokens: 100,
            outputTokens: 50
        )
        XCTAssertEqual(unannotated.effectiveProofVerdict, .cannotTell)

        let verdictOnly = UltronTurnTrace(
            workspaceID: wsID,
            surfaceID: surfaceID,
            provider: "claude",
            model: "claude-opus-4-6",
            startedAt: t0,
            endedAt: t0.addingTimeInterval(2),
            durationMs: 2_000,
            inputTokens: 100,
            outputTokens: 50,
            proofReceipts: nil,
            proofVerdict: .pass
        )
        XCTAssertEqual(verdictOnly.effectiveProofVerdict, .pass)

        let mismatchedReceipts = UltronTurnTrace(
            workspaceID: wsID,
            surfaceID: surfaceID,
            provider: "claude",
            model: "claude-opus-4-6",
            startedAt: t0,
            endedAt: t0.addingTimeInterval(2),
            durationMs: 2_000,
            inputTokens: 100,
            outputTokens: 50,
            proofReceipts: [UltronProofReceipt(kind: .test, verdict: .fail, summary: "1 test failed", recordedAt: t0)],
            proofVerdict: .pass
        )
        XCTAssertEqual(mismatchedReceipts.effectiveProofVerdict, .fail)
    }

    // MARK: - UltronTurnTraceStore.attachProofReceipt

    func testTurnTraceStoreAttachProofReceiptCreatesUpdatesCapsAndPersists() throws {
        let dir = try makeTempDirectory(prefix: "ultron-proof-traces")
        let traceURL = dir.appendingPathComponent("ultron-turn-traces.json")
        let ledgerURL = dir.appendingPathComponent("ultron-usage-ledger.json")
        let ledger = UltronUsageLedger(fileURL: ledgerURL)
        let store = UltronTurnTraceStore(fileURL: traceURL, maxEntries: 10)

        let wsA = UUID()
        let surfaceA = UUID()
        let wsB = UUID()
        let surfaceB = UUID()
        let t0 = Date(timeIntervalSince1970: 1_750_000_000)

        // 1. No trace exists yet for (wsA, surfaceA) -> creates a minimal completed trace with the receipt.
        let r1 = UltronProofReceipt.fromExitCode(0, kind: .build, command: "build", summary: "Build green", recordedAt: t0)
        let created = try XCTUnwrap(store.attachProofReceipt(r1, workspaceID: wsA, surfaceID: surfaceA))
        XCTAssertEqual(created.workspaceID, wsA)
        XCTAssertEqual(created.surfaceID, surfaceA)
        XCTAssertEqual(created.status, "completed")
        XCTAssertEqual(created.proofVerdict, .pass)
        XCTAssertEqual(created.proofReceipts, [r1])
        XCTAssertEqual(store.latestTrace(workspaceID: wsA, surfaceID: surfaceA)?.id, created.id)

        // 2. Explicit unknown traceID returns nil without creating a trace.
        XCTAssertNil(store.attachProofReceipt(r1, traceID: UUID(), workspaceID: wsA, surfaceID: surfaceA))

        // 3. Updating an existing recorded trace by traceID and by (workspaceID, surfaceID).
        let existingTrace = UltronTurnTrace(
            workspaceID: wsB,
            surfaceID: surfaceB,
            provider: "codex",
            model: "gpt-5.4",
            startedAt: t0,
            endedAt: t0.addingTimeInterval(5),
            durationMs: 5_000,
            inputTokens: 400,
            outputTokens: 120,
            summary: "Implemented feature",
            status: "completed",
            proofVerdict: .cannotTell
        )
        store.record(existingTrace, ledger: ledger)

        // Attach 25 receipts to verify the 20-receipt cap and rollup behavior.
        let failAtIndex0 = UltronProofReceipt.fromExitCode(
            1,
            kind: .test,
            command: "test-0",
            summary: "Initial failure",
            recordedAt: t0.addingTimeInterval(6)
        )
        let afterFail = try XCTUnwrap(
            store.attachProofReceipt(failAtIndex0, traceID: existingTrace.id, workspaceID: wsB, surfaceID: surfaceB)
        )
        XCTAssertEqual(afterFail.proofVerdict, .fail)

        for index in 1...24 {
            let receipt = UltronProofReceipt.fromExitCode(
                0,
                kind: .test,
                command: "test-\(index)",
                summary: "Pass #\(index)",
                recordedAt: t0.addingTimeInterval(Double(6 + index))
            )
            store.attachProofReceipt(receipt, workspaceID: wsB, surfaceID: surfaceB)
        }

        // Reload from disk and verify persistence, 20-receipt cap, and recomputed verdict.
        let reloaded = UltronTurnTraceStore(fileURL: traceURL, maxEntries: 10)
        let reloadedWsA = try XCTUnwrap(reloaded.latestTrace(workspaceID: wsA, surfaceID: surfaceA))
        XCTAssertEqual(reloadedWsA.proofReceipts?.count, 1)
        XCTAssertEqual(reloadedWsA.proofVerdict, .pass)

        let reloadedWsB = try XCTUnwrap(reloaded.latestTrace(workspaceID: wsB, surfaceID: surfaceB))
        XCTAssertEqual(reloadedWsB.id, existingTrace.id)
        XCTAssertEqual(reloadedWsB.proofReceipts?.count, UltronTurnTraceStore.maxReceiptsPerTrace)
        XCTAssertEqual(reloadedWsB.proofReceipts?.first?.summary, "Pass #5")
        XCTAssertEqual(reloadedWsB.proofReceipts?.last?.summary, "Pass #24")
        XCTAssertEqual(reloadedWsB.proofVerdict, .pass)
    }

    func testActiveTurnReceiptsBindAtomicallyWithoutMutatingPriorCompletedTrace() throws {
        let dir = try makeTempDirectory(prefix: "ultron-active-turn-proof")
        let traceURL = dir.appendingPathComponent("traces.json")
        let ledger = UltronUsageLedger(fileURL: dir.appendingPathComponent("ledger.json"))
        let store = UltronTurnTraceStore(fileURL: traceURL)

        let wsID = UUID()
        let surfaceID = UUID()
        let t0 = Date(timeIntervalSince1970: 1_750_000_000)

        let priorReceipt = UltronProofReceipt.fromExitCode(
            0,
            kind: .test,
            command: "swift test",
            summary: "Prior turn tests passed",
            recordedAt: t0.addingTimeInterval(2)
        )
        let priorTrace = UltronTurnTrace(
            workspaceID: wsID,
            surfaceID: surfaceID,
            provider: "claude",
            model: "claude-opus-4-6",
            startedAt: t0,
            endedAt: t0.addingTimeInterval(5),
            durationMs: 5_000,
            inputTokens: 100,
            outputTokens: 50,
            summary: "Earlier completed turn",
            status: "completed",
            proofReceipts: [priorReceipt],
            proofVerdict: .pass
        )
        store.record(priorTrace, ledger: ledger)

        // Start a new active turn on the same (workspaceID, surfaceID).
        let turnStart = t0.addingTimeInterval(20)
        let activeTurnID = store.beginActiveTurn(workspaceID: wsID, surfaceID: surfaceID, startedAt: turnStart)

        let midTurnReceipt = UltronProofReceipt.fromExitCode(
            1,
            kind: .browsee,
            summary: "Browser QA failed",
            recordedAt: turnStart.addingTimeInterval(3)
        )
        let preview = try XCTUnwrap(
            store.attachProofReceipt(midTurnReceipt, workspaceID: wsID, surfaceID: surfaceID)
        )
        XCTAssertEqual(preview.id, activeTurnID)
        XCTAssertEqual(preview.proofReceipts, [midTurnReceipt])
        XCTAssertEqual(preview.proofVerdict, .fail)

        // Also attach a workspace-scoped receipt (surfaceID == nil) while this is the only active turn.
        let wsScopedReceipt = UltronProofReceipt.fromExitCode(
            0,
            kind: .build,
            summary: "Build green",
            recordedAt: turnStart.addingTimeInterval(4)
        )
        let previewAfterWsReceipt = try XCTUnwrap(
            store.attachProofReceipt(wsScopedReceipt, workspaceID: wsID, surfaceID: nil)
        )
        XCTAssertEqual(previewAfterWsReceipt.proofReceipts, [midTurnReceipt, wsScopedReceipt])
        XCTAssertEqual(previewAfterWsReceipt.proofVerdict, .fail)

        // Earlier completed trace must remain completely untouched while the turn is active.
        let storedTracesDuringTurn = store.traces(workspaceID: wsID, surfaceID: surfaceID)
        XCTAssertEqual(storedTracesDuringTurn.count, 1)
        XCTAssertEqual(storedTracesDuringTurn.first?.id, priorTrace.id)
        XCTAssertEqual(storedTracesDuringTurn.first?.proofReceipts, [priorReceipt])
        XCTAssertEqual(storedTracesDuringTurn.first?.proofVerdict, .pass)

        // Finish the active turn atomically.
        let completedTurn = UltronTurnTrace(
            workspaceID: wsID,
            surfaceID: surfaceID,
            provider: "claude",
            model: "claude-opus-4-6",
            startedAt: turnStart,
            endedAt: turnStart.addingTimeInterval(10),
            durationMs: 10_000,
            inputTokens: 200,
            outputTokens: 80,
            summary: "Current turn",
            status: "completed",
            proofReceipts: nil,
            proofVerdict: .cannotTell
        )
        store.finishActiveTurnAndRecord(completedTurn, ledger: ledger)

        // Reload from disk to verify atomic persistence of both traces.
        let reloaded = UltronTurnTraceStore(fileURL: traceURL)
        let allTraces = reloaded.traces(workspaceID: wsID, surfaceID: surfaceID)
        XCTAssertEqual(allTraces.count, 2)
        XCTAssertEqual(allTraces[0].id, completedTurn.id)
        XCTAssertEqual(allTraces[0].proofReceipts, [midTurnReceipt, wsScopedReceipt])
        XCTAssertEqual(allTraces[0].proofVerdict, .fail)
        XCTAssertEqual(allTraces[1].id, priorTrace.id)
        XCTAssertEqual(allTraces[1].proofReceipts, [priorReceipt])
        XCTAssertEqual(allTraces[1].proofVerdict, .pass)
    }

    func testAttachProofReceiptRejectsCrossWorkspaceAndCrossSurfaceTraceIDMismatch() throws {
        let dir = try makeTempDirectory(prefix: "ultron-trace-id-scope")
        let traceURL = dir.appendingPathComponent("traces.json")
        let ledger = UltronUsageLedger(fileURL: dir.appendingPathComponent("ledger.json"))
        let store = UltronTurnTraceStore(fileURL: traceURL)

        let wsA = UUID()
        let wsB = UUID()
        let surfaceA = UUID()
        let surfaceB = UUID()
        let t0 = Date(timeIntervalSince1970: 1_750_000_000)

        let traceA = UltronTurnTrace(
            workspaceID: wsA,
            surfaceID: surfaceA,
            provider: "codex",
            model: "gpt-5.4",
            startedAt: t0,
            endedAt: t0.addingTimeInterval(5),
            durationMs: 5_000,
            inputTokens: 300,
            outputTokens: 90,
            status: "completed",
            proofReceipts: nil,
            proofVerdict: .cannotTell
        )
        store.record(traceA, ledger: ledger)

        let foreignFail = UltronProofReceipt.fromExitCode(
            1,
            kind: .test,
            summary: "Foreign failure",
            recordedAt: t0.addingTimeInterval(6)
        )

        // Wrong workspaceID must return nil and leave traceA untouched.
        XCTAssertNil(store.attachProofReceipt(foreignFail, traceID: traceA.id, workspaceID: wsB, surfaceID: surfaceA))
        XCTAssertNil(store.attachProofReceipt(foreignFail, traceID: traceA.id, workspaceID: wsB, surfaceID: nil))
        // Wrong surfaceID in the same workspace must also return nil and leave traceA untouched.
        XCTAssertNil(store.attachProofReceipt(foreignFail, traceID: traceA.id, workspaceID: wsA, surfaceID: surfaceB))

        let untouched = try XCTUnwrap(store.latestTrace(workspaceID: wsA, surfaceID: surfaceA))
        XCTAssertEqual(untouched.id, traceA.id)
        XCTAssertNil(untouched.proofReceipts)
        XCTAssertEqual(untouched.proofVerdict, .cannotTell)

        // Matching workspaceID + surfaceID succeeds.
        let matchingPass = UltronProofReceipt.fromExitCode(
            0,
            kind: .test,
            summary: "Scoped test passed",
            recordedAt: t0.addingTimeInterval(7)
        )
        let updated = try XCTUnwrap(
            store.attachProofReceipt(matchingPass, traceID: traceA.id, workspaceID: wsA, surfaceID: surfaceA)
        )
        XCTAssertEqual(updated.id, traceA.id)
        XCTAssertEqual(updated.proofReceipts, [matchingPass])
        XCTAssertEqual(updated.proofVerdict, .pass)
    }

    // MARK: - UltronStateSnapshotBuilder.digest & build

    func testUnverifiedCompletedTurnSurfacesAsCannotTellNeverSilentlyGreen() {
        let wsID = UUID()
        let surfaceID = UUID()
        let t0 = Date(timeIntervalSince1970: 1_750_000_000)

        let workspace = GlobalChatWorkspace(
            id: wsID,
            title: "auth-service",
            surfaces: [
                GlobalChatSurface(
                    id: surfaceID,
                    title: "Claude",
                    provider: .claude,
                    activity: .idle,
                    prompt: nil,
                    seatName: "lead"
                ),
            ]
        )
        let unverifiedTrace = UltronTurnTrace(
            workspaceID: wsID,
            surfaceID: surfaceID,
            provider: "claude",
            model: "claude-opus-4-6",
            startedAt: t0,
            endedAt: t0.addingTimeInterval(4),
            durationMs: 4_000,
            inputTokens: 1_000,
            outputTokens: 300,
            summary: "Refactored token refresh",
            status: "completed"
        )

        let snapshot = UltronStateSnapshotBuilder.build(from: [workspace], turnTraces: [unverifiedTrace], now: t0)
        let digest = snapshot.digest

        XCTAssertEqual(digest.done, 0)
        XCTAssertEqual(digest.unverifiedDone, 1)
        XCTAssertEqual(digest.failedProofs, 0)
        XCTAssertEqual(digest.needsYou, 0)
        XCTAssertTrue(digest.headline.contains("1 unverified"))
        XCTAssertFalse(digest.headline.contains("ready"))
        XCTAssertEqual(digest.doneEntries?.count, 1)
        XCTAssertEqual(digest.doneEntries?.first?.proofVerdict, .cannotTell)
        XCTAssertEqual(digest.doneEntries?.first?.detail, "Refactored token refresh — unverified")

        XCTAssertEqual(snapshot.workspaces.first?.state, "unverified")
        XCTAssertEqual(snapshot.workspaces.first?.proofVerdict, .cannotTell)

        let summary = UltronStateSnapshotBuilder.formattedSummary(from: digest)
        XCTAssertTrue(summary.contains("Unverified (cannot_tell):"))
        XCTAssertFalse(summary.contains("Ready (pass):"))

        let prompt = UltronSessionPromptBuilder.buildVolatileTurnPrompt(
            ownerText: "What is ready?",
            excerptParts: nil,
            digest: digest,
            bodyPrefix: nil,
            workspaces: [workspace],
            selectedWorkspaceID: nil,
            activityJSON: nil,
            recentTails: [],
            handoff: "",
            browseeSummary: nil
        )
        XCTAssertTrue(prompt.contains("unverified(cannot_tell)="))
        XCTAssertFalse(prompt.contains("verifiedReady(pass)"))
    }

    func testVerifiedReceiptsPromoteCompletedTurnToVerifiedDone() {
        let wsID = UUID()
        let surfaceID = UUID()
        let t0 = Date(timeIntervalSince1970: 1_750_000_000)

        let workspace = GlobalChatWorkspace(
            id: wsID,
            title: "checkout",
            surfaces: [
                GlobalChatSurface(
                    id: surfaceID,
                    title: "Codex",
                    provider: .codex,
                    activity: .idle,
                    prompt: nil,
                    seatName: "builder"
                ),
            ]
        )
        let receipts = [
            UltronProofReceipt.fromExitCode(0, kind: .build, summary: "Debug build succeeded", recordedAt: t0),
            UltronProofReceipt.fromExitCode(0, kind: .test, summary: "18/18 unit tests passed", recordedAt: t0.addingTimeInterval(1)),
            UltronProofReceipt(kind: .browsee, verdict: .pass, summary: "Checkout flow screenshot verified", recordedAt: t0.addingTimeInterval(2)),
            UltronProofReceipt(kind: .ax, verdict: .pass, summary: "AX tree verified", recordedAt: t0.addingTimeInterval(3)),
        ]
        let verifiedTrace = UltronTurnTrace(
            workspaceID: wsID,
            surfaceID: surfaceID,
            provider: "codex",
            model: "gpt-5.4",
            startedAt: t0,
            endedAt: t0.addingTimeInterval(4),
            durationMs: 4_000,
            inputTokens: 900,
            outputTokens: 250,
            summary: "Completed checkout fix",
            status: "completed",
            proofReceipts: receipts,
            proofVerdict: .pass
        )

        let snapshot = UltronStateSnapshotBuilder.build(from: [workspace], turnTraces: [verifiedTrace], now: t0)
        let digest = snapshot.digest

        XCTAssertEqual(digest.done, 1)
        XCTAssertEqual(digest.unverifiedDone, 0)
        XCTAssertEqual(digest.failedProofs, 0)
        XCTAssertEqual(digest.headline, "1 ready")
        XCTAssertEqual(digest.doneEntries?.count, 1)
        XCTAssertEqual(digest.doneEntries?.first?.proofVerdict, .pass)
        XCTAssertEqual(digest.doneEntries?.first?.proofReceipts?.count, 4)
        XCTAssertEqual(digest.doneEntries?.first?.detail, "AX tree verified")

        XCTAssertEqual(snapshot.workspaces.first?.state, "done")
        XCTAssertEqual(snapshot.workspaces.first?.proofVerdict, .pass)
        XCTAssertEqual(snapshot.workspaces.first?.proofReceipts?.count, 4)

        let summary = UltronStateSnapshotBuilder.formattedSummary(from: digest)
        XCTAssertTrue(summary.contains("Ready (pass):"))
        XCTAssertFalse(summary.contains("Unverified (cannot_tell):"))
    }

    func testFailedProofReceiptSurfacesInNeedsYouEvenWhenReadyPullRequestExists() {
        let wsID = UUID()
        let surfaceID = UUID()
        let t0 = Date(timeIntervalSince1970: 1_750_000_000)

        let workspace = GlobalChatWorkspace(
            id: wsID,
            title: "billing-api",
            surfaces: [
                GlobalChatSurface(
                    id: surfaceID,
                    title: "Claude",
                    provider: .claude,
                    activity: .idle,
                    prompt: nil,
                    seatName: "verifier"
                ),
            ],
            readyPullRequest: GlobalChatPullRequest(number: 108, label: "PR", surfaceID: surfaceID)
        )
        let failingReceipt = UltronProofReceipt.fromExitCode(
            1,
            kind: .test,
            command: "cargo test",
            summary: "invoice_tax_test failed with exit 1",
            recordedAt: t0.addingTimeInterval(2)
        )
        let failedTrace = UltronTurnTrace(
            workspaceID: wsID,
            surfaceID: surfaceID,
            provider: "claude",
            model: "claude-opus-4-6",
            startedAt: t0,
            endedAt: t0.addingTimeInterval(3),
            durationMs: 3_000,
            inputTokens: 700,
            outputTokens: 200,
            status: "completed",
            proofReceipts: [failingReceipt],
            proofVerdict: .fail
        )

        let snapshot = UltronStateSnapshotBuilder.build(from: [workspace], turnTraces: [failedTrace], now: t0)
        let digest = snapshot.digest

        XCTAssertEqual(digest.needsYou, 1)
        XCTAssertEqual(digest.failedProofs, 1)
        XCTAssertEqual(digest.done, 0)
        XCTAssertEqual(digest.unverifiedDone, 0)
        XCTAssertEqual(digest.needsYouItems, ["billing-api"])
        XCTAssertTrue(digest.headline.contains("1 need you"))
        XCTAssertTrue(digest.headline.contains("1 failed proof"))
        XCTAssertEqual(digest.needsYouEntries?.count, 1)
        XCTAssertEqual(digest.needsYouEntries?.first?.proofVerdict, .fail)
        XCTAssertEqual(digest.needsYouEntries?.first?.detail, "invoice_tax_test failed with exit 1")
        XCTAssertEqual(digest.needsYouEntries?.first?.proofReceipts?.count, 2)
        XCTAssertTrue(digest.needsYouEntries?.first?.proofReceipts?.contains(where: { $0.kind == .ci && $0.verdict == .pass }) == true)
        XCTAssertTrue(digest.needsYouEntries?.first?.proofReceipts?.contains(where: { $0.kind == .test && $0.verdict == .fail }) == true)

        // State stays "done" for backward compatibility when readyPullRequest != nil, while proofVerdict reflects .fail.
        XCTAssertEqual(snapshot.workspaces.first?.state, "done")
        XCTAssertEqual(snapshot.workspaces.first?.proofVerdict, .fail)

        let summary = UltronStateSnapshotBuilder.formattedSummary(from: digest)
        XCTAssertTrue(summary.contains("[proof: fail]"))

        let prompt = UltronSessionPromptBuilder.buildVolatileTurnPrompt(
            ownerText: "Can we merge?",
            excerptParts: nil,
            digest: digest,
            bodyPrefix: nil,
            workspaces: [workspace],
            selectedWorkspaceID: nil,
            activityJSON: nil,
            recentTails: [],
            handoff: "",
            browseeSummary: nil
        )
        XCTAssertTrue(prompt.contains("failedProofs(fail)="))
    }

    func testPullRequestProofIsStrictlyScopedToItsSurface() {
        let wsID = UUID()
        let surfaceA = UUID()
        let surfaceB = UUID()
        let t0 = Date(timeIntervalSince1970: 1_750_000_000)

        let workspace = GlobalChatWorkspace(
            id: wsID,
            title: "monorepo",
            surfaces: [
                GlobalChatSurface(
                    id: surfaceA,
                    title: "PR Surface",
                    provider: .claude,
                    activity: .idle,
                    prompt: nil,
                    seatName: "pr-owner"
                ),
                GlobalChatSurface(
                    id: surfaceB,
                    title: "Side Scratchpad",
                    provider: .codex,
                    activity: .idle,
                    prompt: nil,
                    seatName: "scratch"
                ),
            ],
            readyPullRequest: GlobalChatPullRequest(number: 204, label: "PR", surfaceID: surfaceA)
        )

        // 1. Unrelated failing trace on surface B must NOT taint PR on surface A.
        let surfaceBFail = UltronProofReceipt.fromExitCode(
            1,
            kind: .test,
            command: "scratch-test",
            summary: "Unrelated scratchpad failure",
            recordedAt: t0.addingTimeInterval(5)
        )
        let traceBFail = UltronTurnTrace(
            workspaceID: wsID,
            surfaceID: surfaceB,
            provider: "codex",
            model: "gpt-5.4",
            startedAt: t0,
            endedAt: t0.addingTimeInterval(6),
            durationMs: 6_000,
            inputTokens: 100,
            outputTokens: 50,
            status: "completed",
            proofReceipts: [surfaceBFail],
            proofVerdict: .fail
        )

        let snapshotWithOnlyB = UltronStateSnapshotBuilder.build(
            from: [workspace],
            turnTraces: [traceBFail],
            now: t0
        )
        XCTAssertEqual(snapshotWithOnlyB.digest.done, 1)
        XCTAssertEqual(snapshotWithOnlyB.digest.failedProofs, 0)
        XCTAssertEqual(snapshotWithOnlyB.digest.needsYou, 0)
        XCTAssertEqual(snapshotWithOnlyB.digest.doneEntries?.first?.proofVerdict, .pass)
        XCTAssertEqual(snapshotWithOnlyB.digest.doneEntries?.first?.proofReceipts?.count, 1)
        XCTAssertEqual(snapshotWithOnlyB.workspaces.first?.proofVerdict, .pass)
        XCTAssertEqual(snapshotWithOnlyB.workspaces.first?.proofReceipts?.count, 1)

        // 2. A newer passing trace on surface B must NOT mask an older failing trace on surface A.
        let surfaceAFail = UltronProofReceipt.fromExitCode(
            1,
            kind: .test,
            command: "pr-test",
            summary: "PR surface test failed",
            recordedAt: t0.addingTimeInterval(2)
        )
        let traceAFail = UltronTurnTrace(
            workspaceID: wsID,
            surfaceID: surfaceA,
            provider: "claude",
            model: "claude-opus-4-6",
            startedAt: t0,
            endedAt: t0.addingTimeInterval(3),
            durationMs: 3_000,
            inputTokens: 200,
            outputTokens: 80,
            status: "completed",
            proofReceipts: [surfaceAFail],
            proofVerdict: .fail
        )
        let surfaceBPass = UltronProofReceipt.fromExitCode(
            0,
            kind: .test,
            command: "scratch-test",
            summary: "Scratchpad green",
            recordedAt: t0.addingTimeInterval(10)
        )
        let traceBPass = UltronTurnTrace(
            workspaceID: wsID,
            surfaceID: surfaceB,
            provider: "codex",
            model: "gpt-5.4",
            startedAt: t0.addingTimeInterval(8),
            endedAt: t0.addingTimeInterval(11),
            durationMs: 3_000,
            inputTokens: 100,
            outputTokens: 40,
            status: "completed",
            proofReceipts: [surfaceBPass],
            proofVerdict: .pass
        )

        let snapshotWithBoth = UltronStateSnapshotBuilder.build(
            from: [workspace],
            turnTraces: [traceAFail, traceBPass],
            now: t0
        )
        XCTAssertEqual(snapshotWithBoth.digest.done, 0)
        XCTAssertEqual(snapshotWithBoth.digest.failedProofs, 1)
        XCTAssertEqual(snapshotWithBoth.digest.needsYou, 1)
        XCTAssertEqual(snapshotWithBoth.digest.needsYouEntries?.first?.proofVerdict, .fail)
        XCTAssertEqual(snapshotWithBoth.digest.needsYouEntries?.first?.detail, "PR surface test failed")
        XCTAssertEqual(snapshotWithBoth.workspaces.first?.proofVerdict, .fail)

        // 3. When pr.surfaceID is nil on a multi-surface workspace, do not leak traces from unrelated surfaces.
        let workspaceNilPrSurface = GlobalChatWorkspace(
            id: wsID,
            title: "monorepo",
            surfaces: workspace.surfaces,
            readyPullRequest: GlobalChatPullRequest(number: 205, label: "PR", surfaceID: nil)
        )
        let snapshotNilSurface = UltronStateSnapshotBuilder.build(
            from: [workspaceNilPrSurface],
            turnTraces: [traceBFail],
            now: t0
        )
        XCTAssertEqual(snapshotNilSurface.digest.done, 1)
        XCTAssertEqual(snapshotNilSurface.digest.failedProofs, 0)
        XCTAssertEqual(snapshotNilSurface.workspaces.first?.proofVerdict, .pass)
        XCTAssertEqual(snapshotNilSurface.workspaces.first?.proofReceipts?.count, 1)
    }

    // MARK: - Legacy JSON Backwards Compatibility

    func testLegacyJSONWithoutProofFieldsDecodesCleanly() throws {
        let wsID = UUID()
        let surfaceID = UUID()
        let traceID = UUID()

        let legacyDigestJSON = """
        {
            "headline": "1 ready",
            "needsYou": 0,
            "inProgress": 0,
            "done": 1,
            "needsYouItems": [],
            "inProgressItems": [],
            "doneEntries": [
                {
                    "id": "done:legacy",
                    "workspaceID": "\(wsID.uuidString)",
                    "surfaceID": "\(surfaceID.uuidString)",
                    "title": "docs",
                    "detail": "PR #42",
                    "seatName": null
                }
            ]
        }
        """
        let decodedDigest = try JSONDecoder().decode(GlobalChatDigest.self, from: Data(legacyDigestJSON.utf8))
        XCTAssertEqual(decodedDigest.done, 1)
        XCTAssertNil(decodedDigest.unverifiedDone)
        XCTAssertNil(decodedDigest.failedProofs)
        XCTAssertEqual(decodedDigest.doneEntries?.count, 1)
        XCTAssertNil(decodedDigest.doneEntries?.first?.proofVerdict)
        XCTAssertNil(decodedDigest.doneEntries?.first?.proofReceipts)

        let legacyTraceJSON = """
        {
            "id": "\(traceID.uuidString)",
            "workspaceID": "\(wsID.uuidString)",
            "surfaceID": "\(surfaceID.uuidString)",
            "provider": "claude",
            "model": "claude-opus-4-6",
            "startedAt": "2026-01-01T00:00:00Z",
            "endedAt": "2026-01-01T00:00:05Z",
            "durationMs": 5000,
            "inputTokens": 200,
            "outputTokens": 80,
            "cachedTokens": 50,
            "status": "completed"
        }
        """
        let traceDecoder = JSONDecoder()
        traceDecoder.dateDecodingStrategy = .iso8601
        let decodedTrace = try traceDecoder.decode(UltronTurnTrace.self, from: Data(legacyTraceJSON.utf8))
        XCTAssertEqual(decodedTrace.id, traceID)
        XCTAssertNil(decodedTrace.proofReceipts)
        XCTAssertNil(decodedTrace.proofVerdict)
        XCTAssertEqual(decodedTrace.effectiveProofVerdict, .cannotTell)

        let legacyWorkspaceSummaryJSON = """
        {
            "id": "\(wsID.uuidString)",
            "title": "docs",
            "state": "done",
            "planSummary": "PR #42",
            "activeSeat": null
        }
        """
        let decodedSummary = try JSONDecoder().decode(
            UltronWorkspaceStateSummary.self,
            from: Data(legacyWorkspaceSummaryJSON.utf8)
        )
        XCTAssertEqual(decodedSummary.id, wsID)
        XCTAssertNil(decodedSummary.proofVerdict)
        XCTAssertNil(decodedSummary.proofReceipts)
    }

    // MARK: - Helpers

    private func makeTempDirectory(prefix: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        tempDirectories.append(url)
        return url
    }
}
