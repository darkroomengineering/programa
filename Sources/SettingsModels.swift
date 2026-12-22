import AppKit
import SwiftUI
import Darwin

enum WorkspacePresentationModeSettings {
    static let modeKey = "workspacePresentationMode"

    enum Mode: String {
        case standard
        case minimal
    }

    static let defaultMode: Mode = .minimal

    static func mode(for rawValue: String?) -> Mode {
        Mode(rawValue: rawValue ?? "") ?? defaultMode
    }

    static func mode(defaults: UserDefaults = .standard) -> Mode {
        mode(for: defaults.string(forKey: modeKey))
    }

    static func isMinimal(defaults: UserDefaults = .standard) -> Bool {
        mode(defaults: defaults) == .minimal
    }
}

enum AppearanceMode: String, CaseIterable, Identifiable {
    case system
    case light
    case dark
    case auto

    var id: String { rawValue }

    static var visibleCases: [AppearanceMode] {
        [.system, .light, .dark]
    }

    var displayName: String {
        switch self {
        case .system:
            return String(localized: "appearance.system", defaultValue: "System")
        case .light:
            return String(localized: "appearance.light", defaultValue: "Light")
        case .dark:
            return String(localized: "appearance.dark", defaultValue: "Dark")
        case .auto:
            return String(localized: "appearance.auto", defaultValue: "Auto")
        }
    }
}

enum AppearanceSettings {
    static let appearanceModeKey = "appearanceMode"
    static let defaultMode: AppearanceMode = .system

    static func mode(for rawValue: String?) -> AppearanceMode {
        guard let rawValue, let mode = AppearanceMode(rawValue: rawValue) else {
            return defaultMode
        }
        if mode == .auto {
            return .system
        }
        return mode
    }

    @discardableResult
    static func resolvedMode(defaults: UserDefaults = .standard) -> AppearanceMode {
        let stored = defaults.string(forKey: appearanceModeKey)
        let resolved = mode(for: stored)
        if stored != resolved.rawValue {
            defaults.set(resolved.rawValue, forKey: appearanceModeKey)
        }
        return resolved
    }
}

enum QuitWarningSettings {
    static let warnBeforeQuitKey = "warnBeforeQuitShortcut"
    static let defaultWarnBeforeQuit = true
    private static let flag = UserDefaultsFlag(key: warnBeforeQuitKey, defaultValue: defaultWarnBeforeQuit)

    static func isEnabled(defaults: UserDefaults = .standard) -> Bool {
        flag.isEnabled(defaults: defaults)
    }

    static func setEnabled(_ isEnabled: Bool, defaults: UserDefaults = .standard) {
        flag.setEnabled(isEnabled, defaults: defaults)
    }
}

enum LastPaneCloseWarningSettings {
    static let confirmCloseLastPaneKey = "confirmCloseLastPane"
    static let defaultConfirmCloseLastPane = true
    private static let flag = UserDefaultsFlag(key: confirmCloseLastPaneKey, defaultValue: defaultConfirmCloseLastPane)

    static func isEnabled(defaults: UserDefaults = .standard) -> Bool {
        flag.isEnabled(defaults: defaults)
    }

    static func setEnabled(_ isEnabled: Bool, defaults: UserDefaults = .standard) {
        flag.setEnabled(isEnabled, defaults: defaults)
    }
}

enum AgentAutoResumeSettings {
    static let autoResumeAgentsKey = "sessionAutoResumeAgents"
    static let defaultAutoResumeAgents = true
    private static let flag = UserDefaultsFlag(key: autoResumeAgentsKey, defaultValue: defaultAutoResumeAgents)

    static func isEnabled(defaults: UserDefaults = .standard) -> Bool {
        flag.isEnabled(defaults: defaults)
    }

    static func setEnabled(_ isEnabled: Bool, defaults: UserDefaults = .standard) {
        flag.setEnabled(isEnabled, defaults: defaults)
    }

    /// Whether resumed agents wait at launch until the session restore settles
    /// (`AgentResumeLaunchGate`) instead of starting as each pane is created.
    static let resumeAfterRestoreKey = "sessionResumeAgentsAfterRestore"
    static let defaultResumeAfterRestore = true
    private static let afterRestoreFlag = UserDefaultsFlag(key: resumeAfterRestoreKey, defaultValue: defaultResumeAfterRestore)

    static func isResumeAfterRestoreEnabled(defaults: UserDefaults = .standard) -> Bool {
        afterRestoreFlag.isEnabled(defaults: defaults)
    }
}

enum LeftoverProcessReaperSettings {
    static let reapLeftoverAgentProcessesKey = "agentReapLeftoverProcesses"
    static let defaultReapLeftoverAgentProcesses = true
    private static let flag = UserDefaultsFlag(key: reapLeftoverAgentProcessesKey, defaultValue: defaultReapLeftoverAgentProcesses)

    static func isEnabled(defaults: UserDefaults = .standard) -> Bool {
        flag.isEnabled(defaults: defaults)
    }
}

enum KeepAwakeSettings {
    static let keepAwakeKey = "agentKeepMacAwake"
    static let defaultKeepAwake = true
    private static let flag = UserDefaultsFlag(key: keepAwakeKey, defaultValue: defaultKeepAwake)

    static func isEnabled(defaults: UserDefaults = .standard) -> Bool {
        flag.isEnabled(defaults: defaults)
    }
}

enum FocusFollowsMouseSettings {
    static let focusFollowsMouseKey = "focusFollowsMouse"
    static let defaultFocusFollowsMouse = false
    private static let flag = UserDefaultsFlag(key: focusFollowsMouseKey, defaultValue: defaultFocusFollowsMouse)

    static func isEnabled(defaults: UserDefaults = .standard) -> Bool {
        flag.isEnabled(defaults: defaults)
    }

    static func setEnabled(_ isEnabled: Bool, defaults: UserDefaults = .standard) {
        flag.setEnabled(isEnabled, defaults: defaults)
    }
}

enum ScrollbackPersistenceSettings {
    static let persistScrollbackKey = "sessionPersistScrollback"
    static let defaultPersistScrollback = true
    private static let flag = UserDefaultsFlag(key: persistScrollbackKey, defaultValue: defaultPersistScrollback)
    static let failureKey = "sessionPersistScrollbackFailure"
    @MainActor private static var defaultsObserver: NSObjectProtocol?
    @MainActor private static var appliedPreference: Bool?

    static func isEnabled(defaults: UserDefaults = .standard) -> Bool {
        flag.isEnabled(defaults: defaults) && defaults.string(forKey: failureKey) == nil
    }

    @MainActor static func configureAtStartup() {
        setEnabled(flag.isEnabled(defaults: .standard))
        defaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                let requested = flag.isEnabled(defaults: .standard)
                if requested != appliedPreference { setEnabled(requested) }
            }
        }
    }

    @MainActor static func setEnabled(_ enabled: Bool) {
        appliedPreference = enabled
        // Publish the requested opt-out even if storage fails. The persistent
        // failure state prevents the UI from presenting that as a guarantee.
        UserDefaults.standard.set(enabled, forKey: persistScrollbackKey)
        do {
            try SessionWALStore.shared.transitionPersistence(enabled: enabled)
            UserDefaults.standard.removeObject(forKey: failureKey)
        } catch {
            UserDefaults.standard.set("storage", forKey: failureKey)
        }
    }

    @MainActor static func retry() {
        setEnabled(flag.isEnabled(defaults: .standard))
    }
}

enum CommandPaletteSwitcherSearchSettings {
    static let searchAllSurfacesKey = "commandPalette.switcherSearchAllSurfaces"
    static let defaultSearchAllSurfaces = false
    private static let flag = UserDefaultsFlag(key: searchAllSurfacesKey, defaultValue: defaultSearchAllSurfaces)

}

/// `app.reviewPanel`: who may open a Review panel. A person's own action (pane header button,
/// sidebar nudge, command palette, shortcut) opens one under `onDemand` and `agentsToo`;
/// `review.open`, route actions and the phone open one only under `agentsToo`.
enum ReviewPanelSettings {
    enum Opens: String, CaseIterable {
        case onDemand
        case never
        case agentsToo

        var displayName: String {
            switch self {
            case .onDemand: String(localized: "settings.app.reviewPanel.onDemand", defaultValue: "On Demand")
            case .never: String(localized: "settings.app.reviewPanel.never", defaultValue: "Never")
            case .agentsToo: String(localized: "settings.app.reviewPanel.agentsToo", defaultValue: "When Agents Ask Too")
            }
        }

        /// Pane header button, sidebar nudge, command palette entry and shortcut.
        var allowsUserOpen: Bool { self != .never }
        /// `review.open` and route `review` actions, and whether a phone's diff comment opens the panel.
        var allowsAgentOpen: Bool { self == .agentsToo }
    }

    static let key = "reviewPanel"
    static let defaultOpens = Opens.onDemand

    static func current(defaults: UserDefaults = .standard) -> Opens {
        defaults.string(forKey: key).flatMap(Opens.init(rawValue:)) ?? defaultOpens
    }
}

enum ClaudeCodeIntegrationSettings {
    static let hooksEnabledKey = "claudeCodeHooksEnabled"
    static let defaultHooksEnabled = true
    private static let hooksFlag = UserDefaultsFlag(key: hooksEnabledKey, defaultValue: defaultHooksEnabled)

    static func hooksEnabled(defaults: UserDefaults = .standard) -> Bool {
        hooksFlag.isEnabled(defaults: defaults)
    }

    /// `automation.claudeTeamsByDefault`: plain `claude` in a Programa terminal starts with agent
    /// teams on. Read at terminal spawn, so a change applies to new terminals.
    static let teamsByDefaultKey = "claudeCodeTeamsByDefault"
    static let defaultTeamsByDefault = true
    private static let teamsFlag = UserDefaultsFlag(key: teamsByDefaultKey, defaultValue: defaultTeamsByDefault)

    static func teamsByDefault(defaults: UserDefaults = .standard) -> Bool {
        teamsFlag.isEnabled(defaults: defaults)
    }
}

/// Screen-manifest agent detection (docs/plans/screen-manifest-detection.md): pattern-matches
/// the terminal buffer against per-agent manifests to infer `working`/`blocked`/`idle` for
/// agents with no installed lifecycle hooks (Gemini CLI, Copilot CLI, etc.). Defaults on;
/// hooks-managed surfaces (Claude Code, Codex, OpenCode with hooks installed) are never affected
/// -- hooks always win (see `Workspace.updatePanelAgentState`).
enum AgentScreenDetectionSettings {
    static let enabledKey = "agentScreenDetectionEnabled"
    static let defaultEnabled = true
    private static let flag = UserDefaultsFlag(key: enabledKey, defaultValue: defaultEnabled)

    static func enabled(defaults: UserDefaults = .standard) -> Bool {
        flag.isEnabled(defaults: defaults)
    }
}

/// `app.openFilesInPanels`: cmd-click on a terminal path and links in Markdown panels open
/// Markdown, image and 3D model files in a Programa panel (`PanelFileRouter`). Off hands them to
/// the system default app, except Markdown links to Markdown files, which always open in a panel.
enum FilePanelRoutingSettings {
    static let key = "openFilesInProgramaPanels"
    static let defaultEnabled = true
    private static let flag = UserDefaultsFlag(key: key, defaultValue: defaultEnabled)

    static func isEnabled(defaults: UserDefaults = .standard) -> Bool {
        flag.isEnabled(defaults: defaults)
    }
}

enum WelcomeSettings {
    static let shownKey = "programaWelcomeShown"
}

enum PreferredEditorSettings {
    /// Open a file path from terminal content with the system default application.
    static func open(_ url: URL) {
#if DEBUG
        if ProgramaUITestCapture.appendLineIfConfigured(
            envKey: "PROGRAMA_UI_TEST_CAPTURE_OPEN_PATH",
            line: url.path
        ) {
            return
        }
#endif

        openWithSystem(url)
    }

    /// System open for a path from terminal content. An executable or app bundle would
    /// launch rather than open for editing, so it goes through the external-open prompt.
    private static func openWithSystem(_ url: URL) {
        if ExternalOpenPolicy.targetIsExecutable(url) {
            _ = ExternalOpenPolicy.confirmAndOpen(url)
        } else {
            NSWorkspace.shared.open(url)
        }
    }
}
