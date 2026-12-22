import AppKit
import SwiftUI

// MARK: - Agents

struct SettingsAgentsPane: View {
    @AppStorage(ClaudeCodeIntegrationSettings.hooksEnabledKey)
    private var claudeCodeHooksEnabled = ClaudeCodeIntegrationSettings.defaultHooksEnabled
    @AppStorage(ClaudeCodeIntegrationSettings.teamsByDefaultKey)
    private var claudeTeamsByDefault = ClaudeCodeIntegrationSettings.defaultTeamsByDefault
    @AppStorage(AgentAutoResumeSettings.autoResumeAgentsKey)
    private var autoResumeAgents = AgentAutoResumeSettings.defaultAutoResumeAgents
    @AppStorage(AgentAutoResumeSettings.resumeAfterRestoreKey)
    private var resumeAgentsAfterRestore = AgentAutoResumeSettings.defaultResumeAfterRestore
    @AppStorage(LeftoverProcessReaperSettings.reapLeftoverAgentProcessesKey)
    private var reapLeftoverAgentProcesses = LeftoverProcessReaperSettings.defaultReapLeftoverAgentProcesses
    @AppStorage(KeepAwakeSettings.keepAwakeKey)
    private var keepMacAwake = KeepAwakeSettings.defaultKeepAwake
    @AppStorage(AgentScreenDetectionSettings.enabledKey)
    private var agentScreenDetectionEnabled = AgentScreenDetectionSettings.defaultEnabled
    @AppStorage(DraftGuardSettings.enabledKey) private var holdAgentTextWhileTyping = DraftGuardSettings.defaultEnabled
    @AppStorage(ApprovalGuardSettings.enabledKey) private var protectApprovalPrompts = ApprovalGuardSettings.defaultEnabled
    @AppStorage(GlobalChatPersona.settingsKey) private var globalChatPersona: GlobalChatPersona = .defaultValue
    @AppStorage(GlobalChatIdentity.nameKey) private var globalChatName = GlobalChatIdentity.defaultName
    @AppStorage(GlobalChatIdentity.emojiKey) private var globalChatEmoji = GlobalChatIdentity.defaultEmoji
    @AppStorage(GlobalChatAutopilot.enabledKey) private var globalChatAutoApprove = GlobalChatAutopilot.defaultEnabled
    @EnvironmentObject private var fileStatus: SettingsFileStatusModel

    var body: some View {
        SettingsForm {
            Section {
                Toggle(isOn: $claudeCodeHooksEnabled) { SettingsItem.claudeCodeIntegration.label }
                    .accessibilityIdentifier("SettingsClaudeCodeHooksToggle")
                    .settingsRow(.claudeCodeIntegration)
                Toggle(isOn: $claudeTeamsByDefault) { SettingsItem.claudeTeamsByDefault.label }
                    .accessibilityIdentifier("SettingsClaudeTeamsByDefaultToggle")
                    .settingsRow(.claudeTeamsByDefault)
                Toggle(isOn: $autoResumeAgents) { SettingsItem.autoResumeAgents.label }
                    .settingsRow(.autoResumeAgents)
                Toggle(isOn: $resumeAgentsAfterRestore) { SettingsItem.resumeAgentsAfterRestore.label }
                    .disabled(!autoResumeAgents)
                    .settingsRow(.resumeAgentsAfterRestore)
                Toggle(isOn: $reapLeftoverAgentProcesses) { SettingsItem.reapLeftoverAgentProcesses.label }
                    .settingsRow(.reapLeftoverAgentProcesses)
                Toggle(isOn: $keepMacAwake) { SettingsItem.keepMacAwake.label }
                    .settingsRow(.keepMacAwake)
                Toggle(isOn: $agentScreenDetectionEnabled) { SettingsItem.agentScreenDetection.label }
                    .accessibilityIdentifier("SettingsAgentScreenDetectionToggle")
                    .settingsRow(.agentScreenDetection)
            } header: {
                Text(String(localized: "settings.section.agentSessions", defaultValue: "Sessions & Tracking"))
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(String(localized: "settings.automation.claudeCode.note", defaultValue: "When enabled, Programa wraps the claude command to inject session tracking and notification hooks. Disable if you prefer to manage Claude Code hooks yourself."))
                    Text(String(localized: "settings.automation.agentScreenDetection.note", defaultValue: "Applies to agents such as Gemini CLI and GitHub Copilot CLI that have no installed hooks. A hooks-managed session (Claude Code, Codex, OpenCode) always takes priority over this."))
                }
            }

            Section {
                Toggle(isOn: $holdAgentTextWhileTyping) { SettingsItem.holdAgentTextWhileTyping.label }
                    .accessibilityIdentifier("SettingsHoldAgentTextToggle")
                    .settingsRow(.holdAgentTextWhileTyping)
                Toggle(isOn: $protectApprovalPrompts) { SettingsItem.protectApprovalPrompts.label }
                    .accessibilityIdentifier("SettingsProtectApprovalPromptsToggle")
                    .settingsRow(.protectApprovalPrompts)
            } header: {
                Text(String(localized: "settings.section.agentSafety", defaultValue: "Safety"))
            }

            Section {
                Picker(selection: $globalChatPersona) {
                    ForEach(GlobalChatPersona.allCases, id: \.self) { persona in
                        Text(persona.title).tag(persona)
                    }
                } label: {
                    SettingsItem.globalChatPersona.label
                }
                .accessibilityIdentifier("SettingsGlobalChatPersona")
                .settingsRow(.globalChatPersona)

                LabeledContent {
                    HStack(spacing: 6) {
                        TextField(String(localized: "settings.globalChat.emoji", defaultValue: "Emoji"), text: $globalChatEmoji)
                            .labelsHidden()
                            .textFieldStyle(.roundedBorder)
                            .multilineTextAlignment(.center)
                            .frame(width: 44)
                            .disabled(fileStatus.isManaged(.globalChatEmoji))
                            .accessibilityIdentifier("SettingsGlobalChatEmoji")
                        TextField(
                            String(localized: "settings.globalChat.name", defaultValue: "Name"),
                            text: $globalChatName,
                            prompt: Text(verbatim: GlobalChatIdentity.defaultName)
                        )
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 160)
                        .disabled(fileStatus.isManaged(.globalChatName))
                        .accessibilityIdentifier("SettingsGlobalChatName")
                    }
                } label: {
                    SettingsItem.globalChatIdentity.label
                }
                .settingsRow(.globalChatIdentity, disablesRow: false)

                Toggle(isOn: $globalChatAutoApprove) { SettingsItem.globalChatAutoApprove.label }
                    .accessibilityIdentifier("SettingsGlobalChatAutoApproveToggle")
                    .settingsRow(.globalChatAutoApprove)
            } header: {
                Text(String(localized: "settings.section.globalChat", defaultValue: "Global Chat"))
            }
        }
    }
}

// MARK: - Integrations

struct SettingsIntegrationsPane: View {
    @State private var isAdvancedSetupExpanded = false

    var body: some View {
        SettingsForm {
            SettingsDarkroomApps()
            MobileChatCompanionSettings()

            Section {
                SettingsDisclosureGroup(
                    title: SettingsItem.installIntegrations.title(),
                    subtitle: SettingsItem.installIntegrations.help(),
                    anchor: SettingsItem.installIntegrations.rawValue,
                    isExpanded: $isAdvancedSetupExpanded
                ) {
                    installer("Claude Code", actionLabel: String(localized: "integration.installClaude", defaultValue: "Install Claude Code Integration…")) {
                        $0.openClaudeIntegrationInstaller(debugSource: "settings.installClaudeIntegration")
                    }
                    installer("Codex", actionLabel: String(localized: "integration.installCodex", defaultValue: "Install Codex Integration…")) {
                        $0.openCodexIntegrationInstaller(debugSource: "settings.installCodexIntegration")
                    }
                    installer("OpenCode", actionLabel: String(localized: "integration.installOpenCode", defaultValue: "Install OpenCode Integration…")) {
                        $0.openOpenCodeIntegrationInstaller(debugSource: "settings.installOpenCodeIntegration")
                    }
                    installer(
                        "Browsee MCP",
                        actionLabel: String(localized: "settings.apps.browsee.registrationLabel", defaultValue: "Review Browsee MCP registrations"),
                        buttonTitle: String(localized: "settings.apps.browsee.registration", defaultValue: "Review registration…")
                    ) {
                        $0.openBrowseeMCPRegistrationStatus(debugSource: "settings.reviewBrowseeMCP")
                    }
                }
            }
        }
    }

    private func installer(
        _ name: String,
        actionLabel: String,
        buttonTitle: String = String(localized: "settings.integrations.install", defaultValue: "Install…"),
        action: @escaping (AppDelegate) -> UUID?
    ) -> some View {
        LabeledContent {
            Button(buttonTitle) {
                guard let delegate = AppDelegate.shared, let workspaceID = action(delegate),
                      let window = delegate.mainWindowContainingWorkspace(workspaceID) else { return }
                delegate.bringToFront(window)
            }
            .accessibilityLabel(actionLabel)
        } label: {
            Text(verbatim: name)
        }
    }
}
