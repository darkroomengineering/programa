import XCTest

#if canImport(Programa_DEV)
@testable import Programa_DEV
#elseif canImport(Programa)
@testable import Programa
#endif

/// The Settings window's search index, `settings.open` target resolution, and keyboard shortcut
/// conflict detection and filtering. All pure: no window, socket or UserDefaults writes.
final class SettingsNavigationTests: XCTestCase {
    private typealias Action = KeyboardShortcutSettings.Action

    // MARK: - Search

    private func ids(_ query: String, in entries: [SettingsSearchEntry] = SettingsSearchIndex.entries()) -> [String] {
        SettingsSearchIndex.search(query, in: entries).map(\.id)
    }

    func testSearchFindsRowByTitleWordsInAnyOrderAndCase() {
        XCTAssertEqual(ids("QUIT warn").first, SettingsItem.warnBeforeQuit.rawValue)
    }

    func testSearchFindsRowBySettingsFileKey() {
        XCTAssertEqual(ids("automation.socketControlMode").first, SettingsItem.socketControlMode.rawValue)
        XCTAssertTrue(ids("globalChat.emoji").contains(SettingsItem.globalChatIdentity.rawValue))
    }

    func testSearchFindsRowsWithoutSettingsFileKey() {
        XCTAssertTrue(ids("Desktop Notifications").contains(SettingsItem.desktopNotifications.rawValue))
        XCTAssertTrue(ids("Reset All Settings").contains(SettingsItem.resetAll.rawValue))
        XCTAssertTrue(ids("liquid glass").contains(SettingsItem.overlayGlass.rawValue))
    }

    func testSearchOpensDarkroomAppsFromPeerNamesAndAliases() {
        let anchor = SettingsItem.discoveredApps.rawValue
        XCTAssertEqual(anchor, "integrations.darkroomApps")
        XCTAssertEqual(ids("Integrations Apps").first, anchor)
        for query in ["Darkroom Apps", "Darkroom アプリ", "Browsee", "Mesinyer", "NoteTaker", "MCP", "Connections", "Connected Apps", "Manage Access", "Refresh apps", "Website", "Share agent status"] {
            XCTAssertTrue(ids(query).contains(anchor), query)
        }
        XCTAssertEqual(SettingsNavigationTarget(rawValue: anchor), .row(anchor: anchor, category: .integrations))
        for query in ["Install Integrations", "Advanced Setup", "Claude Code", "Codex", "OpenCode", "Browsee MCP"] {
            XCTAssertTrue(ids(query).contains(SettingsItem.installIntegrations.rawValue), query)
        }
    }

    func testIntegrationSearchKeepsMobileAndAppDestinationsDistinct() {
        let mobile = SettingsItem.iphoneConnection.rawValue
        for query in ["Mobile Access", "Mobile Companion", "iPhone Companion", "iPhone Connection", "Pair a phone"] {
            XCTAssertTrue(ids(query).contains(mobile), query)
            XCTAssertFalse(ids(query).contains(SettingsItem.discoveredApps.rawValue), query)
        }
        XCTAssertEqual(SettingsNavigationTarget(rawValue: mobile), .row(anchor: mobile, category: .integrations))
        XCTAssertEqual(ids("Task Access").first, SettingsItem.taskAccess.rawValue)
    }

    func testSessionLinkUsesTheCommonOpenActionAndNamesItsDestination() {
        let sessions = DarkroomPeer.SettingsAction.sessions
        XCTAssertEqual(sessions.title, DarkroomPeer.SettingsAction.open.title)
        XCTAssertTrue(sessions.accessibilityLabel(for: .notetaker).contains("NoteTaker"))
        XCTAssertNotEqual(sessions.accessibilityLabel(for: .notetaker),
                          DarkroomPeer.SettingsAction.open.accessibilityLabel(for: .notetaker))
        XCTAssertEqual(sessions.url?.absoluteString, "notetaker://sessions")
    }

    func testCompanionActionsOpenOnlyTheVerifiedAppsOwnDestinations() {
        let destinations: [(DarkroomPeer, String)] = [
            (.browsee, "browsee://settings/access"),
            (.mesinyer, "mesinyer://settings/ai-tools"),
            (.notetaker, "notetaker://settings/integrations"),
        ]
        for (peer, destination) in destinations {
            let path = "/fixtures/\(peer.title).app"
            let status = DarkroomPeer.Status(
                app: peer.rawValue, bundleID: peer.bundleID, present: true, verified: true,
                running: false, version: "1.2", path: path, state: peer == .notetaker ? .available : .disabled
            )
            XCTAssertEqual(peer.settingsActions(for: status).map(\.url?.absoluteString),
                           [peer == .notetaker ? "notetaker://sessions" : nil, destination])
            XCTAssertTrue(peer.settingsActions(for: nil).isEmpty)
            XCTAssertNil(peer.website(for: status))
            XCTAssertNil(peer.website(for: nil))
            XCTAssertTrue((peer == .browsee ? DarkroomPeer.mesinyer : .browsee).settingsActions(for: status).isEmpty)
            var oldVersion = status
            oldVersion.state = .incompatible
            XCTAssertEqual(peer.settingsActions(for: oldVersion), [.open])
            var absent = status
            absent.state = .notInstalled
            XCTAssertTrue(peer.settingsActions(for: absent).isEmpty)
            let incomplete: [(String?, String?)] = [(nil, "1.2"), ("", "1.2"), (path, nil), (path, "")]
            for (location, version) in incomplete {
                let partial = DarkroomPeer.Status(
                    app: peer.rawValue, bundleID: peer.bundleID, present: true, verified: true,
                    running: false, version: version, path: location, state: status.state
                )
                XCTAssertTrue(peer.settingsActions(for: partial).isEmpty)
                XCTAssertNil(peer.website(for: partial))
            }
            let untrusted = DarkroomPeer.Status(
                app: peer.rawValue, bundleID: peer.bundleID, present: true, verified: false,
                running: true, version: "1.2", path: path, state: .ready, access: .allowed
            )
            XCTAssertTrue(peer.settingsActions(for: untrusted).isEmpty)
            XCTAssertNil(peer.website(for: untrusted))
        }
    }

    func testCompanionLaunchRequiresTheDisplayedInstallationAndAction() {
        let peer = DarkroomPeer.notetaker
        let app = URL(fileURLWithPath: "/fixtures/NoteTaker.app")
        var displayed = DarkroomPeer.Status(
            app: peer.rawValue, bundleID: peer.bundleID, present: true, verified: true,
            running: false, version: "1.2", path: app.path, state: .available
        )
        func allows(
            _ action: DarkroomPeer.SettingsAction, url: URL, version: String = "1.2",
            advertised: Bool = true, hasHelper: Bool = true
        ) -> Bool {
            peer.allowsSettingsAction(
                action, displayed: displayed, verifiedURL: url, version: version,
                advertisesStatus: advertised, hasVerifiedHelper: hasHelper
            )
        }

        for action in [DarkroomPeer.SettingsAction.sessions, .settings(peer)] {
            XCTAssertTrue(allows(action, url: app))
            XCTAssertFalse(allows(action, url: URL(fileURLWithPath: "/second/NoteTaker.app")))
            XCTAssertFalse(allows(action, url: app, version: "1.3"))
            XCTAssertFalse(allows(action, url: app, advertised: false))
            XCTAssertFalse(allows(action, url: app, hasHelper: false))
        }
        XCTAssertFalse(allows(.settings(.browsee), url: app))
        displayed.state = .incompatible
        XCTAssertTrue(allows(.open, url: app, advertised: false, hasHelper: false))
        XCTAssertFalse(allows(.open, url: app, version: "1.3"))
        XCTAssertFalse(allows(.sessions, url: app))
    }

    private func missingPeer(
        _ peer: DarkroomPeer, app: String? = nil, bundleID: String? = nil,
        present: Bool = false, verified: Bool = false, running: Bool = false,
        version: String? = nil, path: String? = nil
    ) -> DarkroomPeer.Status {
        .init(app: app ?? peer.rawValue, bundleID: bundleID ?? peer.bundleID, present: present,
              verified: verified, running: running, version: version, path: path, state: .notInstalled)
    }

    func testCompanionWebsitesRequireUnambiguousAbsence() {
        let destinations: [(DarkroomPeer, String)] = [
            (.browsee, "https://browsee.app/"),
            (.mesinyer, "https://mesinyer.darkroom.engineering/"),
            (.notetaker, "https://notetaker.darkroom.engineering/"),
        ]
        for (peer, website) in destinations {
            XCTAssertEqual(peer.website(for: missingPeer(peer))?.absoluteString, website)
            XCTAssertNil(peer.website(for: missingPeer(peer, app: "other")))
            XCTAssertNil(peer.website(for: missingPeer(peer, bundleID: "other")))
            XCTAssertNil(peer.website(for: missingPeer(peer, present: true)))
            XCTAssertNil(peer.website(for: missingPeer(peer, verified: true)))
            XCTAssertNil(peer.website(for: missingPeer(peer, running: true)))
            XCTAssertNil(peer.website(for: missingPeer(peer, version: "1.0")))
            XCTAssertNil(peer.website(for: missingPeer(peer, path: "/fixtures/Example.app")))
            var unknown = missingPeer(peer)
            unknown.state = .unavailable
            XCTAssertNil(peer.website(for: unknown))
            var disabled = missingPeer(peer)
            disabled.access = .disabled
            XCTAssertNil(peer.website(for: disabled))
            var advertised = missingPeer(peer)
            advertised.capabilities = ["mcp.stdio"]
            XCTAssertNil(peer.website(for: advertised))
        }
    }

    @MainActor
    func testCompanionRefreshAnnouncesOnceAcrossAutomaticRestarts() throws {
        let previous = Dictionary(uniqueKeysWithValues: DarkroomPeer.allCases.map { ($0, missingPeer($0)) })
        var current = previous
        current[.browsee] = .init(app: "browsee", bundleID: DarkroomPeer.browsee.bundleID, present: true,
                                  verified: true, running: true, version: "1", path: "/fixtures/Browsee.app", state: .ready)
        var discovery = SettingsDarkroomApps.Discovery.loaded(previous)
        XCTAssertNil(discovery.confirmation)
        discovery.start(.manual)
        let manual = try XCTUnwrap(discovery.request)
        discovery.start(.automatic)
        let latest = try XCTUnwrap(discovery.request)
        XCTAssertNil(discovery.finish(current, for: manual))
        XCTAssertNil(discovery.finish([.mesinyer: missingPeer(.mesinyer)], for: latest))
        XCTAssertEqual(discovery.statuses.mapValues(\.state), previous.mapValues(\.state))
        XCTAssertEqual(discovery.request, latest)
        let completion = try XCTUnwrap(discovery.finish(current, for: latest))
        XCTAssertFalse(try XCTUnwrap(completion.announcement).isEmpty)
        XCTAssertEqual(discovery.confirmation, completion.announcement)
        XCTAssertNil(discovery.request)
        XCTAssertNil(discovery.finish(previous, for: latest))
        XCTAssertEqual(discovery.statuses.mapValues(\.state), current.mapValues(\.state))

        discovery.start(.automatic)
        XCTAssertNil(discovery.confirmation)
        let automatic = try XCTUnwrap(discovery.request)
        let quiet = try XCTUnwrap(discovery.finish(previous, for: automatic))
        XCTAssertNil(quiet.announcement)
        XCTAssertNil(discovery.confirmation)
        XCTAssertNil(discovery.request)
        XCTAssertEqual(discovery.statuses.mapValues(\.state), previous.mapValues(\.state))
    }

    func testCompanionStatusProbeLimitsArgumentsAndEnvironment() throws {
        let helper = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let home = URL.homeDirectory.path.replacingOccurrences(of: "'", with: "'\\''")
        let script = """
        #!/bin/bash -p
        [[ $# == 1 && $1 == --app-link-status && $HOME == '\(home)' && $PATH == /usr/bin:/bin ]] || exit 1
        names=$(compgen -e) || exit 1
        for name in $names; do
            case "$name" in HOME|PATH|PWD|OLDPWD|SHLVL|_) ;; *) exit 1 ;; esac
        done
        printf ok
        """
        try Data(script.utf8).write(to: helper, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: helper) }
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
        XCTAssertEqual(DarkroomPeer.runProbe(helper), Data("ok".utf8))
    }

    func testSearchFindsKeyboardShortcutActionsInTheShortcutsCategory() {
        let results = SettingsSearchIndex.search("split right", in: SettingsSearchIndex.entries())
        let entry = results.first { $0.id == SettingsItem.shortcutAnchor(for: .splitRight) }
        XCTAssertEqual(entry?.category, .shortcuts)
    }

    func testSearchIgnoresDiacriticsAndRanksTitleMatchesFirst() {
        let entries = [
            SettingsSearchEntry(id: "b", category: .general, title: "Other", detail: "Mentions the café", settingsKeys: [], keywords: []),
            SettingsSearchEntry(id: "a", category: .general, title: "Café Mode", detail: "", settingsKeys: [], keywords: []),
        ]
        XCTAssertEqual(ids("cafe", in: entries), ["a", "b"])
        XCTAssertEqual(ids("CAFÉ mode", in: entries), ["a"])
    }

    func testSearchMatchesJapaneseText() {
        let entries = [
            SettingsSearchEntry(id: "quit", category: .general, title: "終了前に警告", detail: "", settingsKeys: ["app.warnBeforeQuit"], keywords: []),
            SettingsSearchEntry(id: "other", category: .general, title: "メニューバーに表示", detail: "", settingsKeys: [], keywords: []),
        ]
        XCTAssertEqual(ids("終了", in: entries), ["quit"])
    }

    func testSearchFindsRowByLocalizedJapaneseTitle() throws {
        let jaBundle = try XCTUnwrap(
            Bundle.main.path(forResource: "ja", ofType: "lproj").flatMap(Bundle.init(path:)),
            "Expected the app to ship a Japanese localization"
        )
        let expected = jaBundle.localizedString(forKey: "settings.app.warnBeforeQuit", value: nil, table: nil)
        XCTAssertNotEqual(expected, "Warn Before Quit", "Expected a Japanese title in ja.lproj")
        // Whichever way Foundation resolves an explicit localization, the index must carry it.
        let japanese = Locale(identifier: "ja")
        let candidates = [
            (Bundle.main, japanese),
            (jaBundle, japanese),
            (jaBundle, Locale.current),
        ]
        let localized = candidates.lazy
            .map { SettingsSearchIndex.entries(bundle: $0.0, locale: $0.1) }
            .first { entries in entries.contains { $0.title == expected } }
        let entries = try XCTUnwrap(localized, "Expected the index to use Japanese titles")
        for query in ["アプリ", "Darkroom アプリ", "連携 アプリ"] {
            let results = SettingsSearchIndex.search(query, in: entries, bundle: jaBundle, locale: japanese)
            XCTAssertEqual(results.first?.id, SettingsItem.discoveredApps.rawValue, query)
        }
        XCTAssertEqual(
            SettingsSearchIndex.search(expected, in: entries, bundle: jaBundle, locale: japanese).first?.id,
            SettingsItem.warnBeforeQuit.rawValue
        )
    }

    func testIndexHasOneEntryPerRowAndShortcut() {
        let entries = SettingsSearchIndex.entries()
        XCTAssertEqual(Set(entries.map(\.id)).count, entries.count, "Entry ids must be unique")
        XCTAssertEqual(entries.count, SettingsItem.allCases.count + Action.allCases.count)
    }

    func testEmptyQueryMatchesNothing() {
        XCTAssertEqual(ids("   "), [])
    }

    // MARK: - settings.open targets

    func testTargetResolvesCategoryIds() {
        for category in SettingsCategory.allCases {
            XCTAssertEqual(SettingsNavigationTarget(rawValue: category.rawValue), .category(category))
        }
        XCTAssertEqual(SettingsNavigationTarget(rawValue: "agents")?.category, .agents)
    }

    func testTargetResolvesRowIdsToTheirCategory() {
        XCTAssertEqual(
            SettingsNavigationTarget(rawValue: "automation.socketControlMode"),
            .row(anchor: "automation.socketControlMode", category: .automation)
        )
        XCTAssertEqual(
            SettingsNavigationTarget(rawValue: "notifications.desktopNotifications"),
            .row(anchor: "notifications.desktopNotifications", category: .notifications)
        )
        XCTAssertEqual(
            SettingsNavigationTarget(rawValue: "app.autoResumeAgents")?.category,
            .agents
        )
        for item in SettingsItem.allCases {
            XCTAssertEqual(SettingsNavigationTarget(rawValue: item.rawValue)?.category, item.category, item.rawValue)
        }
    }

    func testTargetResolvesSecondSettingsFileKeyOfARowToThatRow() {
        XCTAssertEqual(
            SettingsNavigationTarget(rawValue: "globalChat.emoji"),
            .row(anchor: SettingsItem.globalChatIdentity.rawValue, category: .agents)
        )
    }

    func testTargetResolvesShortcutRows() {
        XCTAssertEqual(
            SettingsNavigationTarget(rawValue: "shortcuts.bindings.splitRight"),
            .row(anchor: "shortcuts.bindings.splitRight", category: .shortcuts)
        )
        XCTAssertNil(SettingsNavigationTarget(rawValue: "shortcuts.bindings.notAnAction"))
    }

    func testTargetKeepsAcceptingKeyboardShortcuts() {
        XCTAssertEqual(SettingsNavigationTarget(rawValue: "keyboardShortcuts"), .keyboardShortcuts)
        XCTAssertEqual(SettingsNavigationTarget.keyboardShortcuts.category, .shortcuts)
    }

    func testSettingsOpenEchoesTheLegacyShortcutsTargetWithTheCanonicalCategory() {
        let payload = TerminalController.settingsOpenPayload(
            requested: "keyboardShortcuts",
            resolved: SettingsNavigationTarget(rawValue: "keyboardShortcuts")
        )
        XCTAssertEqual(payload["target"] as? String, "keyboardShortcuts")
        XCTAssertEqual(payload["category"] as? String, "shortcuts")
        XCTAssertEqual(payload["opened"] as? Bool, true)
    }

    func testSettingsOpenEchoesTheCanonicalIdForOtherTargets() {
        let shortcuts = TerminalController.settingsOpenPayload(
            requested: "shortcuts",
            resolved: SettingsNavigationTarget(rawValue: "shortcuts")
        )
        XCTAssertEqual(shortcuts["target"] as? String, "shortcuts")
        let alias = TerminalController.settingsOpenPayload(
            requested: "globalChat.emoji",
            resolved: SettingsNavigationTarget(rawValue: "globalChat.emoji")
        )
        XCTAssertEqual(alias["target"] as? String, SettingsItem.globalChatIdentity.rawValue)
        XCTAssertEqual(alias["category"] as? String, "agents")
    }

    func testUnknownTargetIsRejected() {
        XCTAssertNil(SettingsNavigationTarget(rawValue: "bogus"))
        XCTAssertNil(SettingsNavigationTarget(rawValue: ""))
        XCTAssertNil(SettingsNavigationTarget(rawValue: "General"))
    }

    @MainActor
    func testSettingsOpenRejectsUnknownTargetWithInvalidParams() {
        let result = TerminalController.shared.v2SettingsOpen(params: ["target": "bogus", "activate": false])
        guard case .err(let code, _, _) = result else {
            return XCTFail("Expected an error for an unknown target, got \(result)")
        }
        XCTAssertEqual(code, "invalid_params")
    }

    // MARK: - Reveal

    private func scratchDefaults() throws -> UserDefaults {
        let suite = "SettingsNavigationTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return defaults
    }

    func testIntegrationsLinkTargetsAppsWithoutChangingSocketTargetsOrOtherRoutes() throws {
        func resolve(_ value: String) throws -> SettingsNavigationTarget? {
            AppReference.settingsNavigationTarget(from: try XCTUnwrap(URL(string: value)))
        }
        let anchor = SettingsItem.discoveredApps.rawValue
        let apps = SettingsNavigationTarget.row(anchor: anchor, category: .integrations)
        XCTAssertEqual(try resolve("programa://settings/integrations"), apps)
        XCTAssertEqual(try resolve("programa://settings/INTEGRATIONS"), apps)
        XCTAssertEqual(SettingsNavigationTarget(rawValue: "integrations"), .category(.integrations))
        XCTAssertEqual(SettingsNavigationTarget(rawValue: anchor), apps)
        XCTAssertEqual(try resolve("programa://settings/worktrees"), .category(.storage))
        XCTAssertEqual(try resolve("programa://settings/keyboard-shortcuts"), .keyboardShortcuts)
        XCTAssertEqual(try resolve("programa://settings/integrations.taskAccess")?.anchor, SettingsItem.taskAccess.rawValue)
        XCTAssertNil(try resolve("programa://settings/integrations/extra"))
        XCTAssertNil(try resolve("programa://settings/unknown"))
        XCTAssertNil(try resolve("programa://other/integrations"))
        XCTAssertNil(try resolve("https://settings/integrations"))
    }

    @MainActor
    func testRepeatedAppsLinksClearSearchAndKeepAccessChoices() throws {
        let defaults = try scratchDefaults()
        let mobile = Data(#"{"shareChat":true,"terminalControl":false}"#.utf8)
        defaults.set(mobile, forKey: "mobileChatCompanion.configuration")
        defaults.set(false, forKey: ScopedAgentStatusPublisher.preferenceKey)
        defaults.set(SocketControlMode.off.rawValue, forKey: SocketControlSettings.appStorageKey)
        let model = SettingsNavigationModel(defaults: defaults)
        let url = try XCTUnwrap(URL(string: "programa://settings/integrations"))
        let target = try XCTUnwrap(AppReference.settingsNavigationTarget(from: url))

        model.select(.appearance)
        model.setQuery("font")
        model.openFromLink(target)
        let first = try XCTUnwrap(model.state.reveal)
        XCTAssertEqual(model.state.category, .integrations)
        XCTAssertEqual(first.anchor, SettingsItem.discoveredApps.rawValue)
        XCTAssertEqual(model.state.query, "")

        model.setQuery("mobile")
        model.openFromLink(target)
        let second = try XCTUnwrap(model.state.reveal)
        XCTAssertEqual(second.anchor, first.anchor)
        XCTAssertNotEqual(second.id, first.id)
        XCTAssertEqual(model.state.query, "")
        model.finishReveal(first)
        XCTAssertEqual(model.state.reveal, second)
        XCTAssertEqual(defaults.data(forKey: "mobileChatCompanion.configuration"), mobile)
        XCTAssertEqual(defaults.object(forKey: ScopedAgentStatusPublisher.preferenceKey) as? Bool, false)
        XCTAssertEqual(defaults.string(forKey: SocketControlSettings.appStorageKey), SocketControlMode.off.rawValue)

        model.setQuery("Browsee")
        model.open(try XCTUnwrap(SettingsNavigationTarget(rawValue: SettingsItem.discoveredApps.rawValue)))
        XCTAssertEqual(model.state.query, "Browsee")
        model.open(.category(.integrations))
        XCTAssertNil(model.state.reveal)
        XCTAssertEqual(model.state.query, "Browsee")
        model.openFromLink(.category(.storage))
        XCTAssertEqual(model.state.query, "Browsee")
    }

    @MainActor
    func testRevealingAShortcutRowClearsAFilterThatWouldHideIt() throws {
        let model = SettingsNavigationModel(defaults: try scratchDefaults())
        model.setShortcutsFilter("zoom")
        model.open(try XCTUnwrap(SettingsNavigationTarget(rawValue: "shortcuts.bindings.splitRight")))
        XCTAssertEqual(model.state.category, .shortcuts)
        XCTAssertEqual(model.state.shortcutsFilter, "")
        XCTAssertEqual(model.state.reveal?.anchor, "shortcuts.bindings.splitRight")
    }

    @MainActor
    func testOpeningAShortcutsCategoryOrChordsRowKeepsTheFilter() throws {
        let model = SettingsNavigationModel(defaults: try scratchDefaults())
        model.setShortcutsFilter("zoom")
        model.open(.keyboardShortcuts)
        XCTAssertEqual(model.state.shortcutsFilter, "zoom")
        model.open(.row(anchor: SettingsItem.shortcutChords.rawValue, category: .shortcuts))
        XCTAssertEqual(model.state.shortcutsFilter, "zoom")
    }

    @MainActor
    func testSocketPasswordRevealLandsOnTheModeRowOutsidePasswordMode() throws {
        let defaults = try scratchDefaults()
        let model = SettingsNavigationModel(defaults: defaults)
        let target = try XCTUnwrap(SettingsNavigationTarget(rawValue: "automation.socketPassword"))
        XCTAssertEqual(target.category, .automation)

        defaults.set(SocketControlMode.off.rawValue, forKey: SocketControlSettings.appStorageKey)
        model.open(target)
        XCTAssertEqual(model.state.reveal?.anchor, SettingsItem.socketControlMode.rawValue)

        defaults.set(SocketControlMode.password.rawValue, forKey: SocketControlSettings.appStorageKey)
        model.open(target)
        XCTAssertEqual(model.state.reveal?.anchor, SettingsItem.socketPassword.rawValue)
    }

    // MARK: - Shortcut conflicts

    private func defaults(with overrides: [Action: StoredShortcut] = [:]) -> [Action: StoredShortcut] {
        var shortcuts = Dictionary(uniqueKeysWithValues: Action.allCases.map { ($0, $0.defaultShortcut) })
        shortcuts.merge(overrides) { _, new in new }
        return shortcuts
    }

    private func shortcut(_ key: String, command: Bool = false, shift: Bool = false, control: Bool = false) -> StoredShortcut {
        StoredShortcut(key: key, command: command, shift: shift, option: false, control: control)
    }

    func testDefaultShortcutsHaveNoConflicts() {
        XCTAssertEqual(KeyboardShortcutConflicts.find(in: defaults()), [:])
    }

    func testTwoActionsWithTheSameShortcutBothConflict() {
        let conflicts = KeyboardShortcutConflicts.find(in: defaults(with: [.splitDown: shortcut("d", command: true)]))
        XCTAssertEqual(conflicts[.splitRight], [.splitDown])
        XCTAssertEqual(conflicts[.splitDown], [.splitRight])
        XCTAssertEqual(conflicts.count, 2)
    }

    func testShortcutKeyCaseDoesNotHideAConflict() {
        let conflicts = KeyboardShortcutConflicts.find(in: defaults(with: [.splitDown: shortcut("D", command: true)]))
        XCTAssertEqual(conflicts[.splitRight], [.splitDown])
    }

    func testUnboundShortcutsNeverConflict() {
        let conflicts = KeyboardShortcutConflicts.find(in: defaults(with: [.splitRight: .unbound, .splitDown: .unbound]))
        XCTAssertEqual(conflicts, [:])
    }

    func testDigitShortcutConflictsWithNumberedAction() {
        let conflicts = KeyboardShortcutConflicts.find(in: defaults(with: [.openFolder: shortcut("5", command: true)]))
        XCTAssertEqual(conflicts[.openFolder], [.selectWorkspaceByNumber])
        XCTAssertEqual(conflicts[.selectWorkspaceByNumber], [.openFolder])
    }

    func testChordStartingWithAnotherShortcutConflicts() {
        let chord = StoredShortcut(key: "d", command: true, shift: false, option: false, control: false, chordKey: "x")
        let conflicts = KeyboardShortcutConflicts.find(in: defaults(with: [.openReview: chord]))
        XCTAssertEqual(conflicts[.openReview], [.splitRight])
    }

    func testChordsWithDifferentSecondStrokesDoNotConflict() {
        let first = StoredShortcut(key: "k", command: true, shift: false, option: false, control: false, chordKey: "t")
        let second = StoredShortcut(key: "k", command: true, shift: false, option: false, control: false, chordKey: "w")
        let conflicts = KeyboardShortcutConflicts.find(in: defaults(with: [.newSurface: first, .openReview: second]))
        XCTAssertNil(conflicts[.newSurface])
        XCTAssertNil(conflicts[.openReview])
    }

    // MARK: - Shortcut filter

    func testFilterMatchesActionNameAndShortcutText() {
        let splitRight = Action.splitRight.defaultShortcut
        XCTAssertTrue(ShortcutFilter.matches(.splitRight, shortcut: splitRight, query: "split"))
        XCTAssertTrue(ShortcutFilter.matches(.splitRight, shortcut: splitRight, query: "cmd+d"))
        XCTAssertTrue(ShortcutFilter.matches(.splitRight, shortcut: splitRight, query: "⌘D"))
        XCTAssertFalse(ShortcutFilter.matches(.splitRight, shortcut: splitRight, query: "cmd shift d"))
        XCTAssertTrue(ShortcutFilter.matches(.splitDown, shortcut: Action.splitDown.defaultShortcut, query: "cmd shift d"))
        XCTAssertFalse(ShortcutFilter.matches(.openReview, shortcut: .unbound, query: "cmd"))
    }

    func testFilterMatchesAnyDigitForANumberedAction() {
        let numbered = Action.selectWorkspaceByNumber
        let commandOne = shortcut("1", command: true)
        XCTAssertTrue(ShortcutFilter.matches(numbered, shortcut: commandOne, query: "cmd+5"))
        XCTAssertTrue(ShortcutFilter.matches(numbered, shortcut: commandOne, query: "⌘9"))
        XCTAssertFalse(ShortcutFilter.matches(numbered, shortcut: commandOne, query: "cmd+0"))
        XCTAssertFalse(ShortcutFilter.matches(numbered, shortcut: commandOne, query: "ctrl+5"))
        XCTAssertFalse(ShortcutFilter.matches(.splitRight, shortcut: commandOne, query: "cmd+5"))
    }

    func testFilterMatchesModifiersAndKeyWithinOneStrokeOfAChord() {
        let chord = StoredShortcut(
            first: ShortcutStroke(key: "k", command: true, shift: false, option: false, control: false),
            second: ShortcutStroke(key: "d", command: false, shift: false, option: false, control: true)
        )
        XCTAssertFalse(ShortcutFilter.matches(.openReview, shortcut: chord, query: "cmd+d"))
        XCTAssertTrue(ShortcutFilter.matches(.openReview, shortcut: chord, query: "ctrl+d"))
        XCTAssertTrue(ShortcutFilter.matches(.openReview, shortcut: chord, query: "cmd+k"))
        XCTAssertTrue(ShortcutFilter.matches(.openReview, shortcut: chord, query: "⌃"))
    }
}
