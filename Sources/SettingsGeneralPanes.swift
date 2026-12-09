import AppKit
import SwiftUI
import Bonsplit

// MARK: - General

struct SettingsGeneralPane: View {
    @AppStorage(WorkspacePlacementSettings.placementKey)
    private var newWorkspacePlacement = WorkspacePlacementSettings.defaultPlacement.rawValue
    @AppStorage(MenuBarExtraSettings.showInMenuBarKey) private var showMenuBarExtra = MenuBarExtraSettings.defaultShowInMenuBar
    @AppStorage(QuitWarningSettings.warnBeforeQuitKey) private var warnBeforeQuit = QuitWarningSettings.defaultWarnBeforeQuit
    @AppStorage(LastPaneCloseWarningSettings.confirmCloseLastPaneKey)
    private var confirmCloseLastPane = LastPaneCloseWarningSettings.defaultConfirmCloseLastPane
    @AppStorage(CommandPaletteSwitcherSearchSettings.searchAllSurfacesKey)
    private var commandPaletteSearchAllSurfaces = CommandPaletteSwitcherSearchSettings.defaultSearchAllSurfaces
    @AppStorage(ReviewDiffRendererSettings.rendererKey)
    private var reviewDiffRenderer = ReviewDiffRendererSettings.defaultRenderer.rawValue
    @AppStorage(ReviewPanelSettings.key)
    private var reviewPanel = ReviewPanelSettings.defaultOpens.rawValue
    @State private var isConfirmingReset = false
    @State private var resetFailure: String?

    var body: some View {
        SettingsForm {
            Section {
                LabeledContent {
                    Button(String(localized: "settings.app.settingsFile.open", defaultValue: "Open")) {
                        openProgramaSettingsFileInTextEdit()
                    }
                    .accessibilityLabel(
                        String(localized: "settings.app.settingsFile.openButton", defaultValue: "Open settings.json")
                    )
                    .accessibilityIdentifier("SettingsFileOpenButton")
                } label: {
                    Text(SettingsItem.settingsFile.title())
                    Text(KeyboardShortcutSettings.settingsFileStore.settingsFileDisplayPath())
                }
                .settingsRow(.settingsFile)
            } header: {
                Text(String(localized: "settings.section.configuration", defaultValue: "Configuration"))
            } footer: {
                Text(SettingsItem.settingsFile.help())
            }

            Section {
                Picker(selection: $newWorkspacePlacement) {
                    ForEach(NewWorkspacePlacement.allCases) { placement in
                        Text(placement.displayName).tag(placement.rawValue)
                    }
                } label: {
                    SettingsItem.newWorkspacePlacement.label
                }
                .settingsRow(.newWorkspacePlacement)

                Toggle(isOn: $showMenuBarExtra) { SettingsItem.showInMenuBar.label }
                    .settingsRow(.showInMenuBar)

                Toggle(isOn: $warnBeforeQuit) { SettingsItem.warnBeforeQuit.label }
                    .settingsRow(.warnBeforeQuit)

                Toggle(isOn: $confirmCloseLastPane) { SettingsItem.confirmCloseLastPane.label }
                    .settingsRow(.confirmCloseLastPane)

                Toggle(isOn: $commandPaletteSearchAllSurfaces) { SettingsItem.commandPaletteSearchesAllSurfaces.label }
                    .accessibilityIdentifier("CommandPaletteSearchAllSurfacesToggle")
                    .settingsRow(.commandPaletteSearchesAllSurfaces)

                Picker(selection: $reviewDiffRenderer) {
                    ForEach(ReviewDiffRendererSettings.Renderer.allCases, id: \.rawValue) { renderer in
                        Text(renderer.displayName).tag(renderer.rawValue)
                    }
                } label: {
                    SettingsItem.reviewDiffRenderer.label
                }
                .settingsRow(.reviewDiffRenderer)

                Picker(selection: $reviewPanel) {
                    ForEach(ReviewPanelSettings.Opens.allCases, id: \.rawValue) { opens in
                        Text(opens.displayName).tag(opens.rawValue)
                    }
                } label: {
                    SettingsItem.reviewPanel.label
                }
                .settingsRow(.reviewPanel)
            } header: {
                Text(String(localized: "settings.section.windowsAndReview", defaultValue: "Windows & Review"))
            }

            ExternalAppAllowlistSettingsSection()

            Section {
                LabeledContent {
                    Button(String(localized: "settings.reset.resetAllButton", defaultValue: "Reset…"), role: .destructive) {
                        isConfirmingReset = true
                    }
                    .accessibilityLabel(SettingsItem.resetAll.title())
                } label: {
                    SettingsItem.resetAll.label
                }
                .settingsRow(.resetAll)
            }
        }
        .alert(
            String(localized: "settings.reset.confirm.title", defaultValue: "Reset all settings?"),
            isPresented: $isConfirmingReset
        ) {
            Button(String(localized: "settings.reset.confirm.reset", defaultValue: "Reset All Settings"), role: .destructive) {
                resetFailure = SettingsReset.resetAll()
            }
            Button(String(localized: "settings.reset.confirm.cancel", defaultValue: "Cancel"), role: .cancel) {}
        } message: {
            Text(String(
                localized: "settings.reset.confirm.message",
                defaultValue: "Every setting in this window returns to its default, including keyboard shortcuts, workspace and folder colors, and the terminal theme and font. Apps allowed to open links, trusted directories, the socket password, and your iPhone pairing and task access are kept. Values set in settings.json stay in effect."
            ))
        }
        .alert(
            String(localized: "settings.reset.failed.title", defaultValue: "The terminal theme and font could not be reset"),
            isPresented: Binding(get: { resetFailure != nil }, set: { if !$0 { resetFailure = nil } })
        ) {
            Button(String(localized: "alert.ok", defaultValue: "OK"), role: .cancel) {}
        } message: {
            Text(resetFailure ?? "")
        }
    }
}

/// Reset All Settings. Leaves the link allowlist, trusted directories, the socket password and
/// the iPhone pairing and task access alone, as the confirmation says; settings.json reapplies anything it sets.
@MainActor
enum SettingsReset {
    /// Returns the error message when the terminal theme and font could not be cleared.
    @discardableResult
    static func resetAll(defaults: UserDefaults = .standard) -> String? {
        let values: [String: Any] = [
            AppearanceSettings.appearanceModeKey: AppearanceSettings.defaultMode.rawValue,
            SocketControlSettings.appStorageKey: SocketControlSettings.defaultMode.rawValue,
            ClaudeCodeIntegrationSettings.hooksEnabledKey: ClaudeCodeIntegrationSettings.defaultHooksEnabled,
            ClaudeCodeIntegrationSettings.teamsByDefaultKey: ClaudeCodeIntegrationSettings.defaultTeamsByDefault,
            AgentScreenDetectionSettings.enabledKey: AgentScreenDetectionSettings.defaultEnabled,
            GlobalChatPersona.settingsKey: GlobalChatPersona.defaultValue.rawValue,
            GlobalChatIdentity.nameKey: GlobalChatIdentity.defaultName,
            GlobalChatIdentity.emojiKey: GlobalChatIdentity.defaultEmoji,
            GlobalChatAutopilot.enabledKey: GlobalChatAutopilot.defaultEnabled,
            DraftGuardSettings.enabledKey: DraftGuardSettings.defaultEnabled,
            ApprovalGuardSettings.enabledKey: ApprovalGuardSettings.defaultEnabled,
            NotificationSoundSettings.key: NotificationSoundSettings.defaultValue,
            ProviderUsageWarningSettings.enabledKey: ProviderUsageWarningSettings.defaultEnabled,
            MenuBarExtraSettings.showInMenuBarKey: MenuBarExtraSettings.defaultShowInMenuBar,
            QuitWarningSettings.warnBeforeQuitKey: QuitWarningSettings.defaultWarnBeforeQuit,
            LastPaneCloseWarningSettings.confirmCloseLastPaneKey: LastPaneCloseWarningSettings.defaultConfirmCloseLastPane,
            AgentAutoResumeSettings.autoResumeAgentsKey: AgentAutoResumeSettings.defaultAutoResumeAgents,
            LeftoverProcessReaperSettings.reapLeftoverAgentProcessesKey: LeftoverProcessReaperSettings.defaultReapLeftoverAgentProcesses,
            KeepAwakeSettings.keepAwakeKey: KeepAwakeSettings.defaultKeepAwake,
            CommandPaletteSwitcherSearchSettings.searchAllSurfacesKey: CommandPaletteSwitcherSearchSettings.defaultSearchAllSurfaces,
            ReviewDiffRendererSettings.rendererKey: ReviewDiffRendererSettings.defaultRenderer.rawValue,
            ReviewPanelSettings.key: ReviewPanelSettings.defaultOpens.rawValue,
            ShortcutHintDebugSettings.alwaysShowHintsKey: ShortcutHintDebugSettings.defaultAlwaysShowHints,
            WorkspacePlacementSettings.placementKey: WorkspacePlacementSettings.defaultPlacement.rawValue,
            WorkspacePresentationModeSettings.modeKey: WorkspacePresentationModeSettings.defaultMode.rawValue,
            SidebarActiveTabIndicatorSettings.styleKey: SidebarActiveTabIndicatorSettings.defaultStyle.rawValue,
            SidebarAppearanceKeys.tintHex: SidebarTintDefaults.hex,
            SidebarAppearanceKeys.tintOpacity: SidebarTintDefaults.opacity,
            SidebarAppearanceKeys.matchTerminalBackground: false,
            SidebarAppearanceKeys.showClaudeQuota: true,
        ]
        for (key, value) in values {
            defaults.set(value, forKey: key)
        }
        // Optional values fall back to their default when absent; the glass keys fall back to the
        // platform defaults `ProgramaGlassSettings.registerPlatformDefaults` registers.
        for key in [
            SidebarAppearanceKeys.selectionColorHex,
            SidebarAppearanceKeys.notificationBadgeColorHex,
            SidebarAppearanceKeys.tintHexLight,
            SidebarAppearanceKeys.tintHexDark,
            ProgramaGlassSettings.windowEnabledKey,
            ProgramaGlassSettings.tabBarEnabledKey,
            ProgramaGlassSettings.overlaysEnabledKey,
        ] {
            defaults.removeObject(forKey: key)
        }
        ScrollbackPersistenceSettings.setEnabled(ScrollbackPersistenceSettings.defaultPersistScrollback)
        StorageSettingsSection.resetToDefaults(defaults: defaults)
        let themeModel = TerminalThemeSettingsModel()
        themeModel.clearManagedOverride()
        KeyboardShortcutSettings.resetAll()
        WorkspaceTabColorSettings.reset()
        WorkspaceTabColorSettings.resetRememberedFolderColors()
        return themeModel.errorMessage
    }
}

/// UserDefaults keys of the sidebar appearance settings that have no settings enum of their own.
enum SidebarAppearanceKeys {
    static let tintHex = "sidebarTintHex"
    static let tintHexLight = "sidebarTintHexLight"
    static let tintHexDark = "sidebarTintHexDark"
    static let tintOpacity = "sidebarTintOpacity"
    static let matchTerminalBackground = "sidebarMatchTerminalBackground"
    static let showClaudeQuota = "sidebarShowClaudeQuota"
    static let selectionColorHex = "sidebarSelectionColorHex"
    static let notificationBadgeColorHex = "sidebarNotificationBadgeColorHex"
}

// MARK: - Terminal

struct SettingsTerminalPane: View {
    @StateObject private var model = TerminalThemeSettingsModel()
    @AppStorage(ScrollbackPersistenceSettings.persistScrollbackKey)
    private var persistScrollback = ScrollbackPersistenceSettings.defaultPersistScrollback
    @AppStorage(ScrollbackPersistenceSettings.failureKey) private var scrollbackFailure: String?
    @AppStorage(FocusFollowsMouseSettings.focusFollowsMouseKey)
    private var focusFollowsMouse = FocusFollowsMouseSettings.defaultFocusFollowsMouse

    var body: some View {
        SettingsForm {
            Section {
                LabeledContent {
                    TerminalThemePopUp(
                        themeNames: model.themeNames,
                        selection: model.lightTheme,
                        label: SettingsItem.lightTheme.title(),
                        accessibilityID: "TerminalLightThemePicker",
                        onSelect: model.selectLightTheme
                    )
                    .fixedSize()
                } label: {
                    SettingsItem.lightTheme.label
                }
                .settingsRow(.lightTheme)

                LabeledContent {
                    TerminalThemePopUp(
                        themeNames: model.themeNames,
                        selection: model.darkTheme,
                        label: SettingsItem.darkTheme.title(),
                        accessibilityID: "TerminalDarkThemePicker",
                        onSelect: model.selectDarkTheme
                    )
                    .fixedSize()
                } label: {
                    SettingsItem.darkTheme.label
                }
                .settingsRow(.darkTheme)

                LabeledContent {
                    HStack(spacing: 6) {
                        TextField(
                            String(localized: "settings.terminalFont.family", defaultValue: "Font Family"),
                            text: Binding(get: { model.fontFamily }, set: { model.setFontFamily($0) }),
                            prompt: Text(String(localized: "settings.terminalFont.familyPlaceholder", defaultValue: "System Default"))
                        )
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 160)
                        TextField(
                            String(localized: "settings.terminalFont.size", defaultValue: "Font Size"),
                            value: Binding<Double?>(
                                get: { model.fontSize > 0 ? model.fontSize : nil },
                                set: { model.setFontSize($0 ?? 0) }
                            ),
                            format: .number,
                            prompt: Text(TerminalThemeSettingsModel.ghosttyDefaultFontSize.formatted())
                        )
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .multilineTextAlignment(.trailing)
                        .frame(width: 48)
                    }
                } label: {
                    SettingsItem.font.label
                }
                .settingsRow(.font)

                if let errorMessage = model.errorMessage {
                    SettingsStatusLabel(errorMessage, severity: .error)
                }
            }

            Section {
                Toggle(isOn: Binding(
                    get: { persistScrollback },
                    set: { ScrollbackPersistenceSettings.setEnabled($0) }
                )) {
                    SettingsItem.saveScrollbackOnQuit.label
                }
                .settingsRow(.saveScrollbackOnQuit)

                Toggle(isOn: $focusFollowsMouse) {
                    SettingsItem.focusFollowsMouse.label
                }
                .settingsRow(.focusFollowsMouse)

                if scrollbackFailure != nil {
                    LabeledContent {
                        Button(String(localized: "settings.app.persistScrollback.retry", defaultValue: "Retry")) {
                            ScrollbackPersistenceSettings.retry()
                        }
                    } label: {
                        SettingsStatusLabel(
                            String(
                                localized: "settings.app.persistScrollback.failed",
                                defaultValue: "Scrollback privacy could not be fully applied. Some older sessions may still write terminal output to disk."
                            ),
                            severity: .warning
                        )
                    }
                }
            }
        }
    }
}

// MARK: - Notifications

struct SettingsNotificationsPane: View {
    @ObservedObject private var notificationStore = TerminalNotificationStore.shared
    @AppStorage(NotificationSoundSettings.key) private var notificationSound = NotificationSoundSettings.defaultValue
    @AppStorage(ProviderUsageWarningSettings.enabledKey)
    private var usageWarningEnabled = ProviderUsageWarningSettings.defaultEnabled

    var body: some View {
        SettingsForm {
            Section {
                LabeledContent {
                    HStack(spacing: 8) {
                        Text(notificationStore.authorizationState.statusLabel)
                            .foregroundStyle(notificationStore.authorizationState.statusColor)
                        Button(notificationStore.authorizationState.permissionActionTitle) {
#if DEBUG
                            dlog("notification.ui enableTapped state=\(notificationStore.authorizationState.statusLabel)")
#endif
                            notificationStore.performPermissionAction()
                        }
                    }
                } label: {
                    SettingsItem.desktopNotifications.label
                }
                .settingsRow(.desktopNotifications)

                LabeledContent {
                    HStack(spacing: 6) {
                        Picker(SettingsItem.notificationSound.title(), selection: $notificationSound) {
                            ForEach(NotificationSoundSettings.systemSounds, id: \.value) { sound in
                                Text(sound.label).tag(sound.value)
                            }
                        }
                        .labelsHidden()
                        .fixedSize()
                        Button {
                            NotificationSoundSettings.previewSound(value: notificationSound)
                        } label: {
                            Image(systemName: "play.fill")
                        }
                        .disabled(notificationSound == "none")
                        .help(String(localized: "settings.notifications.sound.preview", defaultValue: "Play Sound"))
                        .accessibilityLabel(String(localized: "settings.notifications.sound.preview", defaultValue: "Play Sound"))
                    }
                } label: {
                    SettingsItem.notificationSound.label
                }
                .settingsRow(.notificationSound)

                Toggle(isOn: $usageWarningEnabled) { SettingsItem.usageWarning.label }
                    .settingsRow(.usageWarning)
            }
        }
        .onAppear {
            notificationStore.refreshAuthorizationStatus()
        }
    }
}
