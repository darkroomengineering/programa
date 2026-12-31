import XCTest

#if canImport(Programa_DEV)
@testable import Programa_DEV
#elseif canImport(Programa)
@testable import Programa
#endif

final class CompanionWorkspaceServiceTests: XCTestCase {
    @MainActor
    func testPhoneCommentDraftCannotMoveWithAReloadedDiff() throws {
        let file = GlobalChatDiff.File(path: "a.txt", oldPath: nil, status: .modified, additions: 1, deletions: 0, hunks: [])
        let original = GlobalChatDiff(
            workspaceID: UUID(), surfaceID: UUID(), files: [file], omittedFiles: 0, worktree: "first"
        )
        let draft = GlobalChatDiff.CommentDraft(diff: original, path: file.path, line: 2)
        draft.text = "  Keep this comment  "
        var moved = original
        moved.worktree = "second"
        XCTAssertNil(draft.request(in: moved))
        moved.worktree = nil
        XCTAssertNil(draft.request(in: moved))
        moved = original
        moved.files = []
        XCTAssertNil(draft.request(in: moved))
        let other = GlobalChatDiff(
            workspaceID: original.workspaceID, surfaceID: UUID(), files: [file], omittedFiles: 0, worktree: original.worktree
        )
        XCTAssertNil(draft.request(in: other))
        XCTAssertEqual(draft.text, "  Keep this comment  ")
        let request = try XCTUnwrap(draft.request(in: original))
        guard case let .reviewComment(workspace, surface, path, start, end, text, worktree) = request else {
            return XCTFail("The draft did not create a line comment")
        }
        XCTAssertEqual(workspace, original.workspaceID)
        XCTAssertEqual(surface, original.surfaceID)
        XCTAssertEqual(path, "a.txt")
        XCTAssertEqual(start, 2)
        XCTAssertEqual(end, 2)
        XCTAssertEqual(text, "Keep this comment")
        XCTAssertEqual(worktree, "first")
    }

    func testWorkspaceWireJSONRoundTrip() throws {
        let workspaceID = UUID()
        let surfaceID = UUID()
        let paneID = UUID()
        let repoID = UUID()
        let specID = UUID()
        let promptID = UUID()

        let snapshot = WorkspaceSnapshot(
            hostName: "Studio Mac",
            hostPlatform: .macos,
            capabilities: WorkspaceCapabilities(
                canView: true,
                canControl: true,
                canCreate: true,
                canCloneGitHub: true,
                canUseGlobalChat: false,
                canDiff: true,
                canDiffActions: true,
                canManagePanes: true,
                canManagePorts: true,
                supportsPush: true,
                supportsLiveTerminal: true
            ),
            workspaces: [
                RemoteWorkspace(
                    id: workspaceID,
                    referenceID: UUID(),
                    title: "programa",
                    directory: "~/Developer/programa",
                    repoRoot: "~/Developer/programa",
                    gitBranch: "feat/companion",
                    isWorktree: true,
                    isPinned: false,
                    unreadCount: 2,
                    pullRequest: RemotePullRequest(
                        number: 42,
                        label: "PR #42",
                        status: .open,
                        checks: .pass,
                        headSHA: String(repeating: "a", count: 40),
                        url: "https://github.com/darkroomengineering/programa/pull/42",
                        surfaceID: surfaceID,
                        canShip: true
                    ),
                    ports: [RemotePort(port: 3000, pid: 1234, process: "node")],
                    surfaces: [
                        RemoteSurface(
                            id: surfaceID,
                            paneID: paneID,
                            title: "claude",
                            provider: .claude,
                            activity: .blocked,
                            prompt: GlobalChatPrompt(id: promptID, kind: .permission, text: "Permission to run: git status"),
                            seatName: "alpha",
                            seatRole: "builder",
                            isFocused: true
                        )
                    ]
                )
            ],
            repositories: [
                RemoteRepository(id: repoID, name: "programa", displayPath: "~/Developer/programa", source: .configured, defaultBranch: "main")
            ],
            layouts: ["agent-shell"],
            attention: [
                WorkspaceAttentionItem(
                    id: promptID,
                    kind: .prompt,
                    workspaceID: workspaceID,
                    surfaceID: surfaceID,
                    workspaceTitle: "programa",
                    surfaceTitle: "claude",
                    date: Date(timeIntervalSince1970: 1_700_000_000),
                    prompt: GlobalChatPrompt(id: promptID, kind: .permission, text: "Permission to run: git status")
                )
            ],
            artifacts: []
        )

        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let encodedResponse = try encoder.encode(MobileChatResponse.workspace(.created(workspaceID: workspaceID, snapshot: snapshot)))
        let decodedResponse = try decoder.decode(MobileChatResponse.self, from: encodedResponse)
        guard case let .workspace(.created(decodedID, decodedSnapshot)) = decodedResponse else {
            return XCTFail("Expected .workspace(.created)")
        }
        XCTAssertEqual(decodedID, workspaceID)
        XCTAssertEqual(decodedSnapshot.hostName, "Studio Mac")
        XCTAssertEqual(decodedSnapshot.hostPlatform, .macos)
        XCTAssertEqual(decodedSnapshot.capabilities, snapshot.capabilities)
        XCTAssertEqual(decodedSnapshot.workspaces, snapshot.workspaces)
        XCTAssertEqual(decodedSnapshot.repositories, snapshot.repositories)
        XCTAssertEqual(decodedSnapshot.layouts, ["agent-shell"])
        XCTAssertEqual(decodedSnapshot.attention.count, 1)

        let createReq = MobileChatRequest.workspace(.create(WorkspaceCreateSpec(
            id: specID,
            mode: .worktreeAgent,
            target: .repository(id: repoID),
            title: "Fix bug",
            branch: "fix/bug",
            baseBranch: "main",
            layout: "agent-shell",
            command: nil,
            provider: .claude,
            prompt: "Investigate test failure"
        )))
        let decodedReq = try decoder.decode(MobileChatRequest.self, from: try encoder.encode(createReq))
        guard case let .workspace(.create(spec)) = decodedReq else {
            return XCTFail("Expected .workspace(.create)")
        }
        XCTAssertEqual(spec.id, specID)
        XCTAssertEqual(spec.mode, .worktreeAgent)
        XCTAssertEqual(spec.target, .repository(id: repoID))
        XCTAssertEqual(spec.provider, .claude)

        let cloneReq = MobileChatRequest.workspace(.cloneAndCreate(WorkspaceCloneSpec(
            id: UUID(),
            slug: "darkroomengineering/programa",
            destination: "/Users/test/Developer/programa",
            mode: .terminal,
            title: "Programa"
        )))
        let decodedClone = try decoder.decode(MobileChatRequest.self, from: try encoder.encode(cloneReq))
        guard case let .workspace(.cloneAndCreate(cloneSpec)) = decodedClone else {
            return XCTFail("Expected .workspace(.cloneAndCreate)")
        }
        XCTAssertEqual(cloneSpec.slug, "darkroomengineering/programa")
        XCTAssertEqual(cloneSpec.mode, .terminal)
    }

    @MainActor
    func testPermissionTierGating() async {
        let workspaceID = UUID()
        let surfaceID = UUID()
        let adapter = makeStubAdapter()
        let service = CompanionWorkspaceService(adapter: adapter)

        // Tier 0: viewWorkspaces == false -> everything returns .disabled.
        let disabledRequests: [WorkspaceRequest] = [
            .snapshot,
            .terminal(workspaceID: workspaceID, surfaceID: surfaceID, promptID: nil),
            .diff(workspaceID: workspaceID, surfaceID: surfaceID),
            .searchRepositories(query: "prog"),
            .rename(workspaceID: workspaceID, title: "New Title"),
            .close(workspaceID: workspaceID),
            .stopPort(workspaceID: workspaceID, pid: 1234),
            .inspectGitHubRepo(slug: "darkroomengineering/programa"),
        ]
        for request in disabledRequests {
            let reply = await service.handle(
                request,
                canView: { false },
                canControl: { false },
                canUseGlobalChat: { false }
            )
            guard case .failure(.disabled) = reply else {
                XCTFail("Expected .disabled when viewWorkspaces is off")
                continue
            }
        }

        // Tier 1: viewWorkspaces == true, controlWorkspaces == false -> snapshot succeeds read-only, mutations return .readOnly.
        let snapshotReply = await service.handle(
            .snapshot,
            canView: { true },
            canControl: { false },
            canUseGlobalChat: { false }
        )
        guard case let .snapshot(readOnlySnapshot) = snapshotReply else {
            return XCTFail("Expected read-only snapshot")
        }
        XCTAssertTrue(readOnlySnapshot.capabilities.canView)
        XCTAssertFalse(readOnlySnapshot.capabilities.canControl)
        XCTAssertFalse(readOnlySnapshot.capabilities.canCreate)
        XCTAssertFalse(readOnlySnapshot.capabilities.canCloneGitHub)
        XCTAssertFalse(readOnlySnapshot.capabilities.canUseGlobalChat)
        XCTAssertTrue(readOnlySnapshot.capabilities.canDiff)
        XCTAssertFalse(readOnlySnapshot.capabilities.canDiffActions)
        XCTAssertFalse(readOnlySnapshot.capabilities.canManagePanes)
        XCTAssertFalse(readOnlySnapshot.capabilities.canManagePorts)

        let mutatingRequests: [WorkspaceRequest] = [
            .create(WorkspaceCreateSpec(id: UUID(), mode: .terminal, target: .path("/tmp"))),
            .inspectGitHubRepo(slug: "darkroomengineering/programa"),
            .cloneAndCreate(WorkspaceCloneSpec(id: UUID(), slug: "darkroomengineering/programa", destination: "/tmp/x", mode: .terminal)),
            .rename(workspaceID: workspaceID, title: "Renamed"),
            .close(workspaceID: workspaceID),
            .createPane(WorkspacePaneCreateSpec(id: UUID(), workspaceID: workspaceID, direction: .right)),
            .closePane(workspaceID: workspaceID, surfaceID: surfaceID),
            .input(workspaceID: workspaceID, surfaceID: surfaceID, input: .text("ls"), id: UUID(), promptID: nil),
            .answerPrompt(promptID: UUID(), allow: true),
            .pickPrompt(promptID: UUID(), number: 1),
            .chooseAsk(cardID: UUID(), option: 0),
            .shipPR(workspaceID: workspaceID, headSHA: String(repeating: "a", count: 40)),
            .scheduleUsageLimitResume(actionID: UUID()),
            .dismissAttention(id: UUID()),
            .reviewComment(workspaceID: workspaceID, surfaceID: surfaceID, filePath: "a.swift", startLine: 1, endLine: 1, text: "fix"),
            .reviewRemoveComment(workspaceID: workspaceID, surfaceID: surfaceID, commentID: UUID()),
            .reviewSend(workspaceID: workspaceID, surfaceID: surfaceID),
            .askToFix(workspaceID: workspaceID, surfaceID: surfaceID, filePath: "a.swift"),
            .revertFile(workspaceID: workspaceID, surfaceID: surfaceID, filePath: "a.swift", revision: "abc"),
            .stopPort(workspaceID: workspaceID, pid: 1234),
        ]
        for request in mutatingRequests {
            let reply = await service.handle(
                request,
                canView: { true },
                canControl: { false },
                canUseGlobalChat: { true }
            )
            guard case .failure(.readOnly) = reply else {
                XCTFail("Expected .readOnly for mutating request when controlWorkspaces is off")
                continue
            }
        }

        // Tier 2 + 3: full capabilities reflected.
        let fullReply = await service.handle(
            .snapshot,
            canView: { true },
            canControl: { true },
            canUseGlobalChat: { true }
        )
        guard case let .snapshot(fullSnapshot) = fullReply else {
            return XCTFail("Expected full snapshot")
        }
        XCTAssertTrue(fullSnapshot.capabilities.canControl)
        XCTAssertTrue(fullSnapshot.capabilities.canCreate)
        XCTAssertTrue(fullSnapshot.capabilities.canCloneGitHub)
        XCTAssertTrue(fullSnapshot.capabilities.canUseGlobalChat)
        XCTAssertTrue(fullSnapshot.capabilities.canManagePanes)
        XCTAssertTrue(fullSnapshot.capabilities.canManagePorts)
    }

    @MainActor
    func testOpenWorkspaceRootsFollowRelinkedCheckoutsAndManagedDirectories() throws {
        let fm = FileManager.default
        let home = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            .resolvingSymlinksInPath().standardizedFileURL
        let first = home.appendingPathComponent("first", isDirectory: true)
        let second = home.appendingPathComponent("second", isDirectory: true)
        let a = first.appendingPathComponent("src", isDirectory: true)
        let b = second.appendingPathComponent("src", isDirectory: true)
        try fm.createDirectory(at: a, withIntermediateDirectories: true)
        addTeardownBlock { try? fm.removeItem(at: home) }
        try fm.createDirectory(at: b, withIntermediateDirectories: true)
        let checkout = home.appendingPathComponent("current")
        let repo = MobileChatRepositoryConfiguration(id: UUID(), name: "current", checkout: checkout)
        let workspaces = [a, b, a].map { Workspace(workingDirectory: $0.path, createInitialTerminal: false) }
        let managed = home.appendingPathComponent("managed")
        func roots() -> [String] {
            CompanionWorkspaceService.openWorkspacePaths(
                for: workspaces, repositories: [repo], homeDirectory: home, worktreesDirectory: managed
            ).map(\.path)
        }

        try fm.createSymbolicLink(at: checkout, withDestinationURL: first)
        XCTAssertEqual(roots(), [first.path, b.path, first.path])
        try fm.removeItem(at: checkout)
        try fm.createSymbolicLink(at: checkout, withDestinationURL: second)
        XCTAssertEqual(roots(), [a.path, second.path, a.path])
        try fm.createSymbolicLink(at: managed, withDestinationURL: second)
        XCTAssertEqual(roots(), [a.path, a.path])
    }

    func testScopeValidationBlocksHiddenAndOutsideHomePaths() throws {
        let fm = FileManager.default
        let fakeHome = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("home-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: fakeHome, withIntermediateDirectories: true)
        addTeardownBlock { try? fm.removeItem(at: fakeHome) }

        let allowed = fakeHome.appendingPathComponent("Allowed/project", isDirectory: true)
        let allowedSub = allowed.appendingPathComponent("sub", isDirectory: true)
        let developerRepo = fakeHome.appendingPathComponent("Developer/app", isDirectory: true)
        let openRepo = fakeHome.appendingPathComponent("Work/open-app", isDirectory: true)
        let sshDir = fakeHome.appendingPathComponent(".ssh", isDirectory: true)
        let claudeDir = fakeHome.appendingPathComponent(".claude", isDirectory: true)
        let configDir = fakeHome.appendingPathComponent(".config/programa", isDirectory: true)
        let hiddenChild = developerRepo.appendingPathComponent(".claude/worktrees/x", isDirectory: true)
        let worktreesDir = fakeHome.appendingPathComponent("Worktrees", isDirectory: true)
        let insideWorktrees = worktreesDir.appendingPathComponent("repo/branch", isDirectory: true)

        for dir in [allowedSub, developerRepo, openRepo, sshDir, claudeDir, configDir, hiddenChild, insideWorktrees] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        // Symlink inside ~/Developer attempting to escape into ~/.ssh.
        let symlinkToSSH = fakeHome.appendingPathComponent("Developer/escape-ssh")
        try fm.createSymbolicLink(at: symlinkToSSH, withDestinationURL: sshDir)

        // Always rejected under BOTH scopes.
        let alwaysBlocked = [
            "~/.ssh",
            "~/.claude",
            "~/.config/programa",
            sshDir.path,
            claudeDir.path,
            configDir.path,
            hiddenChild.path,
            symlinkToSSH.path,
            insideWorktrees.path,
            fakeHome.path,
            "~",
            "/etc",
            "/tmp",
            "relative/path",
        ]
        for scope in WorkspaceScope.allCases {
            for candidate in alwaysBlocked {
                XCTAssertNil(
                    CompanionWorkspaceService.validateDirectoryPath(
                        candidate,
                        scope: scope,
                        allowedRoots: [allowed],
                        openWorkspaceRoots: [openRepo],
                        homeDirectory: fakeHome,
                        worktreesDirectory: worktreesDir
                    ),
                    "Path '\(candidate)' must be blocked under \(scope)"
                )
            }
        }

        // Under .allowedFolders: only configured folders (and their non-hidden descendants) are allowed.
        XCTAssertNotNil(CompanionWorkspaceService.validateDirectoryPath(
            allowed.path, scope: .allowedFolders, allowedRoots: [allowed], openWorkspaceRoots: [openRepo],
            homeDirectory: fakeHome, worktreesDirectory: worktreesDir
        ))
        XCTAssertNotNil(CompanionWorkspaceService.validateDirectoryPath(
            allowedSub.path, scope: .allowedFolders, allowedRoots: [allowed], openWorkspaceRoots: [openRepo],
            homeDirectory: fakeHome, worktreesDirectory: worktreesDir
        ))
        XCTAssertNil(CompanionWorkspaceService.validateDirectoryPath(
            developerRepo.path, scope: .allowedFolders, allowedRoots: [allowed], openWorkspaceRoots: [openRepo],
            homeDirectory: fakeHome, worktreesDirectory: worktreesDir
        ))
        XCTAssertNil(CompanionWorkspaceService.validateDirectoryPath(
            openRepo.path, scope: .allowedFolders, allowedRoots: [allowed], openWorkspaceRoots: [openRepo],
            homeDirectory: fakeHome, worktreesDirectory: worktreesDir
        ))

        // Under .developerAndOpenWorkspaces: allowed folders, ~/Developer, and open workspaces are permitted.
        XCTAssertNotNil(CompanionWorkspaceService.validateDirectoryPath(
            developerRepo.path, scope: .developerAndOpenWorkspaces, allowedRoots: [allowed], openWorkspaceRoots: [openRepo],
            homeDirectory: fakeHome, worktreesDirectory: worktreesDir
        ))
        XCTAssertNotNil(CompanionWorkspaceService.validateDirectoryPath(
            "~/Developer/app", scope: .developerAndOpenWorkspaces, allowedRoots: [allowed], openWorkspaceRoots: [openRepo],
            homeDirectory: fakeHome, worktreesDirectory: worktreesDir
        ))
        XCTAssertNotNil(CompanionWorkspaceService.validateDirectoryPath(
            openRepo.path, scope: .developerAndOpenWorkspaces, allowedRoots: [allowed], openWorkspaceRoots: [openRepo],
            homeDirectory: fakeHome, worktreesDirectory: worktreesDir
        ))

        // Clone destination validation.
        XCTAssertNotNil(CompanionWorkspaceService.validateCloneDestination(
            "~/Developer/new-repo", homeDirectory: fakeHome, worktreesDirectory: worktreesDir
        ))
        XCTAssertNil(CompanionWorkspaceService.validateCloneDestination(
            "~/Developer/.hidden", homeDirectory: fakeHome, worktreesDirectory: worktreesDir
        ))
        XCTAssertNil(CompanionWorkspaceService.validateCloneDestination(
            "~/.ssh/new-repo", homeDirectory: fakeHome, worktreesDirectory: worktreesDir
        ))
        XCTAssertNil(CompanionWorkspaceService.validateCloneDestination(
            "/tmp/new-repo", homeDirectory: fakeHome, worktreesDirectory: worktreesDir
        ))
    }

    @MainActor
    func testIdempotentCreateRenameCloseAndPortOwnershipGuards() async throws {
        let fm = FileManager.default
        let ws1 = UUID()
        let ws2 = UUID()
        var titles: [UUID: String] = [ws1: "One", ws2: "Two"]
        var pinned: Set<UUID> = [ws1]
        var openCallCount = 0
        let repoID = UUID()

        // Create a real temp dir under $HOME/Library/Caches/programa-tests-... so validateDirectoryPath accepts it cleanly.
        let testRoot = fm.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Caches/programa-companion-tests-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: testRoot, withIntermediateDirectories: true)
        addTeardownBlock { try? fm.removeItem(at: testRoot) }
        let canonicalRoot = testRoot.resolvingSymlinksInPath().standardizedFileURL

        let repoConfig = MobileChatRepositoryConfiguration(id: repoID, name: "test-repo", checkout: canonicalRoot)
        var adapter = makeStubAdapter()
        adapter.configuredRepositories = { [repoConfig] }
        adapter.openWorkspace = { _, _, _, _, _, _ in
            openCallCount += 1
            let created = UUID()
            titles[created] = "Created"
            return created
        }
        adapter.renameWorkspace = { id, title in
            guard titles[id] != nil else { return .notFound }
            titles[id] = title
            return nil
        }
        adapter.closeWorkspace = { id in
            guard titles[id] != nil else { return .notFound }
            if let refusal = CompanionWorkspaceService.closeRefusal(
                isPinned: pinned.contains(id),
                workspaceCount: titles.count,
                canClose: !pinned.contains(id)
            ) {
                return refusal
            }
            titles.removeValue(forKey: id)
            return nil
        }
        adapter.stopPort = { id, pid in
            guard id == ws1, pid == 4242 else { return .notFound }
            return nil
        }

        let service = CompanionWorkspaceService(adapter: adapter)

        // 1. Idempotent create.
        let createSpec = WorkspaceCreateSpec(
            id: UUID(),
            mode: .terminal,
            target: .repository(id: repoID),
            title: "My Workspace"
        )
        let firstCreate = await service.handle(
            .create(createSpec),
            canView: { true },
            canControl: { true },
            canUseGlobalChat: { false }
        )
        guard case let .created(firstID, _) = firstCreate else {
            return XCTFail("Expected .created on first call")
        }
        let secondCreate = await service.handle(
            .create(createSpec),
            canView: { true },
            canControl: { true },
            canUseGlobalChat: { false }
        )
        guard case let .created(secondID, _) = secondCreate else {
            return XCTFail("Expected .created on idempotent retry")
        }
        XCTAssertEqual(firstID, secondID)
        XCTAssertEqual(openCallCount, 1)

        // 2. Rename validation and execution.
        let invalidRename = await service.handle(
            .rename(workspaceID: ws1, title: "   \n  "),
            canView: { true },
            canControl: { true },
            canUseGlobalChat: { false }
        )
        guard case .failure(.invalid) = invalidRename else {
            return XCTFail("Expected .invalid for blank rename")
        }
        let validRename = await service.handle(
            .rename(workspaceID: ws1, title: "  Renamed Workspace  "),
            canView: { true },
            canControl: { true },
            canUseGlobalChat: { false }
        )
        guard case .snapshot = validRename else {
            return XCTFail("Expected .snapshot on rename")
        }
        XCTAssertEqual(titles[ws1], "Renamed Workspace")

        // 3. Close guards: pinned refused, unpinned allowed, last workspace refused.
        let pinnedClose = await service.handle(
            .close(workspaceID: ws1),
            canView: { true },
            canControl: { true },
            canUseGlobalChat: { false }
        )
        guard case .failure(.pinned) = pinnedClose else {
            return XCTFail("Expected .pinned for pinned workspace")
        }

        // Close ws2 and created workspace so only ws1 remains.
        let close2 = await service.handle(.close(workspaceID: ws2), canView: { true }, canControl: { true }, canUseGlobalChat: { false })
        guard case .snapshot = close2 else { return XCTFail("Expected ws2 to close") }
        let closeCreated = await service.handle(.close(workspaceID: firstID), canView: { true }, canControl: { true }, canUseGlobalChat: { false })
        guard case .snapshot = closeCreated else { return XCTFail("Expected created workspace to close") }

        pinned.remove(ws1)
        let lastClose = await service.handle(
            .close(workspaceID: ws1),
            canView: { true },
            canControl: { true },
            canUseGlobalChat: { false }
        )
        guard case .failure(.lastWorkspace) = lastClose else {
            return XCTFail("Expected .lastWorkspace when closing last workspace")
        }

        // 4. Stop port validates workspace ownership.
        let wrongPort = await service.handle(
            .stopPort(workspaceID: ws1, pid: 9999),
            canView: { true },
            canControl: { true },
            canUseGlobalChat: { false }
        )
        guard case .failure(.notFound) = wrongPort else {
            return XCTFail("Expected .notFound for unowned pid")
        }
        let rightPort = await service.handle(
            .stopPort(workspaceID: ws1, pid: 4242),
            canView: { true },
            canControl: { true },
            canUseGlobalChat: { false }
        )
        guard case .snapshot = rightPort else {
            return XCTFail("Expected .snapshot for owned pid")
        }
    }

    func testCompanionTaskAccessRepositoryValidationAndLimit() throws {
        XCTAssertEqual(CompanionTaskAccess.maximumWorkspaceRepositories, 64)
        XCTAssertThrowsError(try CompanionTaskAccess.validatedRepositories([]))

        let base = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().standardizedFileURL
        let repos64 = (0..<64).map { idx in
            MobileChatRepositoryConfiguration(
                id: UUID(),
                name: "repo-\(idx)",
                checkout: base.appendingPathComponent("repo-\(idx)", isDirectory: true)
            )
        }
        XCTAssertEqual(try CompanionTaskAccess.validatedRepositories(repos64).count, 64)

        let repos65 = repos64 + [
            MobileChatRepositoryConfiguration(
                id: UUID(),
                name: "repo-64",
                checkout: base.appendingPathComponent("repo-64", isDirectory: true)
            )
        ]
        XCTAssertThrowsError(try CompanionTaskAccess.validatedRepositories(repos65))
    }

    @MainActor
    private func makeStubAdapter() -> CompanionWorkspaceService.HostAdapter {
        CompanionWorkspaceService.HostAdapter(
            workspaceScope: { .allowedFolders },
            configuredRepositories: { [] },
            openWorkspacePaths: { [] },
            workspaceDirectory: { _ in nil },
            workspaceExists: { _ in false },
            renameWorkspace: { _, _ in .notFound },
            closeWorkspace: { _ in .notFound },
            openWorkspace: { _, _, _, _, _, _ in nil },
            createPane: { _, _, _ in .notFound },
            closePane: { _, _ in .notFound },
            stopPort: { _, _ in .notFound },
            hasLayout: { _ in false },
            addConfiguredRepository: { _ in },
            buildSnapshot: { canControl, canUseGlobalChat in
                WorkspaceSnapshot(
                    hostName: "Test Mac",
                    hostPlatform: .macos,
                    capabilities: WorkspaceCapabilities(
                        canView: true,
                        canControl: canControl,
                        canCreate: canControl,
                        canCloneGitHub: canControl,
                        canUseGlobalChat: canUseGlobalChat,
                        canDiff: true,
                        canDiffActions: canControl,
                        canManagePanes: canControl,
                        canManagePorts: canControl,
                        supportsPush: true,
                        supportsLiveTerminal: true
                    ),
                    workspaces: [],
                    repositories: [],
                    layouts: [],
                    attention: [],
                    artifacts: []
                )
            }
        )
    }
}
