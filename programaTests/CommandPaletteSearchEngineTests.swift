import XCTest

#if canImport(Programa_DEV)
@testable import Programa_DEV
#elseif canImport(Programa)
@testable import Programa
#endif

final class CommandPaletteSearchEngineTests: XCTestCase {
    private struct FixtureEntry {
        let id: String
        let rank: Int
        let title: String
        let searchableTexts: [String]
    }

    private struct FixtureResult: Equatable {
        let id: String
        let rank: Int
        let title: String
        let score: Int
        let titleMatchIndices: Set<Int>
    }

    private func makeCommandEntries(count: Int) -> [FixtureEntry] {
        (0..<count).map { index in
            let title: String
            let subtitle: String
            let keywords: [String]

            switch index % 8 {
            case 0:
                title = "Rename Workspace \(index)"
                subtitle = "Workspace"
                keywords = ["rename", "workspace", "title", "project", "switch"]
            case 1:
                title = "Rename Tab \(index)"
                subtitle = "Tab"
                keywords = ["rename", "tab", "surface", "title"]
            case 2:
                title = "Open Current Directory in IDE \(index)"
                subtitle = "Terminal"
                keywords = ["open", "directory", "cwd", "ide", "vscode"]
            case 3:
                title = "Toggle Sidebar \(index)"
                subtitle = "Layout"
                keywords = ["toggle", "sidebar", "layout", "panel"]
            case 4:
                title = "Apply Update If Available \(index)"
                subtitle = "Global"
                keywords = ["apply", "update", "install", "upgrade"]
            case 5:
                title = "Restart CLI Listener \(index)"
                subtitle = "Global"
                keywords = ["restart", "cli", "listener", "socket", "programa"]
            case 6:
                title = "Show Notifications \(index)"
                subtitle = "Notifications"
                keywords = ["notifications", "inbox", "unread", "alerts"]
            default:
                title = "Split Terminal Right \(index)"
                subtitle = "Layout"
                keywords = ["split", "terminal", "right", "layout", "shell"]
            }

            return FixtureEntry(
                id: "command.\(index)",
                rank: index,
                title: title,
                searchableTexts: [title, subtitle] + keywords
            )
        }
    }

    private func makeSwitcherEntries(count: Int) -> [FixtureEntry] {
        (0..<count).map { index in
            let title = "Workspace \(index) Phoenix"
            let keywords = CommandPaletteSwitcherSearchIndexer.keywords(
                baseKeywords: ["workspace", "switch", "go", title],
                metadata: CommandPaletteSwitcherSearchMetadata(
                    directories: ["/Users/example/dev/programa-hq/worktrees/feature-\(index)-rename-tab"],
                    branches: ["feature/rename-tab-\(index)"],
                    ports: [3000 + (index % 20), 9200 + (index % 5)]
                ),
                detail: .workspace
            )
            return FixtureEntry(
                id: "workspace.\(index)",
                rank: index,
                title: title,
                searchableTexts: [title, "Workspace"] + keywords
            )
        }
    }

    private func makeFinderCommandEntries() -> [FixtureEntry] {
        [
            FixtureEntry(
                id: "command.find",
                rank: 0,
                title: "Find...",
                searchableTexts: ["Find...", "Search", "find", "search"]
            ),
            FixtureEntry(
                id: "command.finder",
                rank: 1,
                title: "Open Current Directory in Finder",
                searchableTexts: ["Open Current Directory in Finder", "Terminal", "finder", "directory", "open"]
            ),
            FixtureEntry(
                id: "command.filter",
                rank: 2,
                title: "Filter Sidebar Items",
                searchableTexts: ["Filter Sidebar Items", "Sidebar", "filter", "sidebar", "items"]
            ),
        ]
    }

    private func makeUpdateCommandEntries() -> [FixtureEntry] {
        [
            FixtureEntry(
                id: "command.checkForUpdates",
                rank: 0,
                title: "Check for Updates",
                searchableTexts: ["Check for Updates", "Global", "update", "upgrade", "release"]
            ),
            FixtureEntry(
                id: "command.attemptUpdate",
                rank: 1,
                title: "Attempt Update",
                searchableTexts: ["Attempt Update", "Global", "attempt", "check", "update", "upgrade", "release"]
            ),
            FixtureEntry(
                id: "command.applyUpdateIfAvailable",
                rank: 2,
                title: "Apply Update (If Available)",
                searchableTexts: ["Apply Update (If Available)", "Global", "apply", "install", "update", "available"]
            ),
        ]
    }

    private func optimizedResults(
        entries: [FixtureEntry],
        query: String
    ) -> [FixtureResult] {
        let corpus = entries.map { entry in
            CommandPaletteSearchCorpusEntry(
                payload: entry.id,
                rank: entry.rank,
                title: entry.title,
                searchableTexts: entry.searchableTexts
            )
        }

        return CommandPaletteSearchEngine.search(entries: corpus, query: query) { _, _ in 0 }
            .map {
                FixtureResult(
                    id: $0.payload,
                    rank: $0.rank,
                    title: $0.title,
                    score: $0.score,
                    titleMatchIndices: $0.titleMatchIndices
                )
            }
    }

    private func referenceResults(
        entries: [FixtureEntry],
        query: String
    ) -> [FixtureResult] {
        let queryIsEmpty = query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let results: [FixtureResult] = queryIsEmpty
            ? entries.map { entry in
                FixtureResult(id: entry.id, rank: entry.rank, title: entry.title, score: 0, titleMatchIndices: [])
            }
            : entries.compactMap { entry in
                guard let fuzzyScore = weightedReferenceScore(
                    query: query,
                    entry: entry
                ) else {
                    return nil
                }
                return FixtureResult(
                    id: entry.id,
                    rank: entry.rank,
                    title: entry.title,
                    score: fuzzyScore,
                    titleMatchIndices: CommandPaletteFuzzyMatcher.matchCharacterIndices(
                    query: query,
                        candidate: entry.title
                    )
                )
            }

        return results.sorted { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            if lhs.rank != rhs.rank { return lhs.rank < rhs.rank }
            return lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
        }
    }

    private func weightedReferenceScore(
        query: String,
        entry: FixtureEntry
    ) -> Int? {
        guard let fuzzyScore = CommandPaletteFuzzyMatcher.score(
            query: query,
            candidates: entry.searchableTexts
        ) else {
            return nil
        }
        guard let titleScore = CommandPaletteFuzzyMatcher.score(
            query: query,
            candidate: entry.title
        ) else {
            return fuzzyScore
        }
        return max(fuzzyScore, titleScore + 2000)
    }

    func testOptimizedSearchMatchesReferencePipeline() {
        let commandEntries = makeCommandEntries(count: 96)
        let switcherEntries = makeSwitcherEntries(count: 64)
        let queries = [
            "rename",
            "rename tab",
            "workspace",
            "feature-12",
            "3004",
            "toggle side",
            "open dir",
            "phoenix",
            "apply update",
        ]

        for query in queries {
            XCTAssertEqual(
                optimizedResults(entries: commandEntries, query: query),
                referenceResults(entries: commandEntries, query: query),
                "Command corpus mismatch for query \(query)"
            )
            XCTAssertEqual(
                optimizedResults(entries: switcherEntries, query: query),
                referenceResults(entries: switcherEntries, query: query),
                "Switcher corpus mismatch for query \(query)"
            )
        }
    }

    func testRepeatedKeywordsKeepScoresAndHighlightsAcrossEditsAndScripts() {
        let titles = ["Finder", "Find", "Find in Editor", "Résumé", "資料検索", "👩‍💻 Logs", "a\r\nbc"]
        let entries = titles.enumerated().map { index, title in
            FixtureEntry(
                id: "item.\(index)",
                rank: index,
                title: title,
                searchableTexts: [title, "open", "folder", title, "/projects/demo"]
            )
        }
        for query in [
            "f", "fid", "findr", "findder", "fander", "fidner", "finer", "fxnd",
            "fie", "fied", "open find", "find open", "xyz", "résumé", "資料", "👩‍💻", "a\r\nbc",
        ] {
            XCTAssertEqual(
                optimizedResults(entries: entries, query: query),
                referenceResults(entries: entries, query: query),
                "Search mismatch for \(query)"
            )
        }
    }

    func testSearchCancellationReturnsNoResults() {
        let entries = makeCommandEntries(count: 512)
        let corpus = entries.map { entry in
            CommandPaletteSearchCorpusEntry(
                payload: entry.id,
                rank: entry.rank,
                title: entry.title,
                searchableTexts: entry.searchableTexts
            )
        }
        var cancellationChecks = 0

        let results = CommandPaletteSearchEngine.search(
            entries: corpus,
            query: "rename"
        ) { _, _ in
            0
        } shouldCancel: {
            cancellationChecks += 1
            return cancellationChecks >= 4
        }

        XCTAssertTrue(results.isEmpty)
        XCTAssertGreaterThanOrEqual(cancellationChecks, 4)
    }

    func testCommandPreviewSearchUsesFullCommandCorpus() {
        let entries = [
            FixtureEntry(
                id: "command.find",
                rank: 0,
                title: "Find...",
                searchableTexts: ["Find...", "Search", "find", "search"]
            ),
            FixtureEntry(
                id: "command.finder",
                rank: 1,
                title: "Open Current Directory in Finder",
                searchableTexts: ["Open Current Directory in Finder", "Terminal", "finder", "directory", "open"]
            ),
        ]
        let corpus = entries.map { entry in
            CommandPaletteSearchCorpusEntry(
                payload: entry.id,
                rank: entry.rank,
                title: entry.title,
                searchableTexts: entry.searchableTexts
            )
        }
        let corpusByID = Dictionary(uniqueKeysWithValues: corpus.map { ($0.payload, $0) })

        let previewCommandIDs = CommandPaletteView.commandPaletteCommandPreviewMatchCommandIDsForTests(
            searchCorpus: corpus,
            candidateCommandIDs: ["command.find"],
            searchCorpusByID: corpusByID,
            query: "finde",
            resultLimit: 48
        )

        XCTAssertEqual(previewCommandIDs.first, "command.finder")
    }

    func testSearchMatchesSingleOmittedCharacterInCommandWordPrefix() {
        let entries = makeFinderCommandEntries()

        XCTAssertEqual(
            optimizedResults(entries: entries, query: "findr").first?.id,
            "command.finder"
        )
    }

    func testSearchMatchesSingleInsertedCharacterInCommandWordPrefix() {
        let entries = makeFinderCommandEntries()

        XCTAssertEqual(
            optimizedResults(entries: entries, query: "findder").first?.id,
            "command.finder"
        )
    }

    func testSearchMatchesSingleSubstitutedCharacterInCommandWordPrefix() {
        let entries = makeFinderCommandEntries()

        XCTAssertEqual(
            optimizedResults(entries: entries, query: "fander").first?.id,
            "command.finder"
        )
    }

    func testSearchMatchesSingleTransposedCharacterInCommandWordPrefix() {
        let entries = makeFinderCommandEntries()

        XCTAssertEqual(
            optimizedResults(entries: entries, query: "fidner").first?.id,
            "command.finder"
        )
    }

    func testSearchRejectsMultipleEditsInCommandWordPrefix() {
        let entries = makeFinderCommandEntries()

        XCTAssertNotEqual(
            optimizedResults(entries: entries, query: "fadnr").first?.id,
            "command.finder"
        )
    }

    func testSearchPrefersTitleMatchOverKeywordOnlyMatchForCheckQuery() {
        let results = optimizedResults(entries: makeUpdateCommandEntries(), query: "check")

        XCTAssertEqual(
            results.prefix(2).map(\.id),
            ["command.checkForUpdates", "command.attemptUpdate"]
        )
    }

    func testResolvedSelectionIndexPrefersAnchoredCommand() {
        let resultIDs = ["command.0", "command.1", "command.2"]

        XCTAssertEqual(
            CommandPaletteView.commandPaletteResolvedSelectionIndex(
                preferredCommandID: "command.2",
                fallbackSelectedIndex: 0,
                resultIDs: resultIDs
            ),
            2
        )
        XCTAssertEqual(
            CommandPaletteView.commandPaletteResolvedSelectionIndex(
                preferredCommandID: "missing",
                fallbackSelectedIndex: 9,
                resultIDs: resultIDs
            ),
            2
        )
        XCTAssertEqual(
            CommandPaletteView.commandPaletteResolvedSelectionIndex(
                preferredCommandID: nil,
                fallbackSelectedIndex: 1,
                resultIDs: []
            ),
            0
        )
    }

    func testResolvedPendingActivationPreservesSubmitAndClickSemantics() {
        let resultIDs = ["command.0", "command.1", "command.2"]

        XCTAssertEqual(
            CommandPaletteView.commandPaletteResolvedPendingActivation(
                .selected(requestID: 41, fallbackSelectedIndex: 0, preferredCommandID: "command.2"),
                requestID: 41,
                resultIDs: resultIDs
            ),
            .selected(index: 2)
        )
        XCTAssertEqual(
            CommandPaletteView.commandPaletteResolvedPendingActivation(
                .command(requestID: 41, commandID: "command.1"),
                requestID: 41,
                resultIDs: resultIDs
            ),
            .command(commandID: "command.1")
        )
        XCTAssertNil(
            CommandPaletteView.commandPaletteResolvedPendingActivation(
                .command(requestID: 41, commandID: "missing"),
                requestID: 41,
                resultIDs: resultIDs
            )
        )
        XCTAssertNil(
            CommandPaletteView.commandPaletteResolvedPendingActivation(
                .selected(requestID: 40, fallbackSelectedIndex: 0, preferredCommandID: nil),
                requestID: 41,
                resultIDs: resultIDs
            )
        )
    }

    func testSelectionAnchorTracksVisiblePendingSelection() {
        let resultIDs = ["command.0", "command.1", "command.2"]
        let visibleAnchor = CommandPaletteView.commandPaletteSelectionAnchorCommandID(
            selectedIndex: 2,
            resultIDs: resultIDs
        )

        XCTAssertEqual(
            CommandPaletteView.commandPaletteResolvedPendingActivation(
                .selected(
                    requestID: 41,
                    fallbackSelectedIndex: 0,
                    preferredCommandID: visibleAnchor
                ),
                requestID: 41,
                resultIDs: resultIDs
            ),
            .selected(index: 2)
        )
    }

    func testPreviewCandidateCommandIDsAreBounded() {
        let resultIDs = (0..<500).map { "command.\($0)" }

        let previewCandidateIDs = CommandPaletteView.commandPalettePreviewCandidateCommandIDs(
            resultIDs: resultIDs,
            limit: 192
        )

        XCTAssertEqual(previewCandidateIDs.count, 192)
        XCTAssertEqual(previewCandidateIDs.first, "command.0")
        XCTAssertEqual(previewCandidateIDs.last, "command.191")
    }

    func testSynchronousSeedRunsOnlyWhenScopeChanges() {
        XCTAssertTrue(
            CommandPaletteView.commandPaletteShouldSynchronouslySeedResults(
                hasVisibleResultsForScope: false
            )
        )
        XCTAssertFalse(
            CommandPaletteView.commandPaletteShouldSynchronouslySeedResults(
                hasVisibleResultsForScope: true
            )
        )
    }

    func testEmptySwitcherRefinementRanksTheCompleteSmallCorpus() {
        let entries = makeFinderCommandEntries()
        XCTAssertTrue(optimizedResults(entries: entries, query: "fxn").isEmpty)
        XCTAssertTrue(CommandPaletteView.commandPaletteShouldResolveEmptyRefinement(
            resolvedQuery: "fxn", query: "fxnd", corpusCount: entries.count
        ))
        // Single-edit matching starts at four characters. A preview based on the
        // previous (empty) candidate list would miss this match.
        XCTAssertTrue(optimizedResults(entries: entries, query: "fxnd").contains { $0.id == "command.finder" })

        let limit = CommandPaletteView.commandPaletteVisiblePreviewCandidateLimit
        XCTAssertTrue(CommandPaletteView.commandPaletteShouldResolveEmptyRefinement(
            resolvedQuery: "zzzzzzzz", query: "zzzzzzzzz", corpusCount: limit
        ))
        XCTAssertFalse(CommandPaletteView.commandPaletteShouldResolveEmptyRefinement(
            resolvedQuery: "zzzzzzzz", query: "zzzzzzzzz", corpusCount: limit + 1
        ))
        XCTAssertFalse(CommandPaletteView.commandPaletteShouldResolveEmptyRefinement(
            resolvedQuery: "zzzzzzzz", query: "other", corpusCount: entries.count
        ))
    }

    func testPendingEmptyStateIsNotPreservedWhileSearchIsStillPending() {
        XCTAssertFalse(
            CommandPaletteView.commandPaletteShouldPreserveEmptyStateWhileSearchPending(
                isSearchPending: true,
                visibleResultsScopeMatches: true,
                resolvedSearchScopeMatches: true,
                resolvedSearchFingerprintMatches: true,
                resolvedResultsAreEmpty: true,
                currentMatchingQuery: "zzzzzzzzz",
                resolvedMatchingQuery: "zzzzzzzz"
            )
        )
    }

    func testPendingEmptyStateIsPreservedForSameResolvedNoMatchQuery() {
        XCTAssertTrue(
            CommandPaletteView.commandPaletteShouldPreserveEmptyStateWhileSearchPending(
                isSearchPending: true,
                visibleResultsScopeMatches: true,
                resolvedSearchScopeMatches: true,
                resolvedSearchFingerprintMatches: true,
                resolvedResultsAreEmpty: true,
                currentMatchingQuery: "zzzzzzzz",
                resolvedMatchingQuery: "zzzzzzzz"
            )
        )
    }

    func testPendingEmptyStateIsNotPreservedWhenQueryDoesNotRefineResolvedNoMatch() {
        XCTAssertFalse(
            CommandPaletteView.commandPaletteShouldPreserveEmptyStateWhileSearchPending(
                isSearchPending: true,
                visibleResultsScopeMatches: true,
                resolvedSearchScopeMatches: true,
                resolvedSearchFingerprintMatches: true,
                resolvedResultsAreEmpty: true,
                currentMatchingQuery: "zzzza",
                resolvedMatchingQuery: "zzzzb"
            )
        )
    }

    func testPendingEmptyStateIsNotPreservedWhenResolvedResultsMayBeStale() {
        XCTAssertFalse(
            CommandPaletteView.commandPaletteShouldPreserveEmptyStateWhileSearchPending(
                isSearchPending: true,
                visibleResultsScopeMatches: true,
                resolvedSearchScopeMatches: true,
                resolvedSearchFingerprintMatches: false,
                resolvedResultsAreEmpty: true,
                currentMatchingQuery: "zzzzzzzzz",
                resolvedMatchingQuery: "zzzzzzzz"
            )
        )
        XCTAssertFalse(
            CommandPaletteView.commandPaletteShouldPreserveEmptyStateWhileSearchPending(
                isSearchPending: true,
                visibleResultsScopeMatches: true,
                resolvedSearchScopeMatches: true,
                resolvedSearchFingerprintMatches: true,
                resolvedResultsAreEmpty: false,
                currentMatchingQuery: "zzzzzzzzz",
                resolvedMatchingQuery: "zzzzzzzz"
            )
        )
    }

    func testVisibleResultsResetWhenQueryChangesCommandPaletteScope() {
        XCTAssertTrue(
            CommandPaletteView.commandPaletteShouldResetVisibleResultsForQueryTransition(
                oldQuery: ">",
                newQuery: "",
                hasVisibleResults: true
            )
        )
        XCTAssertTrue(
            CommandPaletteView.commandPaletteShouldResetVisibleResultsForQueryTransition(
                oldQuery: "",
                newQuery: ">",
                hasVisibleResults: true
            )
        )
        XCTAssertFalse(
            CommandPaletteView.commandPaletteShouldResetVisibleResultsForQueryTransition(
                oldQuery: ">rename",
                newQuery: ">renam",
                hasVisibleResults: true
            )
        )
        XCTAssertFalse(
            CommandPaletteView.commandPaletteShouldResetVisibleResultsForQueryTransition(
                oldQuery: ">",
                newQuery: "",
                hasVisibleResults: false
            )
        )
    }

    func testRefreshInputsPreferObservedQueryOverStaleState() {
        let inputs = CommandPaletteView.commandPaletteRefreshInputsForTests(
            stateQuery: ">",
            observedQuery: "",
            searchAllSurfaces: true
        )

        XCTAssertEqual(inputs.scope, "switcher")
        XCTAssertEqual(inputs.matchingQuery, "")
        XCTAssertFalse(inputs.includesSurfaces)
    }

    func testRefreshInputsIncludeSurfacesOnlyForNonEmptySwitcherQuery() {
        let switcherInputs = CommandPaletteView.commandPaletteRefreshInputsForTests(
            stateQuery: "",
            observedQuery: "  feature/search  ",
            searchAllSurfaces: true
        )
        XCTAssertEqual(switcherInputs.scope, "switcher")
        XCTAssertEqual(switcherInputs.matchingQuery, "feature/search")
        XCTAssertTrue(switcherInputs.includesSurfaces)

        let commandInputs = CommandPaletteView.commandPaletteRefreshInputsForTests(
            stateQuery: "",
            observedQuery: ">feature/search",
            searchAllSurfaces: true
        )
        XCTAssertEqual(commandInputs.scope, "commands")
        XCTAssertEqual(commandInputs.matchingQuery, "feature/search")
        XCTAssertFalse(commandInputs.includesSurfaces)

        let workspaceOnlyInputs = CommandPaletteView.commandPaletteRefreshInputsForTests(
            stateQuery: "",
            observedQuery: "feature/search",
            searchAllSurfaces: false
        )
        XCTAssertEqual(workspaceOnlyInputs.scope, "switcher")
        XCTAssertEqual(workspaceOnlyInputs.matchingQuery, "feature/search")
        XCTAssertFalse(workspaceOnlyInputs.includesSurfaces)
    }

    func testCommandContextFingerprintTracksExactContextValues() {
        let base = CommandPaletteView.commandPaletteContextFingerprint(
            boolValues: [
                "workspace.hasPullRequests": true,
                "panel.hasUnread": false,
                "panel.isTerminal": true,
            ],
            stringValues: [
                "workspace.name": "Alpha",
                "panel.name": "Main",
            ]
        )
        let unreadChanged = CommandPaletteView.commandPaletteContextFingerprint(
            boolValues: [
                "workspace.hasPullRequests": true,
                "panel.hasUnread": true,
                "panel.isTerminal": true,
            ],
            stringValues: [
                "workspace.name": "Alpha",
                "panel.name": "Main",
            ]
        )
        let renamed = CommandPaletteView.commandPaletteContextFingerprint(
            boolValues: [
                "workspace.hasPullRequests": true,
                "panel.hasUnread": false,
                "panel.isTerminal": true,
            ],
            stringValues: [
                "workspace.name": "Alpha",
                "panel.name": "Logs",
            ]
        )

        XCTAssertNotEqual(base, unreadChanged)
        XCTAssertNotEqual(base, renamed)
    }

    func testSwitcherFingerprintTracksMetadataValuesAtSameCardinality() {
        let windowID = UUID()
        let workspaceID = UUID()
        let base = CommandPaletteView.commandPaletteSwitcherFingerprint(
            windowContexts: [
                CommandPaletteView.CommandPaletteSwitcherFingerprintContext(
                    windowId: windowID,
                    windowLabel: "Window 2",
                    selectedWorkspaceId: workspaceID,
                    workspaces: [
                        CommandPaletteView.CommandPaletteSwitcherFingerprintWorkspace(
                            id: workspaceID,
                            displayName: "Workspace Alpha",
                            metadata: CommandPaletteSwitcherSearchMetadata(
                                directories: ["/Users/example/dev/programa"],
                                branches: ["feature/search-speed"],
                                ports: [3000]
                            ),
                            surfaces: []
                        )
                    ]
                )
            ]
        )
        let changedMetadata = CommandPaletteView.commandPaletteSwitcherFingerprint(
            windowContexts: [
                CommandPaletteView.CommandPaletteSwitcherFingerprintContext(
                    windowId: windowID,
                    windowLabel: "Window 2",
                    selectedWorkspaceId: workspaceID,
                    workspaces: [
                        CommandPaletteView.CommandPaletteSwitcherFingerprintWorkspace(
                            id: workspaceID,
                            displayName: "Workspace Alpha",
                            metadata: CommandPaletteSwitcherSearchMetadata(
                                directories: ["/Users/example/dev/other"],
                                branches: ["feature/search-speed"],
                                ports: [4000]
                            ),
                            surfaces: []
                        )
                    ]
                )
            ]
        )
        let changedDisplayName = CommandPaletteView.commandPaletteSwitcherFingerprint(
            windowContexts: [
                CommandPaletteView.CommandPaletteSwitcherFingerprintContext(
                    windowId: windowID,
                    windowLabel: "Window 2",
                    selectedWorkspaceId: workspaceID,
                    workspaces: [
                        CommandPaletteView.CommandPaletteSwitcherFingerprintWorkspace(
                            id: workspaceID,
                            displayName: "Workspace Beta",
                            metadata: CommandPaletteSwitcherSearchMetadata(
                                directories: ["/Users/example/dev/programa"],
                                branches: ["feature/search-speed"],
                                ports: [3000]
                            ),
                            surfaces: []
                        )
                    ]
                )
            ]
        )

        XCTAssertNotEqual(base, changedMetadata)
        XCTAssertNotEqual(base, changedDisplayName)
    }

    func testSwitcherFingerprintTracksSurfaceValuesAtSameCardinality() {
        let windowID = UUID()
        let workspaceID = UUID()
        let surfaceID = UUID()

        let base = CommandPaletteView.commandPaletteSwitcherFingerprint(
            windowContexts: [
                CommandPaletteView.CommandPaletteSwitcherFingerprintContext(
                    windowId: windowID,
                    windowLabel: nil,
                    selectedWorkspaceId: workspaceID,
                    workspaces: [
                        CommandPaletteView.CommandPaletteSwitcherFingerprintWorkspace(
                            id: workspaceID,
                            displayName: "Workspace Alpha",
                            metadata: CommandPaletteSwitcherSearchMetadata(),
                            surfaces: [
                                CommandPaletteView.CommandPaletteSwitcherFingerprintSurface(
                                    id: surfaceID,
                                    displayName: "Terminal",
                                    kindLabel: "Terminal",
                                    metadata: CommandPaletteSwitcherSearchMetadata(
                                        directories: ["/tmp/search-alpha"],
                                        branches: ["feature/a"],
                                        ports: [3000]
                                    )
                                )
                            ]
                        )
                    ]
                )
            ]
        )
        let changedSurfaceMetadata = CommandPaletteView.commandPaletteSwitcherFingerprint(
            windowContexts: [
                CommandPaletteView.CommandPaletteSwitcherFingerprintContext(
                    windowId: windowID,
                    windowLabel: nil,
                    selectedWorkspaceId: workspaceID,
                    workspaces: [
                        CommandPaletteView.CommandPaletteSwitcherFingerprintWorkspace(
                            id: workspaceID,
                            displayName: "Workspace Alpha",
                            metadata: CommandPaletteSwitcherSearchMetadata(),
                            surfaces: [
                                CommandPaletteView.CommandPaletteSwitcherFingerprintSurface(
                                    id: surfaceID,
                                    displayName: "Terminal",
                                    kindLabel: "Terminal",
                                    metadata: CommandPaletteSwitcherSearchMetadata(
                                        directories: ["/tmp/search-beta"],
                                        branches: ["feature/a"],
                                        ports: [3000]
                                    )
                                )
                            ]
                        )
                    ]
                )
            ]
        )
        let changedSurfaceKind = CommandPaletteView.commandPaletteSwitcherFingerprint(
            windowContexts: [
                CommandPaletteView.CommandPaletteSwitcherFingerprintContext(
                    windowId: windowID,
                    windowLabel: nil,
                    selectedWorkspaceId: workspaceID,
                    workspaces: [
                        CommandPaletteView.CommandPaletteSwitcherFingerprintWorkspace(
                            id: workspaceID,
                            displayName: "Workspace Alpha",
                            metadata: CommandPaletteSwitcherSearchMetadata(),
                            surfaces: [
                                CommandPaletteView.CommandPaletteSwitcherFingerprintSurface(
                                    id: surfaceID,
                                    displayName: "Terminal",
                                    kindLabel: "Markdown",
                                    metadata: CommandPaletteSwitcherSearchMetadata(
                                        directories: ["/tmp/search-alpha"],
                                        branches: ["feature/a"],
                                        ports: [3000]
                                    )
                                )
                            ]
                        )
                    ]
                )
            ]
        )

        XCTAssertNotEqual(base, changedSurfaceMetadata)
        XCTAssertNotEqual(base, changedSurfaceKind)
    }
}
