import XCTest

#if canImport(Programa_DEV)
@testable import Programa_DEV
#elseif canImport(Programa)
@testable import Programa
#endif

@MainActor
final class DurableAttentionStoreTests: XCTestCase {
    private func makeTempDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ultron-durable-attention-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func makeWorkspace(id: UUID = UUID(), title: String = "payments", surfaceIDs: [UUID]) -> GlobalChatWorkspace {
        GlobalChatWorkspace(
            id: id,
            title: title,
            surfaces: surfaceIDs.enumerated().map { index, surfaceID in
                GlobalChatSurface(
                    id: surfaceID,
                    title: "Agent \(index + 1)",
                    provider: .claude,
                    activity: .idle,
                    prompt: nil
                )
            }
        )
    }

    func testAtomicRoundTripForCardsAndUsageLimitResumesWith0600Permissions() throws {
        let dir = try makeTempDirectory()
        let fileURL = dir.appendingPathComponent("ultron-pending-state.json")
        let baseDate = Date(timeIntervalSince1970: 1_750_000_000)
        let resetsAt = baseDate.addingTimeInterval(300)
        let wsID = UUID()
        let surfID = UUID()
        let followUpID = UUID()
        let askID = UUID()
        let shipID = UUID()
        let taskID = UUID()
        let limitID = UUID()

        let store = GlobalChatPendingStateStore(fileURL: fileURL)
        let cards = GlobalChatCards(store: store, isPrivateWorkspace: { _ in false }, reconcileLiveRuntime: false)
        let limits = GlobalChatUsageLimits(
            store: store,
            isPrivateWorkspace: { _ in false },
            now: { baseDate },
            onOutcome: { _, _, _ in }
        )
        defer { limits.cancelAllTimers() }

        let followUpAction = GlobalChatAction(
            id: followUpID,
            workspaceID: wsID,
            surfaceID: surfID,
            workspaceTitle: "payments",
            surfaceTitle: "Claude",
            text: "Run the integration suite"
        )
        cards.add(.followUp(followUpAction), id: followUpID, date: baseDate)

        let ask = GlobalChatAsk(
            workspaceID: wsID,
            surfaceID: surfID,
            workspaceTitle: "payments",
            surfaceTitle: "Claude",
            provider: .claude,
            question: "Which target should I deploy to?",
            options: ["Staging", "Production"]
        )
        let askSession = AgentSessionKey(provider: "claude-code", sessionId: "sess-ask-1", pid: 4242)
        cards.add(.ask(ask), id: askID, date: baseDate.addingTimeInterval(5), boundSession: askSession)

        let ship = GlobalChatShip(
            workspaceID: wsID,
            surfaceID: surfID,
            workspaceTitle: "payments",
            number: 88,
            label: "feat/durable-attention",
            headSHA: "0123456789abcdef0123456789abcdef01234567"
        )
        cards.add(
            .ship(ship),
            id: shipID,
            date: baseDate.addingTimeInterval(10),
            boundSession: askSession,
            repoSlug: "darkroomengineering/programa"
        )

        let task = GlobalChatTaskProposal(
            id: taskID,
            source: .granted(repositoryID: UUID()),
            repositoryName: "programa",
            title: "Audit durable store",
            prompt: "Verify restart recovery behavior"
        )
        cards.add(.task(task), id: taskID, date: baseDate.addingTimeInterval(15))
        XCTAssertTrue(cards.settle(taskID, as: .answered(choice: "start")))

        let noticeText = "You've hit your usage limit. Resets at 5:00 PM."
        let limitAction = GlobalChatAction(
            id: limitID,
            workspaceID: wsID,
            surfaceID: surfID,
            workspaceTitle: "payments",
            surfaceTitle: "Codex",
            text: "continue",
            usageLimit: GlobalChatUsageLimit(
                resetsAt: resetsAt,
                provider: .codex,
                notice: noticeText
            )
        )
        let limitSession = AgentSessionKey(provider: "codex", sessionId: "sess-limit-1", pid: 5151)
        XCTAssertTrue(limits.registerOffer(action: limitAction, notice: noticeText, boundSession: limitSession))
        XCTAssertEqual(limits.resume(limitID), true)

        // Verify file exists with strict 0600 permissions and no leftover temp files.
        let attributes = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        let mode = try XCTUnwrap(attributes[.posixPermissions] as? NSNumber).intValue
        XCTAssertEqual(mode & 0o777, 0o600)
        let directoryContents = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        XCTAssertEqual(directoryContents, ["ultron-pending-state.json"])

        // Reload fresh instances simulating an app restart.
        let reloadedStore = GlobalChatPendingStateStore(fileURL: fileURL)
        let reloadedCards = GlobalChatCards(store: reloadedStore, isPrivateWorkspace: { _ in false }, reconcileLiveRuntime: false)
        let reloadedLimits = GlobalChatUsageLimits(
            store: reloadedStore,
            isPrivateWorkspace: { _ in false },
            now: { baseDate.addingTimeInterval(10) },
            onOutcome: { _, _, _ in }
        )
        defer { reloadedLimits.cancelAllTimers() }

        XCTAssertEqual(reloadedCards.all.map(\.id), [followUpID, askID, shipID, taskID])
        XCTAssertEqual(reloadedCards.card(followUpID)?.state, .pending)
        XCTAssertEqual(reloadedCards.card(askID)?.state, .pending)
        XCTAssertEqual(reloadedCards.card(shipID)?.state, .pending)
        XCTAssertEqual(reloadedCards.card(taskID)?.state, .answered(choice: "start"))

        let persistedCards = reloadedStore.loadCards()
        XCTAssertEqual(persistedCards.first(where: { $0.card.id == askID })?.boundSession, askSession)
        XCTAssertEqual(persistedCards.first(where: { $0.card.id == shipID })?.repoSlug, "darkroomengineering/programa")

        XCTAssertEqual(reloadedLimits.actions.count, 1)
        let reloadedLimit = try XCTUnwrap(reloadedLimits.actions.first)
        XCTAssertEqual(reloadedLimit.id, limitID)
        XCTAssertEqual(reloadedLimit.workspaceID, wsID)
        XCTAssertEqual(reloadedLimit.surfaceID, surfID)
        XCTAssertEqual(reloadedLimit.usageLimit?.provider, .codex)
        XCTAssertEqual(reloadedLimit.usageLimit?.notice, noticeText)
        let expectedResumeAt = resetsAt.addingTimeInterval(60)
        XCTAssertEqual(
            try XCTUnwrap(reloadedLimit.usageLimit?.resumeAt).timeIntervalSince1970,
            expectedResumeAt.timeIntervalSince1970,
            accuracy: 1.0
        )

        // Dismissing removes the usage-limit resume from disk as well.
        reloadedLimits.dismiss(limitID)
        XCTAssertTrue(GlobalChatPendingStateStore(fileURL: fileURL).loadUsageLimits().isEmpty)
    }

    func testStaleTargetReconciliationSupersedesPendingCardsOnRestart() throws {
        let dir = try makeTempDirectory()
        let fileURL = dir.appendingPathComponent("ultron-pending-state.json")
        let baseDate = Date(timeIntervalSince1970: 1_750_000_000)

        let liveWS = UUID()
        let liveSurf = UUID()
        let vanishedSurf = UUID()
        let vanishedWS = UUID()
        let vanishedWSSurf = UUID()

        let liveFollowUpID = UUID()
        let vanishedWorkspaceCardID = UUID()
        let vanishedSurfaceAskID = UUID()
        let vanishedShipID = UUID()
        let pendingTaskID = UUID()
        let settledVanishedID = UUID()

        do {
            let store = GlobalChatPendingStateStore(fileURL: fileURL)
            let cards = GlobalChatCards(store: store, isPrivateWorkspace: { _ in false }, reconcileLiveRuntime: false)

            cards.add(.followUp(GlobalChatAction(
                id: liveFollowUpID, workspaceID: liveWS, surfaceID: liveSurf,
                workspaceTitle: "live-ws", surfaceTitle: "Claude", text: "Keep going"
            )), id: liveFollowUpID, date: baseDate)

            cards.add(.followUp(GlobalChatAction(
                id: vanishedWorkspaceCardID, workspaceID: vanishedWS, surfaceID: vanishedWSSurf,
                workspaceTitle: "closed-ws", surfaceTitle: "Codex", text: "Finish tests"
            )), id: vanishedWorkspaceCardID, date: baseDate.addingTimeInterval(1))

            cards.add(.ask(GlobalChatAsk(
                workspaceID: liveWS, surfaceID: vanishedSurf,
                workspaceTitle: "live-ws", surfaceTitle: "Closed Pane",
                provider: .claude, question: "Proceed with migration?", options: ["Yes", "No"]
            )), id: vanishedSurfaceAskID, date: baseDate.addingTimeInterval(2))

            cards.add(.ship(GlobalChatShip(
                workspaceID: vanishedWS, surfaceID: vanishedWSSurf,
                workspaceTitle: "closed-ws", number: 12, label: "fix/bug",
                headSHA: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
            )), id: vanishedShipID, date: baseDate.addingTimeInterval(3), repoSlug: "acme/app")

            cards.add(.task(GlobalChatTaskProposal(
                id: pendingTaskID, source: .granted(repositoryID: UUID()),
                repositoryName: "app", title: "Run audit", prompt: "Audit endpoints"
            )), id: pendingTaskID, date: baseDate.addingTimeInterval(4))

            cards.add(.followUp(GlobalChatAction(
                id: settledVanishedID, workspaceID: vanishedWS, surfaceID: vanishedWSSurf,
                workspaceTitle: "closed-ws", surfaceTitle: "Codex", text: "Already sent"
            )), id: settledVanishedID, date: baseDate.addingTimeInterval(5))
            XCTAssertTrue(cards.settle(settledVanishedID, as: .answered(choice: "send")))
        }

        // Simulate restart with only `liveWS` / `liveSurf` still open.
        let reloadedStore = GlobalChatPendingStateStore(fileURL: fileURL)
        let reloadedCards = GlobalChatCards(store: reloadedStore, isPrivateWorkspace: { _ in false }, reconcileLiveRuntime: false)
        let liveSnapshot = [makeWorkspace(id: liveWS, title: "live-ws", surfaceIDs: [liveSurf])]
        reloadedCards.reconcile(liveSnapshot)

        XCTAssertEqual(reloadedCards.card(liveFollowUpID)?.state, .pending)
        XCTAssertEqual(reloadedCards.card(pendingTaskID)?.state, .pending)
        XCTAssertEqual(reloadedCards.card(vanishedWorkspaceCardID)?.state, .superseded)
        XCTAssertEqual(reloadedCards.card(vanishedSurfaceAskID)?.state, .superseded)
        XCTAssertEqual(reloadedCards.card(vanishedShipID)?.state, .superseded)
        XCTAssertEqual(reloadedCards.card(settledVanishedID)?.state, .answered(choice: "send"))

        // Verify reconciled `.superseded` transitions were persisted back to disk.
        let persistedAfterReconcile = GlobalChatPendingStateStore(fileURL: fileURL).loadCards()
        XCTAssertEqual(persistedAfterReconcile.first(where: { $0.card.id == vanishedWorkspaceCardID })?.card.state, .superseded)
        XCTAssertEqual(persistedAfterReconcile.first(where: { $0.card.id == vanishedSurfaceAskID })?.card.state, .superseded)
        XCTAssertEqual(persistedAfterReconcile.first(where: { $0.card.id == vanishedShipID })?.card.state, .superseded)
        XCTAssertEqual(persistedAfterReconcile.first(where: { $0.card.id == liveFollowUpID })?.card.state, .pending)
    }

    func testUsageLimitResumesRescheduleFutureAndPruneExpiredOrMissingTargets() throws {
        let dir = try makeTempDirectory()
        let fileURL = dir.appendingPathComponent("ultron-pending-state.json")
        let restartNow = Date(timeIntervalSince1970: 1_750_010_000)

        let liveWS = UUID()
        let liveSurfFuture = UUID()
        let liveSurfExpired = UUID()
        let goneWS = UUID()
        let goneSurf = UUID()

        let futureID = UUID()
        let expiredID = UUID()
        let missingTargetID = UUID()

        let futureResumeAt = restartNow.addingTimeInterval(600)
        let expiredResumeAt = restartNow.addingTimeInterval(-120)

        let seedStore = GlobalChatPendingStateStore(fileURL: fileURL)
        seedStore.saveUsageLimits([
            GlobalChatPersistedUsageLimitResume(
                workspaceID: liveWS,
                surfaceID: liveSurfFuture,
                action: GlobalChatAction(
                    id: futureID, workspaceID: liveWS, surfaceID: liveSurfFuture,
                    workspaceTitle: "api", surfaceTitle: "Claude", text: "continue",
                    usageLimit: GlobalChatUsageLimit(
                        resetsAt: restartNow.addingTimeInterval(540),
                        provider: .claude,
                        notice: "Usage limit reached. Resets at 4:00 PM.",
                        resumeAt: futureResumeAt
                    )
                ),
                resumeAt: futureResumeAt,
                provider: .claude,
                notice: "Usage limit reached. Resets at 4:00 PM."
            ),
            GlobalChatPersistedUsageLimitResume(
                workspaceID: liveWS,
                surfaceID: liveSurfExpired,
                action: GlobalChatAction(
                    id: expiredID, workspaceID: liveWS, surfaceID: liveSurfExpired,
                    workspaceTitle: "api", surfaceTitle: "Codex", text: "continue",
                    usageLimit: GlobalChatUsageLimit(
                        resetsAt: restartNow.addingTimeInterval(-180),
                        provider: .codex,
                        notice: "Usage limit reached. Resets at 3:00 PM.",
                        resumeAt: expiredResumeAt
                    )
                ),
                resumeAt: expiredResumeAt,
                provider: .codex,
                notice: "Usage limit reached. Resets at 3:00 PM."
            ),
            GlobalChatPersistedUsageLimitResume(
                workspaceID: goneWS,
                surfaceID: goneSurf,
                action: GlobalChatAction(
                    id: missingTargetID, workspaceID: goneWS, surfaceID: goneSurf,
                    workspaceTitle: "deleted", surfaceTitle: "Codex", text: "continue",
                    usageLimit: GlobalChatUsageLimit(
                        resetsAt: restartNow.addingTimeInterval(540),
                        provider: .codex,
                        notice: "Usage limit reached. Resets at 4:00 PM.",
                        resumeAt: futureResumeAt
                    )
                ),
                resumeAt: futureResumeAt,
                provider: .codex,
                notice: "Usage limit reached. Resets at 4:00 PM."
            ),
        ])

        let reloadedStore = GlobalChatPendingStateStore(fileURL: fileURL)
        let limits = GlobalChatUsageLimits(
            store: reloadedStore,
            isPrivateWorkspace: { _ in false },
            now: { restartNow },
            onOutcome: { _, _, _ in }
        )
        defer { limits.cancelAllTimers() }

        // Before reconcile, loaded resumes are not yet armed.
        XCTAssertEqual(limits.actions.count, 3)
        XCTAssertFalse(limits.hasActiveTimer(for: futureID))

        let liveWorkspaces = [makeWorkspace(id: liveWS, title: "api", surfaceIDs: [liveSurfFuture, liveSurfExpired])]
        let outcome = limits.reconcile(liveWorkspaces, now: restartNow)

        XCTAssertEqual(outcome.rescheduledIDs, [futureID])
        XCTAssertEqual(outcome.expiredIDs, [expiredID])
        XCTAssertEqual(outcome.missingTargetIDs, [missingTargetID])
        XCTAssertEqual(limits.actions.map(\.id), [futureID])
        XCTAssertTrue(limits.hasActiveTimer(for: futureID))
        XCTAssertFalse(limits.hasActiveTimer(for: expiredID))
        XCTAssertFalse(limits.hasActiveTimer(for: missingTargetID))

        // Confirm pruned resumes were also removed from disk.
        let onDisk = GlobalChatPendingStateStore(fileURL: fileURL).loadUsageLimits()
        XCTAssertEqual(onDisk.map(\.action.id), [futureID])
    }

    func testPrivateWorkspaceCardsAndResumesAreNeverPersistedAndArePurgedWhenMarkedPrivate() throws {
        let dir = try makeTempDirectory()
        let fileURL = dir.appendingPathComponent("ultron-pending-state.json")
        let baseDate = Date(timeIntervalSince1970: 1_750_000_000)

        let privateWS = UUID()
        let privateSurf = UUID()
        let publicWS = UUID()
        let publicSurf = UUID()
        var privateIDs: Set<UUID> = [privateWS]

        let store = GlobalChatPendingStateStore(fileURL: fileURL)
        let cards = GlobalChatCards(
            store: store,
            isPrivateWorkspace: { privateIDs.contains($0) },
            reconcileLiveRuntime: false
        )
        let limits = GlobalChatUsageLimits(
            store: store,
            isPrivateWorkspace: { privateIDs.contains($0) },
            now: { baseDate },
            onOutcome: { _, _, _ in }
        )
        defer { limits.cancelAllTimers() }

        let privateCardID = UUID()
        let publicCardID = UUID()
        let privateLimitID = UUID()
        let publicLimitID = UUID()

        cards.add(.followUp(GlobalChatAction(
            id: privateCardID, workspaceID: privateWS, surfaceID: privateSurf,
            workspaceTitle: "secret-project", surfaceTitle: "Claude", text: "Top secret plan"
        )), id: privateCardID, date: baseDate)

        cards.add(.followUp(GlobalChatAction(
            id: publicCardID, workspaceID: publicWS, surfaceID: publicSurf,
            workspaceTitle: "public-project", surfaceTitle: "Claude", text: "Public plan"
        )), id: publicCardID, date: baseDate)

        XCTAssertFalse(limits.registerOffer(
            action: GlobalChatAction(
                id: privateLimitID, workspaceID: privateWS, surfaceID: privateSurf,
                workspaceTitle: "secret-project", surfaceTitle: "Claude", text: "continue",
                usageLimit: GlobalChatUsageLimit(
                    resetsAt: baseDate.addingTimeInterval(300),
                    provider: .claude,
                    notice: "Secret workspace limit notice"
                )
            ),
            notice: "Secret workspace limit notice"
        ))

        XCTAssertTrue(limits.registerOffer(
            action: GlobalChatAction(
                id: publicLimitID, workspaceID: publicWS, surfaceID: publicSurf,
                workspaceTitle: "public-project", surfaceTitle: "Codex", text: "continue",
                usageLimit: GlobalChatUsageLimit(
                    resetsAt: baseDate.addingTimeInterval(300),
                    provider: .codex,
                    notice: "Public workspace limit notice"
                )
            ),
            notice: "Public workspace limit notice"
        ))
        XCTAssertEqual(limits.resume(publicLimitID), true)

        // Verify disk file never contains the private workspace ID or text.
        let rawJSON = try String(contentsOf: fileURL, encoding: .utf8)
        XCTAssertFalse(rawJSON.contains(privateWS.uuidString))
        XCTAssertFalse(rawJSON.contains("secret-project"))
        XCTAssertFalse(rawJSON.contains("Top secret plan"))
        XCTAssertTrue(rawJSON.contains(publicWS.uuidString))
        XCTAssertTrue(rawJSON.contains("Public plan"))

        // Now mark `publicWS` private retroactively and purge it.
        privateIDs.insert(publicWS)
        cards.purgePrivateWorkspace(publicWS)
        limits.purgePrivateWorkspace(publicWS)

        XCTAssertTrue(cards.all.isEmpty)
        XCTAssertTrue(limits.actions.isEmpty)
        let afterPurgeJSON = try String(contentsOf: fileURL, encoding: .utf8)
        XCTAssertFalse(afterPurgeJSON.contains(publicWS.uuidString))
        XCTAssertFalse(afterPurgeJSON.contains("Public plan"))
    }

    func testSensitiveExcerptScrubbingAndCardCountCap() throws {
        let dir = try makeTempDirectory()
        let fileURL = dir.appendingPathComponent("ultron-pending-state.json")
        let baseDate = Date(timeIntervalSince1970: 1_750_000_000)

        let store = GlobalChatPendingStateStore(fileURL: fileURL, maxCards: 4)
        let wsID = UUID()
        let surfID = UUID()

        let secretText = """
        \u{1B}[31mError:\u{1B}[0m Authorization: Bearer eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9_secret
        OPENAI_API_KEY=sk-proj-1234567890abcdef1234567890
        GITHUB_TOKEN=ghp_1234567890abcdefghijklmnopqrstuv
        db=postgres://admin:supersecretpass@db.internal:5432/prod
        Keep normal status: Pull request #42 passed checks.
        """
        let secretCardID = UUID()
        let secretCard = GlobalChatPersistedCard(
            card: GlobalChatCard(
                id: secretCardID,
                date: baseDate,
                state: .pending,
                content: .followUp(GlobalChatAction(
                    id: secretCardID,
                    workspaceID: wsID,
                    surfaceID: surfID,
                    workspaceTitle: "payments",
                    surfaceTitle: "Claude",
                    text: secretText
                ))
            )
        )

        // Add 5 settled cards + 1 pending secret card against maxCards = 4.
        var batch: [GlobalChatPersistedCard] = []
        for i in 0..<5 {
            let id = UUID()
            batch.append(GlobalChatPersistedCard(
                card: GlobalChatCard(
                    id: id,
                    date: baseDate.addingTimeInterval(Double(i)),
                    state: .dismissed,
                    content: .followUp(GlobalChatAction(
                        id: id, workspaceID: wsID, surfaceID: surfID,
                        workspaceTitle: "payments", surfaceTitle: "Claude", text: "Settled #\(i)"
                    ))
                )
            ))
        }
        batch.append(secretCard)
        store.saveCards(batch)

        let rawJSON = try String(contentsOf: fileURL, encoding: .utf8)
        XCTAssertFalse(rawJSON.contains("eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9_secret"))
        XCTAssertFalse(rawJSON.contains("sk-proj-1234567890abcdef1234567890"))
        XCTAssertFalse(rawJSON.contains("ghp_1234567890abcdefghijklmnopqrstuv"))
        XCTAssertFalse(rawJSON.contains("supersecretpass"))
        XCTAssertFalse(rawJSON.contains("\u{1B}[31m"))
        XCTAssertTrue(rawJSON.contains("[REDACTED]"))
        XCTAssertTrue(rawJSON.contains("Keep normal status: Pull request #42 passed checks."))

        let reloaded = GlobalChatPendingStateStore(fileURL: fileURL, maxCards: 4).loadCards()
        XCTAssertEqual(reloaded.count, 4)
        // Pending card must be preserved when oldest settled cards are evicted.
        XCTAssertTrue(reloaded.contains(where: { $0.card.id == secretCardID && $0.card.state == .pending }))
    }

    func testCorruptedFileLoadsEmptyWithoutCrashing() throws {
        let dir = try makeTempDirectory()
        let fileURL = dir.appendingPathComponent("ultron-pending-state.json")
        try Data("{not valid json".utf8).write(to: fileURL)

        let store = GlobalChatPendingStateStore(fileURL: fileURL)
        XCTAssertTrue(store.loadCards().isEmpty)
        XCTAssertTrue(store.loadUsageLimits().isEmpty)
    }
}
