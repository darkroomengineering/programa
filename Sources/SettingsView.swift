import AppKit
import SwiftUI
import Darwin
import Bonsplit

/// Content-area sizes (below the toolbar). Height tracks the selected tab's content.
enum SettingsWindowMetrics {
    static let contentWidth: CGFloat = 640
    static let minContentWidth: CGFloat = 520
    static let maxContentWidth: CGFloat = 1_100
    /// Low enough that a one-row tab fits snugly instead of padding out dead space.
    static let minContentHeight: CGFloat = 180
    /// Long tabs scroll rather than growing the window off the desk.
    static let maxContentHeight: CGFloat = 760
    /// Opening straight onto an over-long tab (a deep link to Shortcuts) never
    /// triggers a fit, so the window has to start at a height that already reads well.
    static let defaultContentHeight: CGFloat = 520

    /// From macOS 26 the content runs under the toolbar, which then shares the content
    /// background and blurs rows scrolled beneath it. Earlier releases keep the opaque titlebar.
    static var contentScrollsUnderToolbar: Bool {
        if #available(macOS 26.0, *) {
            return true
        }
        return false
    }
}

struct SettingsView: View {
    private let contentTopPadding: CGFloat = 12
    private let contentBottomPadding: CGFloat = 20
    private let contentHorizontalInset: CGFloat = 20

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject var tabToolbar: SettingsTabToolbarController
    @State private var measuredContentHeight: CGFloat = 0
    private let pickerColumnWidth: CGFloat = 196
    private let notificationSoundControlWidth: CGFloat = 280
    private let shortcutChordsDocsURL = URL(string: "https://github.com/darkroomengineering/programa/tree/main/docs")!

    @AppStorage(AppearanceSettings.appearanceModeKey) private var appearanceMode = AppearanceSettings.defaultMode.rawValue
    @AppStorage(WorkspacePresentationModeSettings.modeKey)
    private var workspacePresentationMode = WorkspacePresentationModeSettings.defaultMode.rawValue
    @AppStorage(SocketControlSettings.appStorageKey) private var socketControlMode = SocketControlSettings.defaultMode.rawValue
    @AppStorage(ClaudeCodeIntegrationSettings.hooksEnabledKey)
    private var claudeCodeHooksEnabled = ClaudeCodeIntegrationSettings.defaultHooksEnabled
    @AppStorage(ClaudeCodeIntegrationSettings.teamsByDefaultKey)
    private var claudeTeamsByDefault = ClaudeCodeIntegrationSettings.defaultTeamsByDefault
    @AppStorage(AgentScreenDetectionSettings.enabledKey)
    private var agentScreenDetectionEnabled = AgentScreenDetectionSettings.defaultEnabled
    @AppStorage(GlobalChatPersona.settingsKey) private var globalChatPersona: GlobalChatPersona = .defaultValue
    @AppStorage(GlobalChatIdentity.nameKey) private var globalChatName = GlobalChatIdentity.defaultName
    @AppStorage(GlobalChatIdentity.emojiKey) private var globalChatEmoji = GlobalChatIdentity.defaultEmoji
    @AppStorage(DraftGuardSettings.enabledKey)
    private var holdAgentTextWhileTyping = DraftGuardSettings.defaultEnabled
    @AppStorage(GlobalChatAutopilot.enabledKey) private var globalChatAutoApprove = GlobalChatAutopilot.defaultEnabled
    @AppStorage(ApprovalGuardSettings.enabledKey)
    private var protectApprovalPrompts = ApprovalGuardSettings.defaultEnabled
    @AppStorage(NotificationSoundSettings.key) private var notificationSound = NotificationSoundSettings.defaultValue
    @AppStorage(ProviderUsageWarningSettings.enabledKey) private var usageWarningEnabled = ProviderUsageWarningSettings.defaultEnabled
    @AppStorage(MenuBarExtraSettings.showInMenuBarKey) private var showMenuBarExtra = MenuBarExtraSettings.defaultShowInMenuBar
    @AppStorage(QuitWarningSettings.warnBeforeQuitKey) private var warnBeforeQuitShortcut = QuitWarningSettings.defaultWarnBeforeQuit
    @AppStorage(LastPaneCloseWarningSettings.confirmCloseLastPaneKey)
    private var confirmCloseLastPane = LastPaneCloseWarningSettings.defaultConfirmCloseLastPane
    @AppStorage(ScrollbackPersistenceSettings.persistScrollbackKey) private var sessionPersistScrollback = ScrollbackPersistenceSettings.defaultPersistScrollback
    @AppStorage(ScrollbackPersistenceSettings.failureKey) private var scrollbackPersistenceFailure: String?
    @AppStorage(AgentAutoResumeSettings.autoResumeAgentsKey) private var sessionAutoResumeAgents = AgentAutoResumeSettings.defaultAutoResumeAgents
    @AppStorage(LeftoverProcessReaperSettings.reapLeftoverAgentProcessesKey)
    private var reapLeftoverAgentProcesses = LeftoverProcessReaperSettings.defaultReapLeftoverAgentProcesses
    @AppStorage(CommandPaletteSwitcherSearchSettings.searchAllSurfacesKey)
    private var commandPaletteSearchAllSurfaces = CommandPaletteSwitcherSearchSettings.defaultSearchAllSurfaces
    @AppStorage(ShortcutHintDebugSettings.alwaysShowHintsKey)
    private var alwaysShowShortcutHints = ShortcutHintDebugSettings.defaultAlwaysShowHints
    @AppStorage(ReviewDiffRendererSettings.rendererKey)
    private var reviewDiffRenderer = ReviewDiffRendererSettings.defaultRenderer.rawValue
    @AppStorage(WorkspacePlacementSettings.placementKey) private var newWorkspacePlacement = WorkspacePlacementSettings.defaultPlacement.rawValue
    @AppStorage(SidebarActiveTabIndicatorSettings.styleKey)
    private var sidebarActiveTabIndicatorStyle = SidebarActiveTabIndicatorSettings.defaultStyle.rawValue
    @AppStorage("sidebarSelectionColorHex") private var sidebarSelectionColorHex: String?
    @AppStorage("sidebarNotificationBadgeColorHex") private var sidebarNotificationBadgeColorHex: String?
    @AppStorage("sidebarTintHex") private var sidebarTintHex = SidebarTintDefaults.hex
    @AppStorage("sidebarTintHexLight") private var sidebarTintHexLight: String?
    @AppStorage("sidebarTintHexDark") private var sidebarTintHexDark: String?
    @AppStorage("sidebarTintOpacity") private var sidebarTintOpacity = SidebarTintDefaults.opacity
    @AppStorage("sidebarMatchTerminalBackground") private var sidebarMatchTerminalBackground = false
    @AppStorage("sidebarShowClaudeQuota") private var showClaudeQuota = true

    @ObservedObject private var notificationStore = TerminalNotificationStore.shared
    @StateObject private var keyboardShortcutSettingsObserver = KeyboardShortcutSettingsObserver.shared
    @StateObject private var terminalThemeSettings = TerminalThemeSettingsModel()
    @StateObject private var settingsFileStatus = SettingsFileStatusModel()
    @FocusState private var trustedDirectoriesEditorFocused: Bool
    @State private var shortcutResetToken = UUID()
    @State private var showOpenAccessConfirmation = false
    @State private var pendingOpenAccessMode: SocketControlMode?
    @State private var socketPasswordDraft = ""
    @State private var socketPasswordStatusMessage: String?
    @State private var socketPasswordStatusIsError = false
    @State private var trustedDirectoriesDraft: String = ProgramaDirectoryTrust.shared.allTrustedPaths.joined(separator: "\n")

    private var selectedTab: SettingsTab {
        get { tabToolbar.selectedTab }
        nonmutating set { tabToolbar.selectedTab = newValue }
    }

    private var selectedWorkspacePlacement: NewWorkspacePlacement {
        NewWorkspacePlacement(rawValue: newWorkspacePlacement) ?? WorkspacePlacementSettings.defaultPlacement
    }

    private var selectedReviewDiffRenderer: ReviewDiffRendererSettings.Renderer {
        ReviewDiffRendererSettings.Renderer(rawValue: reviewDiffRenderer) ?? ReviewDiffRendererSettings.defaultRenderer
    }

    private var minimalModeEnabled: Bool {
        WorkspacePresentationModeSettings.mode(for: workspacePresentationMode) == .minimal
    }

    private var minimalModeSubtitle: String {
        if minimalModeEnabled {
            return String(
                localized: "settings.app.minimalMode.subtitleOn",
                defaultValue: "Hide the workspace title bar so pane tab bars sit at the top of the window."
            )
        }
        return String(
            localized: "settings.app.minimalMode.subtitleOff",
            defaultValue: "Use the standard workspace title bar and controls."
        )
    }

    private var selectedSocketControlMode: SocketControlMode {
        SocketControlSettings.migrateMode(socketControlMode)
    }

    private var socketModeSelection: Binding<String> {
        Binding(
            get: { socketControlMode },
            set: { newValue in
                let normalized = SocketControlSettings.migrateMode(newValue)
                if normalized == .allowAll && selectedSocketControlMode != .allowAll {
                    pendingOpenAccessMode = normalized
                    showOpenAccessConfirmation = true
                    return
                }
                socketControlMode = normalized.rawValue
                if normalized != .password {
                    socketPasswordStatusMessage = nil
                    socketPasswordStatusIsError = false
                }
            }
        )
    }

    private var minimalModeBinding: Binding<Bool> {
        Binding(
            get: { minimalModeEnabled },
            set: { newValue in
                workspacePresentationMode = newValue
                    ? WorkspacePresentationModeSettings.Mode.minimal.rawValue
                    : WorkspacePresentationModeSettings.Mode.standard.rawValue
                SettingsWindowController.shared.preserveFocusAfterPreferenceMutation()
            }
        )
    }

    private var hasSocketPasswordConfigured: Bool {
        SocketControlPasswordStore.hasConfiguredPassword()
    }

    /// Commits the textarea when it loses focus or Settings closes, never per keystroke: each
    /// save replaces the trusted set, and a half-typed path must not stand in for a real one.
    /// `replaceAll` keeps the per-config digests of roots that stay.
    private func saveTrustedDirectories() {
        guard !settingsFileStatus.trustedDirectoriesManaged else { return }
        let paths = trustedDirectoriesDraft
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        ProgramaDirectoryTrust.shared.replaceAll(with: paths)
    }

    /// Re-reads the trusted set into the textarea, unless the user is mid-edit in it, so trust
    /// granted from the run dialog (or settings.json) is not overwritten by a stale draft.
    private func reseedTrustedDirectoriesDraft() {
        guard !trustedDirectoriesEditorFocused else { return }
        trustedDirectoriesDraft = ProgramaDirectoryTrust.shared.allTrustedPaths.joined(separator: "\n")
    }

    private var canPreviewNotificationSound: Bool {
        notificationSound != "none"
    }

    private var notificationPermissionStatusText: String {
        notificationStore.authorizationState.statusLabel
    }

    private var notificationPermissionStatusColor: Color {
        notificationStore.authorizationState.statusColor
    }

    private var notificationPermissionSubtitle: String {
        notificationStore.authorizationState.permissionSubtitle
    }

    private var notificationPermissionActionTitle: String {
        notificationStore.authorizationState.permissionActionTitle
    }

    private func previewNotificationSound() {
        NotificationSoundSettings.previewSound(value: notificationSound)
    }

    private func handleNotificationPermissionAction() {
        let state = notificationStore.authorizationState.statusLabel
#if DEBUG
        dlog("notification.ui enableTapped state=\(state)")
#endif
        notificationStore.performPermissionAction()
    }

    private func saveSocketPassword() {
        let trimmed = socketPasswordDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            socketPasswordStatusMessage = String(localized: "settings.automation.socketPassword.enterFirst", defaultValue: "Enter a password first.")
            socketPasswordStatusIsError = true
            return
        }

        do {
            try SocketControlPasswordStore.savePassword(trimmed)
            socketPasswordDraft = ""
            socketPasswordStatusMessage = String(localized: "settings.automation.socketPassword.saved", defaultValue: "Password saved.")
            socketPasswordStatusIsError = false
        } catch {
            socketPasswordStatusMessage = String(localized: "settings.automation.socketPassword.saveFailed", defaultValue: "Failed to save password (\(error.localizedDescription)).")
            socketPasswordStatusIsError = true
        }
    }

    private func clearSocketPassword() {
        do {
            try SocketControlPasswordStore.clearPassword()
            socketPasswordDraft = ""
            socketPasswordStatusMessage = String(localized: "settings.automation.socketPassword.cleared", defaultValue: "Password cleared.")
            socketPasswordStatusIsError = false
        } catch {
            socketPasswordStatusMessage = String(localized: "settings.automation.socketPassword.clearFailed", defaultValue: "Failed to clear password (\(error.localizedDescription)).")
            socketPasswordStatusIsError = true
        }
    }

    var body: some View {
        let _ = keyboardShortcutSettingsObserver.revision
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if let parseError = settingsFileStatus.parseError {
                        SettingsCard {
                            SettingsCardNote(String(
                                format: String(
                                    localized: "conf.settingsFile.parseError",
                                    defaultValue: "settings.json could not be read, so the last valid settings stay in effect. %@"
                                ),
                                parseError
                            ))
                            .accessibilityIdentifier("SettingsFileParseErrorBanner")
                        }
                    }
                    switch selectedTab {
                    case .general:
                        settingsFileSection
                        appSection
                        notificationsSection
                        ExternalAppAllowlistSettingsSection(
                            isManagedBySettingsFile: settingsFileStatus.isManaged(.externalAppOpenAllowlist)
                        )
                        StorageSettingsSection(isManaged: settingsFileStatus.isManaged)
                        resetSection
                    case .appearance:
                        appearanceSection
                        terminalAppearanceSection
                        sidebarSection
                    case .automation:
                        socketControlSection
                        agentsSection
                        customCommandsSection
                    case .integrations:
                        MobileChatCompanionSettings()
                        integrationInstallersSection
                    case .shortcuts:
                        keyboardShortcutsSection
                    }
                }
                .padding(.horizontal, contentHorizontalInset)
                .padding(.top, contentTopPadding)
                .padding(.bottom, contentBottomPadding)
                .background(
                    GeometryReader { proxy in
                        Color.clear.preference(
                            key: SettingsContentHeightPreferenceKey.self,
                            value: proxy.size.height
                        )
                    }
                )
                .background(OverlayScrollers(target: .enclosingScrollView))
            }
            .onPreferenceChange(SettingsContentHeightPreferenceKey.self) { value in
                measuredContentHeight = value
            }
        .background(Color(nsColor: .windowBackgroundColor).ignoresSafeArea())
        .background(
            SettingsWindowHeightFitter(contentHeight: measuredContentHeight)
                .frame(width: 0, height: 0)
        )
        .toggleStyle(.switch)
        .onAppear {
            notificationStore.refreshAuthorizationStatus()
        }
        .onReceive(NotificationCenter.default.publisher(for: SettingsNavigationRequest.notificationName)) { notification in
            guard let target = SettingsNavigationRequest.target(from: notification) else { return }
            // Select the owning tab first. The anchor only exists while its tab is
            // the selected one, so scrolling in the same pass would find nothing.
            selectedTab = SettingsTab.owning(target)
            DispatchQueue.main.async {
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                    proxy.scrollTo(target, anchor: .top)
                }
            }
        }
        .confirmationDialog(
            String(localized: "settings.automation.openAccess.dialog.title", defaultValue: "Enable full open access?"),
            isPresented: $showOpenAccessConfirmation,
            titleVisibility: .visible
        ) {
            Button(String(localized: "settings.automation.openAccess.dialog.confirm", defaultValue: "Enable Full Open Access"), role: .destructive) {
                socketControlMode = (pendingOpenAccessMode ?? .allowAll).rawValue
                pendingOpenAccessMode = nil
            }
            Button(String(localized: "settings.automation.openAccess.dialog.cancel", defaultValue: "Cancel"), role: .cancel) {
                pendingOpenAccessMode = nil
            }
        } message: {
            Text(String(localized: "settings.automation.openAccess.dialog.message", defaultValue: "This disables ancestry and password checks and opens the socket to all local users. Only enable when you understand the risk."))
        }
        }
    }

    @ViewBuilder
    private var settingsFileSection: some View {
        SettingsCard {
            SettingsCardRow(
                String(localized: "settings.app.settingsFile.title", defaultValue: "Settings File"),
                subtitle: KeyboardShortcutSettings.settingsFileStore.settingsFileDisplayPath()
            ) {
                Button(String(localized: "settings.app.settingsFile.open", defaultValue: "Open")) {
                    openProgramaSettingsFileInTextEdit()
                }
                .accessibilityLabel(
                    String(localized: "settings.app.settingsFile.openButton", defaultValue: "Open settings.json")
                )
                .accessibilityIdentifier("SettingsFileOpenButton")
            }
        }
    }

    @ViewBuilder
    private var appSection: some View {
        SettingsSectionHeader(title: String(localized: "settings.section.app", defaultValue: "App"))
        SettingsCard {
            SettingsPickerRow(
                String(localized: "settings.app.newWorkspacePlacement", defaultValue: "New Workspace Placement"),
                subtitle: selectedWorkspacePlacement.description,
                controlWidth: pickerColumnWidth,
                selection: $newWorkspacePlacement
            ) {
                ForEach(NewWorkspacePlacement.allCases) { placement in
                    Text(placement.displayName).tag(placement.rawValue)
                }
            }
            .managedBySettingsFile(settingsFileStatus.isManaged(.newWorkspacePlacement))

            SettingsCardDivider()

            SettingsCardRow(
                String(localized: "settings.app.showInMenuBar", defaultValue: "Show in Menu Bar"),
                subtitle: String(localized: "settings.app.showInMenuBar.subtitle", defaultValue: "Keep Programa in the menu bar for unread notifications and quick actions.")
            ) {
                Toggle("", isOn: $showMenuBarExtra)
                    .labelsHidden()
                    .controlSize(.small)
                    .accessibilityLabel(
                        String(localized: "settings.app.showInMenuBar", defaultValue: "Show in Menu Bar")
                    )
            }
            .managedBySettingsFile(settingsFileStatus.isManaged(.showInMenuBar))

            SettingsCardDivider()

            SettingsCardRow(
                String(localized: "settings.app.warnBeforeQuit", defaultValue: "Warn Before Quit"),
                subtitle: warnBeforeQuitShortcut
                    ? String(localized: "settings.app.warnBeforeQuit.subtitleOn", defaultValue: "Show a confirmation before quitting with Cmd+Q.")
                    : String(localized: "settings.app.warnBeforeQuit.subtitleOff", defaultValue: "Cmd+Q quits immediately without confirmation.")
            ) {
                Toggle("", isOn: $warnBeforeQuitShortcut)
                    .labelsHidden()
                    .controlSize(.small)
            }
            .managedBySettingsFile(settingsFileStatus.isManaged(.warnBeforeQuit))

            SettingsCardDivider()

            SettingsCardRow(
                String(localized: "settings.app.confirmCloseLastPane", defaultValue: "Confirm Closing Last Tab"),
                subtitle: confirmCloseLastPane
                    ? String(
                        localized: "settings.app.confirmCloseLastPane.subtitleOn",
                        defaultValue: "Ask before closing the last tab closes its workspace or window."
                    )
                    : String(
                        localized: "settings.app.confirmCloseLastPane.subtitleOff",
                        defaultValue: "Closing the last tab closes its workspace without asking, unless something is running."
                    )
            ) {
                Toggle("", isOn: $confirmCloseLastPane)
                    .labelsHidden()
                    .controlSize(.small)
            }
            .managedBySettingsFile(settingsFileStatus.isManaged(.confirmCloseLastPane))

            SettingsCardDivider()

            SettingsCardRow(
                String(localized: "settings.app.persistScrollback", defaultValue: "Save Scrollback on Quit"),
                subtitle: scrollbackPersistenceFailure != nil
                    ? String(localized: "settings.app.persistScrollback.incomplete", defaultValue: "Scrollback privacy could not be fully applied. Retry to finish protecting existing sessions.")
                    : sessionPersistScrollback
                    ? String(localized: "settings.app.persistScrollback.subtitleOn", defaultValue: "Terminal scrollback is saved and restored on next launch.")
                    : String(localized: "settings.app.persistScrollback.subtitleOff", defaultValue: "Terminal scrollback is not written to disk.")
            ) {
                Toggle("", isOn: Binding(
                    get: { sessionPersistScrollback },
                    set: { ScrollbackPersistenceSettings.setEnabled($0) }
                ))
                    .labelsHidden()
                    .controlSize(.small)
            }
            .managedBySettingsFile(settingsFileStatus.isManaged(.saveScrollbackOnQuit))

            if scrollbackPersistenceFailure != nil {
                SettingsCardRow(
                    String(localized: "settings.app.persistScrollback.warning", defaultValue: "Some older sessions may still write terminal output to disk.")
                ) {
                    Button(String(localized: "settings.app.persistScrollback.retry", defaultValue: "Retry")) {
                        ScrollbackPersistenceSettings.retry()
                    }
                }
            }

            SettingsCardDivider()

            SettingsCardRow(
                String(localized: "settings.app.autoResumeAgents", defaultValue: "Resume Agents on Restart"),
                subtitle: sessionAutoResumeAgents
                    ? String(localized: "settings.app.autoResumeAgents.subtitleOn", defaultValue: "Claude Code, Codex and OpenCode sessions that were running at quit resume in their pane after a restart.")
                    : String(localized: "settings.app.autoResumeAgents.subtitleOff", defaultValue: "Restored panes start a plain shell. Use Resume Agent Session to resume manually.")
            ) {
                Toggle("", isOn: $sessionAutoResumeAgents)
                    .labelsHidden()
                    .controlSize(.small)
            }
            .managedBySettingsFile(settingsFileStatus.isManaged(.autoResumeAgents))

            SettingsCardDivider()

            SettingsCardRow(
                String(localized: "settings.app.reapLeftoverAgentProcesses", defaultValue: "Stop Leftover Agent Processes"),
                subtitle: reapLeftoverAgentProcesses
                    ? String(localized: "settings.app.reapLeftoverAgentProcesses.subtitleOn", defaultValue: "When Claude Code exits, processes it started and left running are stopped. Processes started with nohup are kept.")
                    : String(localized: "settings.app.reapLeftoverAgentProcesses.subtitleOff", defaultValue: "Processes Claude Code started keep running after it exits.")
            ) {
                Toggle("", isOn: $reapLeftoverAgentProcesses)
                    .labelsHidden()
                    .controlSize(.small)
                    .accessibilityLabel(
                        String(localized: "settings.app.reapLeftoverAgentProcesses", defaultValue: "Stop Leftover Agent Processes")
                    )
            }
            .managedBySettingsFile(settingsFileStatus.isManaged(.reapLeftoverAgentProcesses))

            SettingsCardDivider()

            SettingsCardRow(
                String(localized: "settings.app.commandPaletteSearchAllSurfaces", defaultValue: "Command Palette Searches All Surfaces"),
                subtitle: commandPaletteSearchAllSurfaces
                    ? String(localized: "settings.app.commandPaletteSearchAllSurfaces.subtitleOn", defaultValue: "Cmd+P also matches terminal and markdown surfaces across workspaces.")
                    : String(localized: "settings.app.commandPaletteSearchAllSurfaces.subtitleOff", defaultValue: "Cmd+P matches workspace rows only.")
            ) {
                Toggle("", isOn: $commandPaletteSearchAllSurfaces)
                    .labelsHidden()
                    .controlSize(.small)
                    .accessibilityIdentifier("CommandPaletteSearchAllSurfacesToggle")
                    .accessibilityLabel(
                        String(localized: "settings.app.commandPaletteSearchAllSurfaces", defaultValue: "Command Palette Searches All Surfaces")
                    )
            }
            .managedBySettingsFile(settingsFileStatus.isManaged(.commandPaletteSearchesAllSurfaces))

            SettingsCardDivider()

            SettingsPickerRow(
                String(localized: "settings.app.reviewDiffRenderer", defaultValue: "Review Diffs"),
                subtitle: selectedReviewDiffRenderer.subtitle,
                controlWidth: pickerColumnWidth,
                selection: $reviewDiffRenderer
            ) {
                ForEach(ReviewDiffRendererSettings.Renderer.allCases, id: \.rawValue) { renderer in
                    Text(renderer.displayName).tag(renderer.rawValue)
                }
            }
            .managedBySettingsFile(settingsFileStatus.isManaged(.reviewDiffRenderer))
        }

    }

    @ViewBuilder
    private var notificationsSection: some View {
        SettingsSectionHeader(title: String(localized: "settings.section.notifications", defaultValue: "Notifications"))
        SettingsCard {
            SettingsCardRow(
                String(localized: "settings.notifications.desktop.title", defaultValue: "Desktop Notifications"),
                subtitle: notificationPermissionSubtitle
            ) {
                HStack(spacing: 6) {
                    Text(notificationPermissionStatusText)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(notificationPermissionStatusColor)
                        .frame(width: 98, alignment: .trailing)

                    Button(notificationPermissionActionTitle) {
                        handleNotificationPermissionAction()
                    }
                }
            }

            SettingsCardDivider()

            SettingsCardRow(
                String(localized: "settings.notifications.sound.title", defaultValue: "Notification Sound"),
                subtitle: String(localized: "settings.notifications.sound.subtitle", defaultValue: "Sound played when a notification arrives."),
                controlWidth: notificationSoundControlWidth
            ) {
                HStack(spacing: 6) {
                    Picker("", selection: $notificationSound) {
                        ForEach(NotificationSoundSettings.systemSounds, id: \.value) { sound in
                            Text(sound.label).tag(sound.value)
                        }
                    }
                    .labelsHidden()
                    Button {
                        previewNotificationSound()
                    } label: {
                        // A Text label keeps the push-button bezel at the popup's height;
                        // an Image-only label gets a shorter bezel.
                        Text(Image(systemName: "play.fill"))
                    }
                    .disabled(!canPreviewNotificationSound)
                    .help(String(localized: "settings.notifications.sound.preview", defaultValue: "Play Sound"))
                    .accessibilityLabel(
                        String(localized: "settings.notifications.sound.preview", defaultValue: "Play Sound")
                    )
                }
                .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .managedBySettingsFile(settingsFileStatus.isManaged(.notificationSound))

            SettingsCardDivider()

            SettingsCardRow(
                String(localized: "settings.notifications.usageWarning.title", defaultValue: "Usage Warnings"),
                subtitle: String(localized: "settings.notifications.usageWarning.subtitle", defaultValue: "Notify when a Claude or Codex 5-hour or 7-day usage window reaches 80%.")
            ) {
                Toggle("", isOn: $usageWarningEnabled)
                    .labelsHidden()
                    .controlSize(.small)
                    .accessibilityLabel(
                        String(localized: "settings.notifications.usageWarning.title", defaultValue: "Usage Warnings")
                    )
            }
            .managedBySettingsFile(settingsFileStatus.isManaged(.usageWarning))
        }
    }

    @ViewBuilder
    private var terminalAppearanceSection: some View {
        SettingsSectionHeader(
            title: String(localized: "settings.section.terminal", defaultValue: "Terminal")
        )
        SettingsCard {
            TerminalThemeAndFontRows(model: terminalThemeSettings, pickerColumnWidth: pickerColumnWidth)
        }

    }

    @ViewBuilder
    private var appearanceSection: some View {
        SettingsSectionHeader(title: String(localized: "settings.section.appearance", defaultValue: "Appearance"))
        SettingsCard {
            ThemePickerRow(selectedMode: appearanceMode, onSelect: { mode in appearanceMode = mode.rawValue })
                .managedBySettingsFile(settingsFileStatus.isManaged(.appearance))

            SettingsCardDivider()

            SettingsCardRow(
                String(localized: "settings.app.minimalMode", defaultValue: "Minimal Mode"),
                subtitle: minimalModeSubtitle
            ) {
                Toggle("", isOn: minimalModeBinding)
                    .labelsHidden()
                    .controlSize(.small)
                    .accessibilityIdentifier("SettingsMinimalModeToggle")
                    .accessibilityLabel(
                        String(localized: "settings.app.minimalMode", defaultValue: "Minimal Mode")
                    )
            }
            .managedBySettingsFile(settingsFileStatus.isManaged(.minimalMode))
        }

    }

    @ViewBuilder
    private var sidebarSection: some View {
        SettingsSectionHeader(title: String(localized: "settings.section.sidebar", defaultValue: "Sidebar"))
        SettingsCard {
            // "Match Terminal Background" removed with the inverted glass layout:
            // the sidebar sits on the system-appearance glass backdrop by design,
            // and the toggle's only remaining effect was forcing terminal-derived
            // text contrast that fought the system scheme.

            SettingsCardRow(
                String(localized: "settings.sidebarAppearance.showClaudeQuota", defaultValue: "Show Provider Usage"),
                subtitle: String(localized: "settings.sidebarAppearance.showClaudeQuota.subtitle", defaultValue: "Show on-demand usage for providers with available usage data in the sidebar footer.")
            ) {
                Toggle("", isOn: $showClaudeQuota)
                    .labelsHidden()
                    .controlSize(.small)
                    .accessibilityLabel(
                        String(localized: "settings.sidebarAppearance.showClaudeQuota", defaultValue: "Show Provider Usage")
                    )
            }
            .managedBySettingsFile(settingsFileStatus.isManaged(.showClaudeQuota))
            // The sidebar tint keys, the selection and badge hex keys and the active-tab
            // indicator style are tuned in the Debug window (DebugWindows.swift). The
            // bindings stay on this view so "Reset all settings" restores them.
        }
    }

    @ViewBuilder
    private var socketControlSection: some View {
        SettingsSectionHeader(title: String(localized: "settings.section.socketControl", defaultValue: "Socket Control"))
        SettingsCard {
            SettingsPickerRow(
                String(localized: "settings.automation.socketMode", defaultValue: "Socket Control Mode"),
                subtitle: selectedSocketControlMode.description,
                controlWidth: pickerColumnWidth,
                selection: socketModeSelection,
                accessibilityId: "AutomationSocketModePicker"
            ) {
                ForEach(SocketControlMode.uiCases) { mode in
                    Text(mode.displayName).tag(mode.rawValue)
                }
            }
            .managedBySettingsFile(settingsFileStatus.isManaged(.socketControlMode))

            if selectedSocketControlMode == .password {
                SettingsCardDivider()
                SettingsCardRow(
                    String(localized: "settings.automation.socketPassword", defaultValue: "Socket Password"),
                    subtitle: hasSocketPasswordConfigured
                        ? String(localized: "settings.automation.socketPassword.subtitleSet", defaultValue: "Stored in Application Support.")
                        : String(localized: "settings.automation.socketPassword.subtitleUnset", defaultValue: "No password set. All clients will be blocked until one is configured.")
                ) {
                    HStack(spacing: 8) {
                        SecureField(String(localized: "settings.automation.socketPassword.placeholder", defaultValue: "Password"), text: $socketPasswordDraft)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 170)
                        Button(hasSocketPasswordConfigured ? String(localized: "settings.automation.socketPassword.change", defaultValue: "Change") : String(localized: "settings.automation.socketPassword.set", defaultValue: "Set")) {
                            saveSocketPassword()
                        }
                        .disabled(socketPasswordDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        if hasSocketPasswordConfigured {
                            Button(String(localized: "settings.automation.socketPassword.clear", defaultValue: "Clear")) {
                                clearSocketPassword()
                            }
                        }
                    }
                }
                .managedBySettingsFile(settingsFileStatus.isManaged(.socketPassword))
                if let message = socketPasswordStatusMessage {
                    Text(message)
                        .font(.subheadline)
                        .foregroundStyle(socketPasswordStatusIsError ? Color.red : Color.secondary)
                        .padding(.horizontal, 14)
                        .padding(.bottom, 8)
                }
            }
            if selectedSocketControlMode == .allowAll {
                SettingsCardDivider()
                Text(String(localized: "settings.automation.openAccessWarning", defaultValue: "Warning: Full open access makes the control socket world-readable/writable on this Mac and disables auth checks. Use only for local debugging."))
                    .font(.subheadline)
                    .foregroundStyle(.red)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
            }
        }
        SettingsSectionFooter(
            String(localized: "settings.automation.socketMode.note", defaultValue: "Controls access to the local Unix socket for programmatic control. Choose a mode that matches your threat model."),
            String(localized: "settings.automation.socketOverrides.note", defaultValue: "Overrides: PROGRAMA_SOCKET_ENABLE, PROGRAMA_SOCKET_MODE, and PROGRAMA_SOCKET_PATH (set PROGRAMA_ALLOW_SOCKET_OVERRIDE=1 for release builds).")
        )
    }

    @ViewBuilder
    private var agentsSection: some View {
        SettingsSectionHeader(title: String(localized: "settings.section.agents", defaultValue: "Agents"))
        SettingsCard {
            SettingsPickerRow(
                String(localized: "settings.globalChat.persona", defaultValue: "Global Chat Persona"),
                controlWidth: pickerColumnWidth,
                selection: $globalChatPersona,
                accessibilityId: "SettingsGlobalChatPersona"
            ) {
                ForEach(GlobalChatPersona.allCases, id: \.self) { persona in
                    Text(persona.title).tag(persona)
                }
            }
            .managedBySettingsFile(settingsFileStatus.isManaged(.globalChatPersona))

            SettingsCardDivider()

            SettingsCardRow(
                String(localized: "settings.globalChat.identity", defaultValue: "Global Chat Name"),
                subtitle: String(localized: "settings.globalChat.identity.subtitle", defaultValue: "The name and avatar shown in the sidebar, the chat, and on your iPhone. Leave the emoji empty to keep Ultra's own icon.")
            ) {
                HStack(spacing: 6) {
                    TextField(
                        String(localized: "settings.globalChat.emoji", defaultValue: "Emoji"),
                        text: $globalChatEmoji
                    )
                        .textFieldStyle(.roundedBorder)
                        .multilineTextAlignment(.center)
                        .frame(width: 44)
                        .disabled(settingsFileStatus.isManaged(.globalChatEmoji))
                        .accessibilityIdentifier("SettingsGlobalChatEmoji")
                    TextField(
                        String(localized: "settings.globalChat.name", defaultValue: "Name"),
                        text: $globalChatName,
                        prompt: Text(verbatim: GlobalChatIdentity.defaultName)
                    )
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 140)
                        .disabled(settingsFileStatus.isManaged(.globalChatName))
                        .accessibilityIdentifier("SettingsGlobalChatName")
                }
            }
            .managedBySettingsFile(
                settingsFileStatus.isManaged(.globalChatName) || settingsFileStatus.isManaged(.globalChatEmoji),
                disablesRow: false
            )

            SettingsCardDivider()

            SettingsCardRow(
                String(localized: "settings.globalChat.autoApprove", defaultValue: "Let Global Chat Approve Low-Risk Actions"),
                subtitle: globalChatAutoApprove
                    ? String(localized: "settings.globalChat.autoApprove.subtitleOn", defaultValue: "Allows plain reads, git status and commits, builds and tests once, and tells you in the chat. Builds and tests run your project's own scripts. Everything else waits for you.")
                    : String(localized: "settings.globalChat.autoApprove.subtitleOff", defaultValue: "Every approval waits for you.")
            ) {
                Toggle("", isOn: $globalChatAutoApprove)
                    .labelsHidden()
                    .controlSize(.small)
                    .accessibilityIdentifier("SettingsGlobalChatAutoApproveToggle")
            }
            .managedBySettingsFile(settingsFileStatus.isManaged(.globalChatAutoApprove))

            SettingsCardDivider()

            SettingsCardRow(
                String(localized: "settings.automation.claudeCode", defaultValue: "Claude Code Integration"),
                subtitle: claudeCodeHooksEnabled
                    ? String(localized: "settings.automation.claudeCode.subtitleOn", defaultValue: "Sidebar shows Claude session status and notifications.")
                    : String(localized: "settings.automation.claudeCode.subtitleOff", defaultValue: "Claude Code runs without Programa integration.")
            ) {
                Toggle("", isOn: $claudeCodeHooksEnabled)
                    .labelsHidden()
                    .controlSize(.small)
                    .accessibilityIdentifier("SettingsClaudeCodeHooksToggle")
            }
            .managedBySettingsFile(settingsFileStatus.isManaged(.claudeCodeIntegration))

            SettingsCardDivider()

            SettingsCardRow(
                String(localized: "settings.agents.claudeTeams", defaultValue: "Claude Agent Teams"),
                subtitle: claudeTeamsByDefault
                    ? String(localized: "settings.agents.claudeTeams.subtitleOn", defaultValue: "claude starts with agent teams on, and teammates open as panes.")
                    : String(localized: "settings.agents.claudeTeams.subtitleOff", defaultValue: "Agent teams start only with programa claude-teams.")
            ) {
                Toggle("", isOn: $claudeTeamsByDefault)
                    .labelsHidden()
                    .controlSize(.small)
                    .accessibilityIdentifier("SettingsClaudeTeamsByDefaultToggle")
            }
            .managedBySettingsFile(settingsFileStatus.isManaged(.claudeTeamsByDefault))

            SettingsCardDivider()

            SettingsCardRow(
                String(localized: "settings.agents.holdAgentText", defaultValue: "Protect Unsent Typing"),
                subtitle: holdAgentTextWhileTyping
                    ? String(localized: "settings.agents.holdAgentText.subtitleOn", defaultValue: "Agents can't send text to a pane while you have unsent typing there.")
                    : String(localized: "settings.agents.holdAgentText.subtitleOff", defaultValue: "Agent text can land in the middle of what you are typing.")
            ) {
                Toggle("", isOn: $holdAgentTextWhileTyping)
                    .labelsHidden()
                    .controlSize(.small)
                    .accessibilityIdentifier("SettingsHoldAgentTextToggle")
            }
            .managedBySettingsFile(settingsFileStatus.isManaged(.holdAgentTextWhileTyping))

            SettingsCardDivider()

            SettingsCardRow(
                String(localized: "settings.agents.protectApprovalPrompts", defaultValue: "Protect Approval Prompts"),
                subtitle: protectApprovalPrompts
                    ? String(localized: "settings.agents.protectApprovalPrompts.subtitleOn", defaultValue: "Agents and scripts can't answer an approval prompt for you.")
                    : String(localized: "settings.agents.protectApprovalPrompts.subtitleOff", defaultValue: "Scripts can answer an agent's approval prompt.")
            ) {
                Toggle("", isOn: $protectApprovalPrompts)
                    .labelsHidden()
                    .controlSize(.small)
                    .accessibilityIdentifier("SettingsProtectApprovalPromptsToggle")
            }
            .managedBySettingsFile(settingsFileStatus.isManaged(.protectApprovalPrompts))

            SettingsCardDivider()

            SettingsCardRow(
                String(localized: "settings.automation.agentScreenDetection", defaultValue: "Screen-Based Agent Detection"),
                subtitle: agentScreenDetectionEnabled
                    ? String(localized: "settings.automation.agentScreenDetection.subtitleOn", defaultValue: "Infers working/blocked/idle status for agent CLIs without an installed integration by reading the terminal screen.")
                    : String(localized: "settings.automation.agentScreenDetection.subtitleOff", defaultValue: "Agent status is only shown for CLIs with an installed integration.")
            ) {
                Toggle("", isOn: $agentScreenDetectionEnabled)
                    .labelsHidden()
                    .controlSize(.small)
                    .accessibilityIdentifier("SettingsAgentScreenDetectionToggle")
            }
            .managedBySettingsFile(settingsFileStatus.isManaged(.agentScreenDetection))
        }
        SettingsSectionFooter(
            String(localized: "settings.automation.claudeCode.note", defaultValue: "When enabled, Programa wraps the claude command to inject session tracking and notification hooks. Disable if you prefer to manage Claude Code hooks yourself."),
            String(localized: "settings.automation.agentScreenDetection.note", defaultValue: "Applies to agents such as Gemini CLI and GitHub Copilot CLI that have no installed hooks. A hooks-managed session (Claude Code, Codex, OpenCode) always takes priority over this.")
        )
    }

    @ViewBuilder
    private var integrationInstallersSection: some View {
        SettingsSectionHeader(title: String(localized: "settings.integrations.installers", defaultValue: "Install Integrations"))
        SettingsCard {
            integrationInstaller(
                "Claude Code", actionLabel: String(localized: "integration.installClaude", defaultValue: "Install Claude Code Integration…")
            ) { delegate in
                delegate.openClaudeIntegrationInstaller(debugSource: "settings.installClaudeIntegration")
            }
            SettingsCardDivider()
            integrationInstaller(
                "Codex", actionLabel: String(localized: "integration.installCodex", defaultValue: "Install Codex Integration…")
            ) { delegate in
                delegate.openCodexIntegrationInstaller(debugSource: "settings.installCodexIntegration")
            }
            SettingsCardDivider()
            integrationInstaller(
                "OpenCode", actionLabel: String(localized: "integration.installOpenCode", defaultValue: "Install OpenCode Integration…")
            ) { delegate in
                delegate.openOpenCodeIntegrationInstaller(debugSource: "settings.installOpenCodeIntegration")
            }
            SettingsCardDivider()
            integrationInstaller(
                "browsee MCP", actionLabel: String(localized: "integration.installBrowseeMCP", defaultValue: "Install browsee MCP…")
            ) { delegate in
                delegate.openBrowseeMCPInstaller(debugSource: "settings.installBrowseeMCP")
            }
        }
    }

    private func integrationInstaller(_ title: String, actionLabel: String, action: @escaping (AppDelegate) -> UUID?) -> some View {
        SettingsCardRow(title) {
            Button(String(localized: "settings.integrations.install", defaultValue: "Install…")) {
                guard let delegate = AppDelegate.shared, let workspaceID = action(delegate),
                      let window = delegate.mainWindowContainingWorkspace(workspaceID) else { return }
                delegate.bringToFront(window)
            }
            .accessibilityLabel(actionLabel)
        }
    }

    @ViewBuilder
    private var customCommandsSection: some View {
        SettingsSectionHeader(title: String(localized: "settings.section.customCommands", defaultValue: "Custom Commands"))
        SettingsCard {
            VStack(alignment: .leading, spacing: 0) {
                SettingsCardRow(
                    String(localized: "settings.customCommands.trustedDirectories", defaultValue: "Trusted Directories"),
                    subtitle: String(localized: "settings.customCommands.trustedDirectories.subtitle", defaultValue: "Commands from programa.json in these directories run without confirmation. One path per line.")
                ) {
                    EmptyView()
                }

                TextEditor(text: $trustedDirectoriesDraft)
                    .font(.system(.body, design: .monospaced))
                    .frame(minHeight: 60, maxHeight: 120)
                    .scrollContentBackground(.hidden)
                    .overlay(OverlayScrollers(target: .overlaidTextEditor))
                    .padding(6)
                    .background(Color(nsColor: .controlBackgroundColor))
                    .cornerRadius(6)
                    .overlay(
                        RoundedRectangle(cornerRadius: 6)
                            .stroke(Color(nsColor: .separatorColor), lineWidth: 0.5)
                    )
                    .padding(.horizontal, 14)
                    .padding(.bottom, 12)
                    .focused($trustedDirectoriesEditorFocused)
                    .onChange(of: trustedDirectoriesEditorFocused) { _, isFocused in
                        if !isFocused {
                            saveTrustedDirectories()
                        }
                    }
                    .onDisappear {
                        if trustedDirectoriesEditorFocused {
                            saveTrustedDirectories()
                        }
                    }
                    .onReceive(
                        NotificationCenter.default
                            .publisher(for: ProgramaDirectoryTrust.didChangeNotification)
                            .receive(on: RunLoop.main)
                    ) { _ in
                        reseedTrustedDirectoriesDraft()
                    }
            }
            .managedBySettingsFile(settingsFileStatus.isManaged(.trustedDirectories))
        }
        SettingsSectionFooter(
            String(localized: "settings.customCommands.trustedDirectories.note", defaultValue: "Place a programa.json in your project root to define custom commands. Trust a directory from the confirmation dialog, or add paths here. For git repos, trusting the root covers all subdirectories.")
        )
    }

    @ViewBuilder
    private var keyboardShortcutsSection: some View {
        SettingsSectionHeader(title: String(localized: "settings.section.keyboardShortcuts", defaultValue: "Keyboard Shortcuts"))
            .id(SettingsNavigationTarget.keyboardShortcuts)
            .accessibilityIdentifier("SettingsKeyboardShortcutsSection")
        SettingsCard {
            SettingsCardRow(
                String(localized: "settings.shortcuts.chords", defaultValue: "Shortcut Chords"),
                subtitle: String(localized: "settings.shortcuts.chords.subtitle", defaultValue: "Add tmux-style multi-step shortcuts in settings.json, for example [\"ctrl+b\", \"c\"].")
            ) {
                Link(String(localized: "settings.shortcuts.chords.docsButton", defaultValue: "Chord docs"), destination: shortcutChordsDocsURL)
                    .accessibilityIdentifier("SettingsKeyboardShortcutsChordDocsLink")
            }

            SettingsCardDivider()

            let actions = KeyboardShortcutSettings.Action.allCases
            ForEach(Array(actions.enumerated()), id: \.element.id) { index, action in
                ShortcutSettingRow(action: action)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                if index < actions.count - 1 {
                    SettingsCardDivider()
                }
            }
        }
        .id(shortcutResetToken)

        SettingsSectionFooter(
            String(localized: "settings.shortcuts.recordHint", defaultValue: "Click a shortcut value to record a new shortcut."),
            accessibilityIdentifier: "ShortcutRecordingHint"
        )
    }

    @ViewBuilder
    private var resetSection: some View {
        HStack {
            Spacer(minLength: 0)
            Button(String(localized: "settings.reset.resetAll", defaultValue: "Reset All Settings")) {
                resetAllSettings()
            }
        }
        .padding(.top, 4)
    }

    private func resetAllSettings() {
        appearanceMode = AppearanceSettings.defaultMode.rawValue
        socketControlMode = SocketControlSettings.defaultMode.rawValue
        claudeCodeHooksEnabled = ClaudeCodeIntegrationSettings.defaultHooksEnabled
        claudeTeamsByDefault = ClaudeCodeIntegrationSettings.defaultTeamsByDefault
        agentScreenDetectionEnabled = AgentScreenDetectionSettings.defaultEnabled
        globalChatPersona = .defaultValue
        globalChatName = GlobalChatIdentity.defaultName
        globalChatEmoji = GlobalChatIdentity.defaultEmoji
        globalChatAutoApprove = GlobalChatAutopilot.defaultEnabled
        holdAgentTextWhileTyping = DraftGuardSettings.defaultEnabled
        protectApprovalPrompts = ApprovalGuardSettings.defaultEnabled
        notificationSound = NotificationSoundSettings.defaultValue
        usageWarningEnabled = ProviderUsageWarningSettings.defaultEnabled
        showMenuBarExtra = MenuBarExtraSettings.defaultShowInMenuBar
        warnBeforeQuitShortcut = QuitWarningSettings.defaultWarnBeforeQuit
        confirmCloseLastPane = LastPaneCloseWarningSettings.defaultConfirmCloseLastPane
        ScrollbackPersistenceSettings.setEnabled(ScrollbackPersistenceSettings.defaultPersistScrollback)
        sessionAutoResumeAgents = AgentAutoResumeSettings.defaultAutoResumeAgents
        reapLeftoverAgentProcesses = LeftoverProcessReaperSettings.defaultReapLeftoverAgentProcesses
        commandPaletteSearchAllSurfaces = CommandPaletteSwitcherSearchSettings.defaultSearchAllSurfaces
        reviewDiffRenderer = ReviewDiffRendererSettings.defaultRenderer.rawValue
        StorageSettingsSection.resetToDefaults()
        ShortcutHintDebugSettings.resetVisibilityDefaults()
        alwaysShowShortcutHints = ShortcutHintDebugSettings.defaultAlwaysShowHints
        newWorkspacePlacement = WorkspacePlacementSettings.defaultPlacement.rawValue
        workspacePresentationMode = WorkspacePresentationModeSettings.defaultMode.rawValue
        sidebarActiveTabIndicatorStyle = SidebarActiveTabIndicatorSettings.defaultStyle.rawValue
        sidebarSelectionColorHex = nil
        sidebarNotificationBadgeColorHex = nil
        sidebarTintHex = SidebarTintDefaults.hex
        sidebarTintHexLight = nil
        sidebarTintHexDark = nil
        sidebarTintOpacity = SidebarTintDefaults.opacity
        sidebarMatchTerminalBackground = false
        showClaudeQuota = true
        terminalThemeSettings.clearManagedOverride()
        showOpenAccessConfirmation = false
        pendingOpenAccessMode = nil
        socketPasswordDraft = ""
        socketPasswordStatusMessage = nil
        socketPasswordStatusIsError = false
        KeyboardShortcutSettings.resetAll()
        WorkspaceTabColorSettings.reset()
        WorkspaceTabColorSettings.resetRememberedFolderColors()
        shortcutResetToken = UUID()
    }

}

/// The desktop notification permission row, shared by Settings and the setup assistant.
extension NotificationAuthorizationState {
    var statusColor: Color {
        switch self {
        case .authorized, .provisional, .ephemeral:
            return .green
        case .denied:
            return .red
        case .unknown, .notDetermined:
            return .secondary
        }
    }

    var permissionSubtitle: String {
        switch self {
        case .unknown, .notDetermined:
            return String(localized: "settings.notifications.permission.subtitle.notDetermined", defaultValue: "Desktop notifications are not enabled yet.")
        case .authorized:
            return String(localized: "settings.notifications.permission.subtitle.authorized", defaultValue: "Desktop notifications are enabled.")
        case .denied:
            return String(localized: "settings.notifications.permission.subtitle.denied", defaultValue: "Desktop notifications are disabled in System Settings.")
        case .provisional:
            return String(localized: "settings.notifications.permission.subtitle.provisional", defaultValue: "Desktop notifications are enabled with quiet delivery.")
        case .ephemeral:
            return String(localized: "settings.notifications.permission.subtitle.ephemeral", defaultValue: "Desktop notifications are temporarily enabled.")
        }
    }

    var permissionActionTitle: String {
        switch self {
        case .unknown, .notDetermined:
            return String(localized: "settings.notifications.permission.action.enable", defaultValue: "Enable")
        case .authorized, .denied, .provisional, .ephemeral:
            return String(localized: "settings.notifications.permission.action.openSettings", defaultValue: "Open Settings")
        }
    }
}

extension TerminalNotificationStore {
    /// Asks for permission while it is undecided; otherwise opens System Settings, the only
    /// place a decided permission can change.
    func performPermissionAction() {
        switch authorizationState {
        case .unknown, .notDetermined:
            requestAuthorizationFromSettings()
        case .authorized, .denied, .provisional, .ephemeral:
            openNotificationSettings()
        }
    }
}

/// Which Settings rows settings.json currently controls, and the file's parse error if its last
/// reload failed. Refreshes on every settings-file reload.
@MainActor
final class SettingsFileStatusModel: ObservableObject {
    @Published private(set) var parseError: String?
    @Published private(set) var managedDefaultsKeysRevision: UInt64 = 0
    @Published private(set) var trustedDirectoriesManaged = false
    @Published private(set) var socketPasswordManaged = false

    private let notificationCenter: NotificationCenter
    private var reloadObserver: NSObjectProtocol?

    init(notificationCenter: NotificationCenter = .default) {
        self.notificationCenter = notificationCenter
        refresh()
        reloadObserver = notificationCenter.addObserver(
            forName: ProgramaSettingsFileStore.didReloadNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.refresh()
            }
        }
    }

    deinit {
        if let reloadObserver {
            notificationCenter.removeObserver(reloadObserver)
        }
    }

    func isManaged(_ row: SettingsRow) -> Bool {
        _ = managedDefaultsKeysRevision
        let store = KeyboardShortcutSettings.settingsFileStore
        switch row {
        case .trustedDirectories: return trustedDirectoriesManaged
        case .socketPassword: return socketPasswordManaged
        case .terminalTheme: return store.isTerminalThemeManagedByFile()
        case .terminalFont: return store.isTerminalFontManagedByFile()
        // Each shortcut row checks its own action.
        case .shortcutBindings, .desktopNotifications: return false
        default:
            guard let defaultsKey = row.defaultsKey else { return false }
            return store.isManagedByFile(defaultsKey: defaultsKey)
        }
    }

    private func refresh() {
        let store = KeyboardShortcutSettings.settingsFileStore
        parseError = store.currentParseError()
        trustedDirectoriesManaged = store.isTrustedDirectoriesManagedByFile()
        socketPasswordManaged = store.isSocketPasswordManagedByFile()
        managedDefaultsKeysRevision &+= 1
    }
}

extension View {
    /// Disables a Settings row whose value settings.json controls (the store would revert any
    /// edit on its next reapply) and says so under the row.
    @ViewBuilder
    func managedBySettingsFile(_ isManaged: Bool, disablesRow: Bool = true) -> some View {
        if isManaged {
            VStack(alignment: .leading, spacing: 0) {
                self.disabled(disablesRow)
                SettingsCardNote(String(localized: "settings.terminalTheme.managedByFile", defaultValue: "Managed in settings.json"))
            }
        } else {
            self
        }
    }
}

/// The terminal light/dark theme pickers and font row, shared by Settings and the setup assistant.
struct TerminalThemeAndFontRows: View {
    @ObservedObject var model: TerminalThemeSettingsModel
    let pickerColumnWidth: CGFloat

    var body: some View {
        themeRow(
            title: String(localized: "settings.terminalTheme.light", defaultValue: "Light Theme"),
            subtitle: String(localized: "settings.terminalTheme.light.subtitle", defaultValue: "Used when Programa has a light appearance."),
            selection: model.lightTheme,
            accessibilityID: "TerminalLightThemePicker",
            onSelect: model.selectLightTheme
        )

        SettingsCardDivider()

        themeRow(
            title: String(localized: "settings.terminalTheme.dark", defaultValue: "Dark Theme"),
            subtitle: String(localized: "settings.terminalTheme.dark.subtitle", defaultValue: "Used when Programa has a dark appearance."),
            selection: model.darkTheme,
            accessibilityID: "TerminalDarkThemePicker",
            onSelect: model.selectDarkTheme
        )

        SettingsCardDivider()

        SettingsCardRow(
            String(localized: "settings.terminalFont.title", defaultValue: "Font"),
            subtitle: model.isFontManagedBySettingsFile
                ? String(localized: "settings.terminalTheme.managedByFile", defaultValue: "Managed in settings.json")
                : String(
                    localized: "settings.terminalFont.subtitle",
                    defaultValue: "Font family and size used in the terminal."
                )
        ) {
            HStack(spacing: 6) {
                TextField(
                    String(localized: "settings.terminalFont.familyPlaceholder", defaultValue: "System Default"),
                    text: Binding(
                        get: { model.fontFamily },
                        set: { model.setFontFamily($0) }
                    )
                )
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 140)
                TextField(
                    "",
                    value: Binding<Double?>(
                        get: { model.fontSize > 0 ? model.fontSize : nil },
                        set: { model.setFontSize($0 ?? 0) }
                    ),
                    format: .number,
                    prompt: Text(TerminalThemeSettingsModel.ghosttyDefaultFontSize.formatted())
                )
                    .textFieldStyle(.roundedBorder)
                    .multilineTextAlignment(.trailing)
                    .frame(width: 44)
                    .accessibilityLabel(
                        String(localized: "settings.terminalFont.size", defaultValue: "Font Size")
                    )
            }
        }
        .disabled(model.isFontManagedBySettingsFile)

        if let errorMessage = model.errorMessage {
            SettingsCardDivider()
            SettingsCardNote(errorMessage)
        }
    }

    private func themeRow(
        title: String,
        subtitle: String,
        selection: String,
        accessibilityID: String,
        onSelect: @escaping (String) -> Void
    ) -> some View {
        SettingsCardRow(
            title,
            subtitle: model.isManagedBySettingsFile
                ? String(localized: "settings.terminalTheme.managedByFile", defaultValue: "Managed in settings.json")
                : subtitle,
            controlWidth: pickerColumnWidth
        ) {
            TerminalThemePopUp(
                themeNames: model.themeNames,
                selection: selection,
                label: title,
                accessibilityID: accessibilityID,
                onSelect: onSelect
            )
            .disabled(model.isManagedBySettingsFile)
        }
    }
}

private struct TerminalThemePopUp: NSViewRepresentable {
    let themeNames: [String]
    let selection: String
    let label: String
    let accessibilityID: String
    let onSelect: (String) -> Void
    @Environment(\.isEnabled) private var isEnabled

    private var defaultTitle: String {
        String(localized: "settings.terminalTheme.useGhosttyConfiguration", defaultValue: "Use Ghostty Configuration")
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSPopUpButton {
        let button = NSPopUpButton(frame: .zero, pullsDown: false)
        button.menu?.delegate = context.coordinator
        button.setAccessibilityIdentifier(accessibilityID)
        context.coordinator.button = button
        return button
    }

    func updateNSView(_ button: NSPopUpButton, context: Context) {
        let previous = context.coordinator.view
        context.coordinator.view = self
        button.isEnabled = isEnabled
        button.setAccessibilityLabel(label)
        let displayedSelection = button.selectedItem?.representedObject as? String
        guard displayedSelection != selection || previous?.themeNames != themeNames else { return }
        button.removeAllItems()
        context.coordinator.addItem(selection, to: button)
    }

    @MainActor
    final class Coordinator: NSObject, NSMenuDelegate {
        weak var button: NSPopUpButton?
        var view: TerminalThemePopUp?

        func menuNeedsUpdate(_ menu: NSMenu) {
            guard let view, let button, menu.numberOfItems == 1 else { return }
            button.removeAllItems()
            addItem("", to: button)
            for name in view.themeNames {
                addItem(name, to: button)
            }
            if !view.selection.isEmpty, !view.themeNames.contains(view.selection) {
                addItem(view.selection, to: button)
            }
            button.select(button.itemArray.first { $0.representedObject as? String == view.selection })
        }

        func addItem(_ name: String, to button: NSPopUpButton) {
            guard let view else { return }
            let item = NSMenuItem(
                title: name.isEmpty ? view.defaultTitle : name,
                action: #selector(selectTheme(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = name
            button.menu?.addItem(item)
        }

        @objc func selectTheme(_ item: NSMenuItem) {
            guard let name = item.representedObject as? String else { return }
            button?.select(item)
            view?.onSelect(name)
        }
    }
}

@MainActor
final class TerminalThemeSettingsModel: ObservableObject {
    @Published private(set) var themeNames: [String] = []
    @Published private(set) var lightTheme = ""
    @Published private(set) var darkTheme = ""
    @Published private(set) var fontFamily = ""
    /// 0 means no size is set anywhere in the config chain.
    @Published private(set) var fontSize: Double = 0
    /// Ghostty's built-in macOS `font-size`, used when nothing sets one:
    /// https://github.com/ghostty-org/ghostty/blob/main/src/config/Config.zig (`font-size`).
    static let ghosttyDefaultFontSize: Double = 13
    @Published private(set) var isManagedBySettingsFile = false
    @Published private(set) var isFontManagedBySettingsFile = false
    @Published private(set) var errorMessage: String?

    private let store: TerminalThemeStore
    private let notificationCenter: NotificationCenter
    private var configReloadObserver: NSObjectProtocol?

    init(
        store: TerminalThemeStore = .live(),
        notificationCenter: NotificationCenter = .default
    ) {
        self.store = store
        self.notificationCenter = notificationCenter
        refresh()
        configReloadObserver = notificationCenter.addObserver(
            forName: .ghosttyConfigDidReload,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.refresh()
            }
        }
    }

    deinit {
        if let configReloadObserver {
            notificationCenter.removeObserver(configReloadObserver)
        }
    }

    func selectLightTheme(_ themeName: String) {
        guard !isManagedBySettingsFile else {
            refresh()
            return
        }
        applyAppearance { overrides in
            overrides.themeLight = themeName.isEmpty ? nil : themeName
        }
    }

    func selectDarkTheme(_ themeName: String) {
        guard !isManagedBySettingsFile else {
            refresh()
            return
        }
        applyAppearance { overrides in
            overrides.themeDark = themeName.isEmpty ? nil : themeName
        }
    }

    func setFontFamily(_ value: String) {
        guard !isFontManagedBySettingsFile else {
            refresh()
            return
        }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        applyAppearance { overrides in
            overrides.fontFamily = trimmed.isEmpty ? nil : trimmed
        }
    }

    func setFontSize(_ value: Double) {
        guard !isFontManagedBySettingsFile else {
            refresh()
            return
        }
        applyAppearance { overrides in
            overrides.fontSize = value > 0 ? value : nil
        }
    }

    func clearManagedOverride() {
        guard !isManagedBySettingsFile,
              !isFontManagedBySettingsFile else {
            return
        }
        do {
            let mutation = try store.clear()
            errorMessage = nil
            refresh()
            if mutation.didChange {
                requestReload()
            }
        } catch {
            reportError(error)
        }
    }

    private func applyAppearance(_ mutate: (inout TerminalAppearanceOverrides) -> Void) {
        // Base partial updates on the managed block only, not the full search-chain resolution
        // `currentAppearance()` returns — otherwise a value the user only ever set in their own
        // raw Ghostty config would get silently copied into Programa's managed block the moment
        // any sibling field changes.
        var overrides = store.managedRawAppearance()
        mutate(&overrides)
        do {
            let mutation = try store.set(overrides)
            errorMessage = nil
            refresh()
            if mutation.didChange {
                requestReload()
            }
        } catch {
            reportError(error)
        }
    }

    private func requestReload() {
        TerminalThemeStore.requestReload(
            targetBundleIdentifier: Bundle.main.bundleIdentifier
                ?? TerminalThemeStore.overrideBundleIdentifier
        )
    }

    private func reportError(_ error: Error) {
        let prefix = String(
            localized: "settings.terminalTheme.changeFailed",
            defaultValue: "Couldn’t change the terminal theme."
        )
        errorMessage = "\(prefix) \(error.localizedDescription)"
        refreshSelectionAndOwnership()
    }

    private func refresh() {
        let current = store.currentAppearance()
        var names = GhosttyConfig.availableThemeNames()
        for selectedName in [current.themeLight, current.themeDark].compactMap({ $0 }) {
            if !names.contains(where: { $0.caseInsensitiveCompare(selectedName) == .orderedSame }) {
                names.append(selectedName)
            }
        }
        themeNames = names.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        fontFamily = current.fontFamily ?? ""
        fontSize = current.fontSize ?? 0
        refreshSelectionAndOwnership(current: current)
    }

    private func refreshSelectionAndOwnership(
        current: TerminalAppearanceOverrides? = nil
    ) {
        let current = current ?? store.currentAppearance()
        let managedOverride = store.managedRawAppearance()
        let hasManagedThemeOverride = managedOverride.themeLight != nil || managedOverride.themeDark != nil
        lightTheme = hasManagedThemeOverride ? current.themeLight ?? "" : ""
        darkTheme = hasManagedThemeOverride ? current.themeDark ?? "" : ""

        let fileStore = KeyboardShortcutSettings.settingsFileStore
        isManagedBySettingsFile = fileStore.isTerminalThemeManagedByFile()
        isFontManagedBySettingsFile = fileStore.isTerminalFontManagedByFile()
    }
}

private struct SettingsContentHeightPreferenceKey: PreferenceKey {
    static var defaultValue: CGFloat = 0

    /// `max` rather than last-wins: siblings in the tree report the 0 default and
    /// would otherwise clobber the real measurement. It is recomputed per update, so
    /// it cannot latch onto a previous tab's height.
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

/// Grows and shrinks the window to whatever the selected tab actually needs, the way
/// System Settings does, so short tabs stop showing a half-empty pane and a scroller
/// they never needed.
private struct SettingsWindowHeightFitter: NSViewRepresentable {
    let contentHeight: CGFloat

    func makeNSView(context: Context) -> NSView {
        NSView(frame: .zero)
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        let measured = contentHeight
        guard measured > 0 else { return }
        DispatchQueue.main.async {
            guard let window = nsView.window else { return }
            // The layout rect excludes the titlebar and toolbar whether or not the content
            // view extends under them.
            let contentHeight = window.contentLayoutRect.height
            let chromeHeight = window.frame.height - contentHeight
            let visibleHeight = (window.screen ?? NSScreen.main)?.visibleFrame.height ?? (measured + chromeHeight)
            let ceiling = min(SettingsWindowMetrics.maxContentHeight, visibleHeight - chromeHeight - 40)
            // Tabs taller than the ceiling settle at the ceiling and scroll.
            let desired = min(max(measured, SettingsWindowMetrics.minContentHeight), ceiling)
            let obscuredHeight = (window.contentView?.bounds.height ?? contentHeight) - contentHeight
            window.contentMinSize = NSSize(
                width: SettingsWindowMetrics.minContentWidth,
                height: SettingsWindowMetrics.minContentHeight + obscuredHeight
            )
            window.contentMaxSize = NSSize(
                width: SettingsWindowMetrics.maxContentWidth,
                height: ceiling + obscuredHeight
            )
            let delta = desired - contentHeight
            // Without a deadband the resize retriggers the measurement that caused it.
            guard abs(delta) > 0.5 else { return }
            var frame = window.frame
            frame.origin.y -= delta
            frame.size.height += delta
            window.setFrame(frame, display: true, animate: window.isVisible)
        }
    }
}

/// The Settings window's tab toolbar and the selected tab it drives. The toolbar holds
/// its delegate weakly, so `SettingsRootView` keeps this object alive as a `@StateObject`.
@MainActor
final class SettingsTabToolbarController: NSObject, ObservableObject, NSToolbarDelegate {
    @Published var selectedTab: SettingsTab = .general {
        didSet { syncWindow() }
    }

    private weak var window: NSWindow?
    private lazy var toolbar: NSToolbar = {
        let toolbar = NSToolbar(identifier: NSToolbar.Identifier("programa.settings.tabs"))
        toolbar.delegate = self
        toolbar.allowsUserCustomization = false
        toolbar.autosavesConfiguration = false
        toolbar.displayMode = .iconAndLabel
        return toolbar
    }()

    func install(on window: NSWindow) {
        self.window = window
        if window.toolbar !== toolbar {
            window.toolbar = toolbar
        }
        syncWindow()
    }

    private func syncWindow() {
        toolbar.selectedItemIdentifier = Self.itemIdentifier(for: selectedTab)
        for item in toolbar.items {
            guard let tab = Self.tab(for: item.itemIdentifier), item.label != tab.title else { continue }
            item.label = tab.title
        }
        window?.title = selectedTab.title
    }

    @objc private func selectTab(_ sender: NSToolbarItem) {
        guard let tab = Self.tab(for: sender.itemIdentifier), tab != selectedTab else { return }
        selectedTab = tab
    }

    private static func itemIdentifier(for tab: SettingsTab) -> NSToolbarItem.Identifier {
        NSToolbarItem.Identifier("SettingsTab.\(tab.rawValue)")
    }

    private static func tab(for identifier: NSToolbarItem.Identifier) -> SettingsTab? {
        SettingsTab.allCases.first { itemIdentifier(for: $0) == identifier }
    }

    private var tabIdentifiers: [NSToolbarItem.Identifier] {
        SettingsTab.allCases.map(Self.itemIdentifier(for:))
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        tabIdentifiers
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        tabIdentifiers
    }

    func toolbarSelectableItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        tabIdentifiers
    }

    func toolbar(
        _ toolbar: NSToolbar,
        itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        guard let tab = Self.tab(for: itemIdentifier) else { return nil }
        let item = NSToolbarItem(itemIdentifier: itemIdentifier)
        item.label = tab.title
        item.image = NSImage(systemSymbolName: tab.symbolName, accessibilityDescription: tab.title)
        item.target = self
        item.action = #selector(selectTab(_:))
        return item
    }
}

/// Forces overlay scrollers on a SwiftUI scroll view, so a tab that scrolls keeps the same
/// content width as one that doesn't, even when the system shows legacy scrollers.
private struct OverlayScrollers: NSViewRepresentable {
    enum Target {
        /// The scroll view this view's content scrolls inside.
        case enclosingScrollView
        /// The `TextEditor` this view is overlaid on (a sibling, not an ancestor).
        case overlaidTextEditor
    }

    let target: Target

    func makeNSView(context: Context) -> OverlayScrollersView {
        OverlayScrollersView(target: target)
    }

    func updateNSView(_ nsView: OverlayScrollersView, context: Context) {
        nsView.scheduleApply()
    }
}

private final class OverlayScrollersView: NSView {
    private let target: OverlayScrollers.Target
    private var styleObserver: NSObjectProtocol?

    init(target: OverlayScrollers.Target) {
        self.target = target
        super.init(frame: .zero)
        styleObserver = NotificationCenter.default.addObserver(
            forName: NSScroller.preferredScrollerStyleDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.scheduleApply()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        if let styleObserver {
            NotificationCenter.default.removeObserver(styleObserver)
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        scheduleApply()
    }

    /// Deferred: the system re-applies its preferred style after the change notification,
    /// and a sibling `TextEditor` may not be in the hierarchy yet when this view arrives.
    func scheduleApply() {
        DispatchQueue.main.async { [weak self] in
            guard let self, let scrollView = self.resolveScrollView() else { return }
            if scrollView.scrollerStyle != .overlay {
                scrollView.scrollerStyle = .overlay
            }
            scrollView.autohidesScrollers = true
        }
    }

    private func resolveScrollView() -> NSScrollView? {
        switch target {
        case .enclosingScrollView:
            return enclosingScrollView
        case .overlaidTextEditor:
            guard let container = window?.contentView else { return nil }
            let ownFrame = convert(bounds, to: nil)
            return Self.textScrollViews(in: container).first {
                $0.convert($0.bounds, to: nil).intersects(ownFrame)
            }
        }
    }

    private static func textScrollViews(in view: NSView) -> [NSScrollView] {
        view.subviews.flatMap { subview -> [NSScrollView] in
            if let scrollView = subview as? NSScrollView, scrollView.documentView is NSTextView {
                return [scrollView]
            }
            return textScrollViews(in: subview)
        }
    }
}

private struct ThemeWindowThumbnail: View {
    let isDark: Bool

    var body: some View {
        let appearance = isDark ? "Dark" : "Light"

        ZStack(alignment: .topLeading) {
            artwork("ThemeThumbnail\(appearance)Background")

            HStack {
                Image(systemName: "applelogo")
                    .symbolRasterSize(6)
                    .accessibilityHidden(true)
                    .foregroundColor(isDark ? .white : .black)
                    .opacity(0.8)
                Spacer()
            }
            .padding(.horizontal, 4)
            .frame(height: 8)
            .background(.ultraThinMaterial)

            artwork("ThemeThumbnail\(appearance)Back")

            RoundedRectangle(cornerRadius: 2, style: .continuous)
                .fill(Color.accentColor)
                .frame(width: 36.2, height: 6)
                .offset(x: 10.46, y: 18.6)

            artwork("ThemeThumbnail\(appearance)Front")
        }
        .clipShape(RoundedRectangle(cornerRadius: ThemePickerRow.thumbnailCornerRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: ThemePickerRow.thumbnailCornerRadius, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.1), lineWidth: 1)
        )
        .accessibilityHidden(true)
    }

    private func artwork(_ name: String) -> some View {
        Image(decorative: name, bundle: .main)
            .resizable()
            .frame(width: 68, height: 44)
    }
}

struct ThemePickerRow: View {
    let selectedMode: String
    let onSelect: (AppearanceMode) -> Void

    static let thumbnailCornerRadius: CGFloat = 6
    private let thumbWidth: CGFloat = 68
    private let thumbHeight: CGFloat = 44
    private let ringWidth: CGFloat = 3

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Text(String(localized: "settings.app.theme", defaultValue: "Theme"))
                .font(.body)
                .frame(maxWidth: .infinity, alignment: .leading)

            HStack(alignment: .top, spacing: 12) {
                ForEach(AppearanceMode.visibleCases) { mode in
                    let isSelected = selectedMode == mode.rawValue
                    Button {
                        onSelect(mode)
                    } label: {
                        VStack(spacing: 4) {
                            thumbnail(for: mode)
                                .frame(width: thumbWidth, height: thumbHeight)
                                .padding(ringWidth)
                                .overlay(
                                    RoundedRectangle(
                                        cornerRadius: Self.thumbnailCornerRadius + ringWidth,
                                        style: .continuous
                                    )
                                    .strokeBorder(isSelected ? Color.accentColor : Color.clear, lineWidth: ringWidth)
                                )

                            Text(mode.displayName)
                                .font(.subheadline)
                                .fontWeight(isSelected ? .semibold : .regular)
                                .foregroundStyle(isSelected ? .primary : .secondary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .focusable(false)
                    .accessibilityLabel(mode.displayName)
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
            }
            .layoutPriority(1)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func thumbnail(for mode: AppearanceMode) -> some View {
        if mode == .system {
            ZStack {
                ThemeWindowThumbnail(isDark: false)
                    .mask(
                        GeometryReader { geo in
                            Rectangle()
                                .frame(width: geo.size.width / 2, height: geo.size.height)
                                .position(x: geo.size.width / 4, y: geo.size.height / 2)
                        }
                    )
                ThemeWindowThumbnail(isDark: true)
                    .mask(
                        GeometryReader { geo in
                            Rectangle()
                                .frame(width: geo.size.width / 2, height: geo.size.height)
                                .position(x: geo.size.width * 0.75, y: geo.size.height / 2)
                        }
                    )
                GeometryReader { geo in
                    Rectangle()
                        .fill(Color.primary.opacity(0.15))
                        .frame(width: 1, height: geo.size.height)
                        .position(x: geo.size.width / 2, y: geo.size.height / 2)
                }
            }
        } else {
            ThemeWindowThumbnail(isDark: mode == .dark)
        }
    }
}

private struct ShortcutSettingRow: View {
    let action: KeyboardShortcutSettings.Action
    @State private var shortcut: StoredShortcut

    init(action: KeyboardShortcutSettings.Action) {
        self.action = action
        _shortcut = State(initialValue: KeyboardShortcutSettings.shortcut(for: action))
    }

    var body: some View {
        KeyboardShortcutRecorder(
            label: action.label,
            subtitle: KeyboardShortcutSettings.settingsFileManagedSubtitle(for: action),
            shortcut: $shortcut,
            displayString: { action.displayedShortcutString(for: $0) },
            transformRecordedShortcut: { action.normalizedRecordedShortcut($0) },
            isDisabled: KeyboardShortcutSettings.isManagedBySettingsFile(action)
        )
            .onChange(of: shortcut) { _, newValue in
                KeyboardShortcutSettings.setShortcut(newValue, for: action)
            }
            .onReceive(NotificationCenter.default.publisher(for: KeyboardShortcutSettings.didChangeNotification)) { _ in
                let latest = KeyboardShortcutSettings.shortcut(for: action)
                if latest != shortcut {
                    shortcut = latest
                }
            }
    }
}

struct SettingsRootView: View {
    @StateObject private var tabToolbar = SettingsTabToolbarController()

    var body: some View {
        SettingsView(tabToolbar: tabToolbar)
            .background(WindowAccessor { window in
                configureSettingsWindow(window)
            })
    }

    private func configureSettingsWindow(_ window: NSWindow) {
        window.identifier = NSUserInterfaceItemIdentifier("programa.settings")
        applyCurrentSettingsWindowStyle(to: window)
        tabToolbar.install(on: window)

        let accessories = window.titlebarAccessoryViewControllers
        for index in accessories.indices.reversed() {
            guard let identifier = accessories[index].view.identifier?.rawValue else { continue }
            guard identifier.hasPrefix("programa.") else { continue }
            window.removeTitlebarAccessoryViewController(at: index)
        }
    }

    private func applyCurrentSettingsWindowStyle(to window: NSWindow) {
        SettingsAboutTitlebarStyleStore.shared.applyCurrentOptions(to: window, for: .settings)
    }
}
