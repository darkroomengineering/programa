import XCTest

#if canImport(Programa_DEV)
@testable import Programa_DEV
#elseif canImport(Programa)
@testable import Programa
#endif

final class WorkspaceApprovalGateTests: XCTestCase {
    private final class DeliveryRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [(workspaceID: UUID, surfaceID: UUID, message: String)] = []

        func record(workspaceID: UUID, surfaceID: UUID, message: String) {
            lock.lock()
            entries.append((workspaceID, surfaceID, message))
            lock.unlock()
        }

        var count: Int {
            lock.lock()
            defer { lock.unlock() }
            return entries.count
        }

        var targets: [[UUID]] {
            lock.lock()
            defer { lock.unlock() }
            return entries.map { [$0.workspaceID, $0.surfaceID] }
        }

        var isEmpty: Bool { count == 0 }
    }

    private var tempDirectories: [URL] = []

    override func tearDown() {
        for directory in tempDirectories {
            try? FileManager.default.removeItem(at: directory)
        }
        tempDirectories.removeAll()
        super.tearDown()
    }

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("programa-approval-gate-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirectories.append(dir)
        return dir
    }

    private func makeIsolatedStores(
        dir: URL,
        privateWorkspaceIDs: Set<UUID> = [],
        surfaceDeliverer: WorkspaceApprovalGateStore.SurfaceDeliverer? = nil
    ) -> (gateStore: WorkspaceApprovalGateStore, historyStore: GlobalChatDecisionHistoryStore, gateFile: URL, historyFile: URL) {
        let gateFile = dir.appendingPathComponent("approval-gates.json")
        let historyFile = dir.appendingPathComponent("ultron-decisions.json")
        let historyStore = GlobalChatDecisionHistoryStore(fileURL: historyFile)
        let gateStore = WorkspaceApprovalGateStore(
            fileURL: gateFile,
            decisionHistory: historyStore,
            isPrivateWorkspace: { privateWorkspaceIDs.contains($0) },
            surfaceDeliverer: surfaceDeliverer ?? { _, _, _ in .delivered },
            onMutation: {}
        )
        return (gateStore, historyStore, gateFile, historyFile)
    }

    // MARK: - Delivery After a Relaunch

    func testFeedbackReachesTheTerminalThatSurvivedARelaunch() throws {
        let recorder = DeliveryRecorder()
        let (store, _, _, _) = makeIsolatedStores(dir: try makeTempDir()) { workspaceID, surfaceID, message in
            recorder.record(workspaceID: workspaceID, surfaceID: surfaceID, message: message)
            return .delivered
        }
        // The gate keeps the ids its agent had before the relaunch gave the restored pane new ones.
        let oldWorkspace = UUID(), oldSurface = UUID(), liveWorkspace = UUID(), liveSurface = UUID()
        RestoredSessionIdAliases.shared.registerReattach(
            .init(surfaceId: oldSurface, workspaceId: oldWorkspace), panelId: liveSurface, workspaceId: liveWorkspace
        )
        let gate = try store.open(workspaceID: oldWorkspace, surfaceID: oldSurface, title: "Ship it", summary: "Ready")
        _ = try store.resolve(id: gate.id, outcome: .changesRequested(feedback: "Add a test"), resolvedBy: .desktop)
        XCTAssertEqual(recorder.targets, [[liveWorkspace, liveSurface]])
    }

    // MARK: - Fail-Closed Proof Rollup

    func testProofVerdictRollupIsFailClosed() throws {
        let dir = try makeTempDir()
        let (store, _, _, _) = makeIsolatedStores(dir: dir)
        let workspaceID = UUID()
        let t0 = Date(timeIntervalSince1970: 1_760_000_000)

        let passBuild = UltronProofReceipt(kind: .build, verdict: .pass, summary: "Debug build succeeded", recordedAt: t0)
        let passTest = UltronProofReceipt(kind: .test, verdict: .pass, summary: "All unit tests passed", recordedAt: t0)
        let unknownBrowsee = UltronProofReceipt(kind: .browsee, verdict: .cannotTell, summary: "Browser offline", recordedAt: t0)
        let failCI = UltronProofReceipt(kind: .ci, verdict: .fail, summary: "Lint check failed", recordedAt: t0)

        // Empty receipts -> fail-closed .cannotTell
        let emptyGate = try store.open(
            workspaceID: workspaceID,
            title: "No receipts milestone",
            summary: "Ready for review",
            receipts: []
        )
        XCTAssertEqual(emptyGate.proofVerdict, .cannotTell)

        // All .pass -> .pass
        let passGate = try store.open(
            workspaceID: workspaceID,
            title: "Verified milestone",
            summary: "Build and tests green",
            receipts: [passBuild, passTest]
        )
        XCTAssertEqual(passGate.proofVerdict, .pass)

        // Mixed .pass + .cannotTell -> .cannotTell
        let uncertainGate = try store.open(
            workspaceID: workspaceID,
            title: "Partially verified milestone",
            summary: "Browser check inconclusive",
            receipts: [passBuild, passTest, unknownBrowsee]
        )
        XCTAssertEqual(uncertainGate.proofVerdict, .cannotTell)

        // Any .fail overrides .pass and .cannotTell -> .fail
        let failGate = try store.open(
            workspaceID: workspaceID,
            title: "Failing milestone",
            summary: "CI lint failed",
            receipts: [passBuild, unknownBrowsee, failCI]
        )
        XCTAssertEqual(failGate.proofVerdict, .fail)
    }

    // MARK: - State Machine Invariants

    func testStateMachineAllowsOnlyPendingToSettledTransitions() {
        let pending = WorkspaceApprovalGate.State.pending
        XCTAssertNil(pending.transition(to: .pending))
        XCTAssertEqual(pending.transition(to: .approved(note: "  Ship it  ")), .approved(note: "Ship it"))
        XCTAssertEqual(pending.transition(to: .approved(note: "   ")), .approved(note: nil))
        XCTAssertEqual(pending.transition(to: .changesRequested(feedback: "  Add coverage ")), .changesRequested(feedback: "Add coverage"))
        XCTAssertNil(pending.transition(to: .changesRequested(feedback: "   \n\t  ")))
        XCTAssertEqual(pending.transition(to: .held), .held)
        XCTAssertEqual(pending.transition(to: .superseded), .superseded)

        let settledStates: [WorkspaceApprovalGate.State] = [
            .approved(note: nil),
            .approved(note: "LGTM"),
            .changesRequested(feedback: "Fix tests"),
            .held,
            .superseded,
        ]
        let allTargets: [WorkspaceApprovalGate.State] = [
            .pending,
            .approved(note: "Again"),
            .changesRequested(feedback: "More changes"),
            .held,
            .superseded,
        ]

        for settled in settledStates {
            XCTAssertTrue(settled.isSettled)
            XCTAssertFalse(settled.isPending)
            for target in allTargets {
                XCTAssertNil(
                    settled.transition(to: target),
                    "Settled state \(settled) must never transition to \(target)"
                )
            }
        }
    }

    func testSettledGateCannotReTransitionInStore() throws {
        let dir = try makeTempDir()
        let (store, _, _, _) = makeIsolatedStores(dir: dir)
        let workspaceID = UUID()

        let gate = try store.open(
            workspaceID: workspaceID,
            title: "Deploy phase 1",
            summary: "Migration ready"
        )

        let approved = try store.resolve(id: gate.id, outcome: .approve(note: "Looks good"), resolvedBy: .companion)
        XCTAssertEqual(approved.gate.state, .approved(note: "Looks good"))

        // Attempting any further resolution or superseding must fail with .alreadySettled.
        XCTAssertThrowsError(try store.resolve(id: gate.id, outcome: .hold, resolvedBy: .terminal)) { error in
            XCTAssertEqual(error as? WorkspaceApprovalGateError, .alreadySettled(current: .approved(note: "Looks good")))
        }
        XCTAssertThrowsError(try store.resolve(id: gate.id, outcome: .changesRequested(feedback: "Wait"), resolvedBy: .companion)) { error in
            XCTAssertEqual(error as? WorkspaceApprovalGateError, .alreadySettled(current: .approved(note: "Looks good")))
        }
        XCTAssertThrowsError(try store.supersede(id: gate.id, resolvedBy: .system)) { error in
            XCTAssertEqual(error as? WorkspaceApprovalGateError, .alreadySettled(current: .approved(note: "Looks good")))
        }

        // State remains untouched.
        XCTAssertEqual(store.gate(id: gate.id)?.state, .approved(note: "Looks good"))
        XCTAssertEqual(store.gate(id: gate.id)?.resolvedBy, .companion)
    }

    func testSupersedePendingFlagOnlySupersedesOpenGatesForSameTarget() throws {
        let dir = try makeTempDir()
        let (store, history, _, _) = makeIsolatedStores(dir: dir)
        let workspaceID = UUID()
        let surfaceA = UUID()
        let surfaceB = UUID()

        let openA = try store.open(workspaceID: workspaceID, surfaceID: surfaceA, title: "Draft 1", summary: "First pass")
        let heldA = try store.open(workspaceID: workspaceID, surfaceID: surfaceA, title: "Held gate", summary: "Stay held")
        _ = try store.resolve(id: heldA.id, outcome: .hold, resolvedBy: .terminal)
        let openB = try store.open(workspaceID: workspaceID, surfaceID: surfaceB, title: "Other surface", summary: "Stay pending")

        let replacement = try store.open(
            workspaceID: workspaceID,
            surfaceID: surfaceA,
            title: "Draft 2",
            summary: "Updated milestone",
            supersedePending: true
        )

        XCTAssertEqual(store.gate(id: openA.id)?.state, .superseded)
        XCTAssertEqual(store.gate(id: openA.id)?.resolvedBy, .system)
        XCTAssertEqual(store.gate(id: heldA.id)?.state, .held)
        XCTAssertEqual(store.gate(id: openB.id)?.state, .pending)
        XCTAssertEqual(store.gate(id: replacement.id)?.state, .pending)

        let supersededDecision = history.recent(limit: 10).first { $0.id == openA.id }
        XCTAssertEqual(supersededDecision?.resolvedBy, .system)
        XCTAssertEqual(supersededDecision?.outcome, "Superseded")
    }

    // MARK: - Branched Outcome Validation & Delivery

    func testChangesRequestedRejectsEmptyFeedbackWithoutMutatingState() throws {
        let dir = try makeTempDir()
        let recorder = DeliveryRecorder()
        let (store, history, _, _) = makeIsolatedStores(dir: dir) { ws, surface, message in
            recorder.record(workspaceID: ws, surfaceID: surface, message: message)
            return .delivered
        }

        let workspaceID = UUID()
        let surfaceID = UUID()
        let gate = try store.open(
            workspaceID: workspaceID,
            surfaceID: surfaceID,
            title: "Refactor parser",
            summary: "Parser cleanup"
        )

        for blank in ["", "   ", "\n\t  \n"] {
            XCTAssertThrowsError(
                try store.resolve(id: gate.id, outcome: .changesRequested(feedback: blank), resolvedBy: .companion)
            ) { error in
                XCTAssertEqual(error as? WorkspaceApprovalGateError, .emptyFeedback)
            }
        }

        // Gate must remain pending; no delivery and no decision history entry recorded.
        XCTAssertEqual(store.gate(id: gate.id)?.state, .pending)
        XCTAssertNil(store.gate(id: gate.id)?.resolvedAt)
        XCTAssertTrue(recorder.isEmpty)
        XCTAssertTrue(history.recent(limit: 10).isEmpty)
    }

    func testBranchedOutcomesControlSurfaceDeliveryCorrectly() throws {
        let dir = try makeTempDir()
        let recorder = DeliveryRecorder()
        let (store, _, _, _) = makeIsolatedStores(dir: dir) { ws, surface, message in
            recorder.record(workspaceID: ws, surfaceID: surface, message: message)
            return .delivered
        }

        let workspaceID = UUID()
        let surfaceID = UUID()

        // 1. .approve without delivery
        let gate1 = try store.open(workspaceID: workspaceID, surfaceID: surfaceID, title: "Gate 1", summary: "Summary 1")
        let res1 = try store.resolve(
            id: gate1.id,
            outcome: .approve(note: "Ship after QA", deliverConfirmation: false),
            resolvedBy: .companion
        )
        XCTAssertEqual(res1.deliveryStatus, .notRequested)
        XCTAssertNil(res1.deliveredMessage)
        XCTAssertEqual(recorder.count, 0)

        // 2. .approve with delivery
        let gate2 = try store.open(workspaceID: workspaceID, surfaceID: surfaceID, title: "Gate 2", summary: "Summary 2")
        let res2 = try store.resolve(
            id: gate2.id,
            outcome: .approve(note: "Proceed to deploy", deliverConfirmation: true),
            resolvedBy: .companion
        )
        XCTAssertEqual(res2.deliveryStatus, .delivered)
        XCTAssertEqual(recorder.count, 1)
        XCTAssertTrue(res2.deliveredMessage?.contains("Gate 2") == true)
        XCTAssertTrue(res2.deliveredMessage?.contains("Proceed to deploy") == true)

        // 3. .changesRequested delivers sanitized feedback safely
        let gate3 = try store.open(workspaceID: workspaceID, surfaceID: surfaceID, title: "Gate 3", summary: "Summary 3")
        let res3 = try store.resolve(
            id: gate3.id,
            outcome: .changesRequested(feedback: "/unsafe-slash\u{0007} Please add regression test"),
            resolvedBy: .terminal
        )
        XCTAssertEqual(res3.deliveryStatus, .delivered)
        XCTAssertEqual(recorder.count, 2)
        let deliveredFeedback = try XCTUnwrap(res3.deliveredMessage)
        XCTAssertFalse(deliveredFeedback.hasPrefix("/"))
        XCTAssertFalse(deliveredFeedback.contains("\u{0007}"))
        XCTAssertTrue(deliveredFeedback.contains("Please add regression test"))

        // 4. .hold never sends terminal input
        let gate4 = try store.open(workspaceID: workspaceID, surfaceID: surfaceID, title: "Gate 4", summary: "Summary 4")
        let res4 = try store.resolve(id: gate4.id, outcome: .hold, resolvedBy: .companion)
        XCTAssertEqual(res4.gate.state, .held)
        XCTAssertEqual(res4.deliveryStatus, .notRequested)
        XCTAssertNil(res4.deliveredMessage)
        XCTAssertEqual(recorder.count, 2)
    }

    func testDeliveryGuardStatusPropagatesWhenSurfaceShowsAuthOrBusyTurn() throws {
        let dir = try makeTempDir()
        let workspaceID = UUID()
        let surfaceID = UUID()

        let (authStore, _, _, _) = makeIsolatedStores(dir: dir) { _, _, _ in .skippedAuthPrompt }
        let authGate = try authStore.open(workspaceID: workspaceID, surfaceID: surfaceID, title: "Auth check", summary: "Waiting")
        let authResolution = try authStore.resolve(
            id: authGate.id,
            outcome: .changesRequested(feedback: "Use token refresh"),
            resolvedBy: .companion
        )
        XCTAssertEqual(authResolution.gate.state, .changesRequested(feedback: "Use token refresh"))
        XCTAssertEqual(authResolution.deliveryStatus, .skippedAuthPrompt)
        XCTAssertNil(authResolution.deliveredMessage)

        let dir2 = try makeTempDir()
        let (busyStore, _, _, _) = makeIsolatedStores(dir: dir2) { _, _, _ in .skippedBusyOrNotWaiting }
        let busyGate = try busyStore.open(workspaceID: workspaceID, surfaceID: surfaceID, title: "Busy check", summary: "Running")
        let busyResolution = try busyStore.resolve(
            id: busyGate.id,
            outcome: .changesRequested(feedback: "Wait until idle"),
            resolvedBy: .terminal
        )
        XCTAssertEqual(busyResolution.gate.state, .changesRequested(feedback: "Wait until idle"))
        XCTAssertEqual(busyResolution.deliveryStatus, .skippedBusyOrNotWaiting)
        XCTAssertNil(busyResolution.deliveredMessage)
    }

    // MARK: - Persistence, 0600 Permissions, Private Workspace Exclusion & Decision History

    func testPersistenceRoundTripPermissionsPrivateExclusionAndDecisionHistory() throws {
        let dir = try makeTempDir()
        let publicWorkspaceID = UUID()
        let privateWorkspaceID = UUID()
        let publicSurfaceID = UUID()
        let privateSurfaceID = UUID()
        let t0 = Date(timeIntervalSince1970: 1_760_100_000)
        let t1 = t0.addingTimeInterval(30)
        let t2 = t0.addingTimeInterval(60)

        let recorder = DeliveryRecorder()
        let (store, history, gateFile, historyFile) = makeIsolatedStores(
            dir: dir,
            privateWorkspaceIDs: [privateWorkspaceID]
        ) { ws, surface, message in
            recorder.record(workspaceID: ws, surfaceID: surface, message: message)
            return .delivered
        }

        let receipt = UltronProofReceipt.fromExitCode(
            0,
            kind: .test,
            command: "swift test",
            summary: "14/14 passed",
            recordedAt: t0
        )

        let publicPending = try store.open(
            workspaceID: publicWorkspaceID,
            surfaceID: publicSurfaceID,
            title: "Public pending",
            summary: "Awaiting sign-off",
            receipts: [receipt],
            diffSummary: "+120 -18 across 3 files",
            prLabel: "PR #42",
            workspaceTitle: "Core Engine",
            surfaceTitle: "Claude",
            createdAt: t0
        )

        let publicResolved = try store.open(
            workspaceID: publicWorkspaceID,
            surfaceID: publicSurfaceID,
            title: "Public approved",
            summary: "Migration verified",
            receipts: [receipt],
            prLabel: "PR #43",
            workspaceTitle: "Core Engine",
            surfaceTitle: "Codex",
            createdAt: t0.addingTimeInterval(5)
        )
        let approvedResolution = try store.resolve(
            id: publicResolved.id,
            outcome: .approve(note: "Verified receipts"),
            resolvedBy: .companion,
            now: t1
        )
        XCTAssertEqual(approvedResolution.gate.resolvedBy, .companion)

        let privateGate = try store.open(
            workspaceID: privateWorkspaceID,
            surfaceID: privateSurfaceID,
            title: "Secret payroll milestone",
            summary: "Must never touch disk",
            receipts: [receipt],
            workspaceTitle: "Private Vault",
            createdAt: t0.addingTimeInterval(10)
        )
        let privateResolution = try store.resolve(
            id: privateGate.id,
            outcome: .changesRequested(feedback: "Private feedback"),
            resolvedBy: .terminal,
            now: t2
        )
        // Private workspace never receives external delivery and never leaks to decision history.
        XCTAssertEqual(privateResolution.deliveryStatus, .skippedPrivateWorkspace)
        XCTAssertEqual(recorder.count, 0)

        // Verify 0600 permissions on persisted gate file.
        let attrs = try FileManager.default.attributesOfItem(atPath: gateFile.path)
        let posixPermissions = (attrs[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(posixPermissions, 0o600)

        // Verify raw file contents exclude private workspace gate completely.
        let rawText = try String(contentsOf: gateFile, encoding: .utf8)
        XCTAssertTrue(rawText.contains(publicPending.id.uuidString))
        XCTAssertTrue(rawText.contains(publicResolved.id.uuidString))
        XCTAssertFalse(rawText.contains(privateGate.id.uuidString))
        XCTAssertFalse(rawText.contains("Secret payroll milestone"))

        // Reload into fresh store and verify round-trip fidelity.
        let reloadedHistory = GlobalChatDecisionHistoryStore(fileURL: historyFile)
        let reloadedStore = WorkspaceApprovalGateStore(
            fileURL: gateFile,
            decisionHistory: reloadedHistory,
            isPrivateWorkspace: { $0 == privateWorkspaceID }
        )

        XCTAssertEqual(reloadedStore.list(includePrivate: true).count, 2)
        XCTAssertNil(reloadedStore.gate(id: privateGate.id))

        let roundTrippedPending = try XCTUnwrap(reloadedStore.gate(id: publicPending.id))
        XCTAssertEqual(roundTrippedPending.workspaceID, publicWorkspaceID)
        XCTAssertEqual(roundTrippedPending.surfaceID, publicSurfaceID)
        XCTAssertEqual(roundTrippedPending.title, "Public pending")
        XCTAssertEqual(roundTrippedPending.diffSummary, "+120 -18 across 3 files")
        XCTAssertEqual(roundTrippedPending.prLabel, "PR #42")
        XCTAssertEqual(roundTrippedPending.proofVerdict, .pass)
        XCTAssertEqual(roundTrippedPending.state, .pending)

        let roundTrippedApproved = try XCTUnwrap(reloadedStore.gate(id: publicResolved.id))
        XCTAssertEqual(roundTrippedApproved.state, .approved(note: "Verified receipts"))
        XCTAssertEqual(roundTrippedApproved.resolvedBy, .companion)
        XCTAssertEqual(roundTrippedApproved.resolvedAt, t1)

        // Verify GlobalChatDecisionHistory recorded public resolution with resolver attribution
        // and excluded private workspace resolution.
        let recordedDecisions = history.recent(limit: 20)
        XCTAssertEqual(recordedDecisions.count, 1)
        let decision = try XCTUnwrap(recordedDecisions.first)
        XCTAssertEqual(decision.id, publicResolved.id)
        XCTAssertEqual(decision.workspaceID, publicWorkspaceID)
        XCTAssertEqual(decision.surfaceID, publicSurfaceID)
        XCTAssertEqual(decision.workspaceTitle, "Core Engine")
        XCTAssertEqual(decision.surfaceTitle, "Codex")
        XCTAssertEqual(decision.resolvedBy, .companion)
        XCTAssertEqual(decision.outcome, "Approved: Verified receipts")
        XCTAssertEqual(decision.resolvedAt, t1)

        // Reloaded decision history matches.
        XCTAssertEqual(reloadedHistory.recent(limit: 20).map(\.id), [publicResolved.id])
    }

    // MARK: - The `desktop` resolver

    @MainActor
    func testSocketCannotRecordADecisionAsMadeOnTheDesktop() throws {
        let (store, history, _, _) = makeIsolatedStores(dir: try makeTempDir())
        let gate = try store.open(workspaceID: UUID(), title: "Release", summary: "Ready")

        for claimed in ["desktop", "Desktop", " desktop "] {
            let result = TerminalController.shared.v2GateResolve(
                params: ["gate_id": gate.id.uuidString, "outcome": "approve", "resolved_by": claimed],
                store: store
            )
            guard case let .err(code, message, _) = result else {
                return XCTFail("Expected gate.resolve to refuse resolved_by '\(claimed)', got \(result)")
            }
            XCTAssertEqual(code, "invalid_params")
            XCTAssertEqual(message, "resolved_by must be one of: companion, terminal, autopilot, system")
        }
        XCTAssertEqual(store.gate(id: gate.id)?.state, .pending)
        XCTAssertTrue(history.recent().isEmpty)
    }

    @MainActor
    func testDesktopDecisionReadsBackFromDiskAndOverTheSocket() throws {
        let (store, _, gateFile, historyFile) = makeIsolatedStores(dir: try makeTempDir())
        let gate = try store.open(workspaceID: UUID(), title: "Release", summary: "Ready")
        _ = try store.resolve(id: gate.id, outcome: .approve(), resolvedBy: .desktop)

        let reloadedHistory = GlobalChatDecisionHistoryStore(fileURL: historyFile)
        XCTAssertEqual(reloadedHistory.recent().map(\.resolvedBy), [.desktop])
        let reloaded = WorkspaceApprovalGateStore(
            fileURL: gateFile, decisionHistory: reloadedHistory, isPrivateWorkspace: { _ in false }
        )
        XCTAssertEqual(reloaded.gate(id: gate.id)?.resolvedBy, .desktop)

        guard case let .ok(raw) = TerminalController.shared.v2GateList(params: [:], store: reloaded),
              let gates = (raw as? [String: Any])?["gates"] as? [[String: Any]] else {
            return XCTFail("Expected gate.list to succeed")
        }
        XCTAssertEqual(gates.first?["resolved_by"] as? String, "desktop")
    }

    // MARK: - V2 Socket Handlers (`gate.open`, `gate.list`, `gate.resolve`)

    @MainActor
    private func openedGate(_ changes: [String: Any], in store: WorkspaceApprovalGateStore) throws -> [String: Any]? {
        let params = ["workspace_id": UUID().uuidString, "title": "Ship it", "summary": "Ready"].merging(changes) { $1 }
        switch TerminalController.shared.v2GateOpen(params: params, store: store, resolveTitles: false) {
        case .ok(let raw):
            return try XCTUnwrap((raw as? [String: Any])?["gate"] as? [String: Any])
        case .err(let code, _, _):
            XCTAssertEqual(code, "invalid_params")
            return nil
        }
    }

    @MainActor
    func testPassWithAFailingExitCodeIsStoredAsAFailure() throws {
        let (store, _, _, _) = makeIsolatedStores(dir: try makeTempDir())
        for (verdict, exitCode, expected) in [
            ("pass", 1, "fail"), ("pass", -1, "fail"), ("pass", 0, "pass"),
            ("cannot_tell", 1, "cannot_tell"), ("fail", 0, "fail"),
        ] {
            let receipt: [String: Any] = ["kind": "test", "summary": "Tests", "verdict": verdict, "exit_code": exitCode]
            let gate = try XCTUnwrap(openedGate(["receipts": [receipt]], in: store))
            XCTAssertEqual(gate["proof_verdict"] as? String, expected, "\(verdict) with exit code \(exitCode)")
            XCTAssertEqual((gate["receipts"] as? [[String: Any]])?.first?["verdict"] as? String, expected)
        }
    }

    @MainActor
    func testTitleAndSummaryAreBoundedInBytesAsWellAsCharacters() throws {
        let (store, _, _, _) = makeIsolatedStores(dir: try makeTempDir())
        // One character each: a letter under a tower of two-byte combining marks.
        let tower = { (bytes: Int) in "a" + String(repeating: "\u{0301}", count: (bytes - 1) / 2) }
        XCTAssertNotNil(try openedGate(["title": tower(1023), "summary": tower(16383)], in: store))
        XCTAssertNil(try openedGate(["title": tower(1025)], in: store))
        XCTAssertNil(try openedGate(["summary": tower(16385)], in: store))
        XCTAssertNil(try openedGate(["title": String(repeating: "a", count: 257)], in: store))
        XCTAssertEqual(store.list(limit: 10).count, 1)
    }

    @MainActor
    func testV2SocketHandlersOpenListAndResolveWithValidation() throws {
        let dir = try makeTempDir()
        let (store, history, _, _) = makeIsolatedStores(dir: dir)
        let controller = TerminalController.shared
        let workspaceID = UUID()
        let surfaceID = UUID()

        // 1. gate.open with mixed receipts (exit_code=0 -> pass, explicit fail -> fail => rollup .fail)
        let openResult = controller.v2GateOpen(
            params: [
                "workspace_id": workspaceID.uuidString,
                "surface_id": surfaceID.uuidString,
                "title": "Release candidate",
                "summary": "Ready for milestone review",
                "diff_summary": "+40 -10 in 2 files",
                "pr_label": "PR #101",
                "receipts": [
                    ["kind": "build", "summary": "Build green", "exit_code": 0],
                    ["kind": "test", "summary": "1 test failed", "verdict": "fail", "exit_code": 1],
                ],
            ],
            store: store,
            resolveTitles: false
        )

        guard case let .ok(openRaw) = openResult,
              let openPayload = openRaw as? [String: Any] else {
            return XCTFail("Expected gate.open to succeed, got \(openResult)")
        }
        let gateIDString = try XCTUnwrap(openPayload["gate_id"] as? String)
        let openGateDict = try XCTUnwrap(openPayload["gate"] as? [String: Any])
        XCTAssertEqual(openGateDict["proof_verdict"] as? String, "fail")
        XCTAssertEqual(openGateDict["state"] as? String, "pending")
        XCTAssertEqual(openGateDict["pr_label"] as? String, "PR #101")

        // 2. gate.list filtered by workspace_id & state=pending
        let listResult = controller.v2GateList(
            params: [
                "workspace_id": workspaceID.uuidString,
                "state": "pending",
            ],
            store: store
        )
        guard case let .ok(listRaw) = listResult,
              let listPayload = listRaw as? [String: Any] else {
            return XCTFail("Expected gate.list to succeed, got \(listResult)")
        }
        XCTAssertEqual(listPayload["count"] as? Int, 1)

        // 3. gate.resolve changes_requested with empty feedback -> invalid_params
        let emptyFeedbackResult = controller.v2GateResolve(
            params: [
                "gate_id": gateIDString,
                "outcome": "changes_requested",
                "feedback": "   ",
                "resolved_by": "companion",
            ],
            store: store
        )
        guard case let .err(emptyCode, _, _) = emptyFeedbackResult else {
            return XCTFail("Expected invalid_params for empty feedback")
        }
        XCTAssertEqual(emptyCode, "invalid_params")

        // 4. gate.resolve changes_requested with valid feedback -> ok + delivered
        let resolveResult = controller.v2GateResolve(
            params: [
                "gate_id": gateIDString,
                "outcome": "changes_requested",
                "feedback": "Fix failing unit test before merging",
                "resolved_by": "companion",
            ],
            store: store
        )
        guard case let .ok(resolveRaw) = resolveResult,
              let resolvePayload = resolveRaw as? [String: Any] else {
            return XCTFail("Expected gate.resolve to succeed, got \(resolveResult)")
        }
        let resolvedGateDict = try XCTUnwrap(resolvePayload["gate"] as? [String: Any])
        XCTAssertEqual(resolvedGateDict["state"] as? String, "changes_requested")
        XCTAssertEqual(resolvedGateDict["feedback"] as? String, "Fix failing unit test before merging")
        XCTAssertEqual(resolvedGateDict["resolved_by"] as? String, "companion")
        XCTAssertEqual(resolvePayload["delivery_status"] as? String, "delivered")

        // 5. Re-resolving settled gate -> conflict
        let conflictResult = controller.v2GateResolve(
            params: [
                "gate_id": gateIDString,
                "outcome": "approve",
                "resolved_by": "terminal",
            ],
            store: store
        )
        guard case let .err(conflictCode, _, _) = conflictResult else {
            return XCTFail("Expected conflict when re-resolving settled gate")
        }
        XCTAssertEqual(conflictCode, "conflict")

        // Decision history captured resolver attribution
        let decision = try XCTUnwrap(history.recent(limit: 5).first)
        XCTAssertEqual(decision.resolvedBy, .companion)
        XCTAssertEqual(decision.outcome, "Changes requested: Fix failing unit test before merging")
    }
}
