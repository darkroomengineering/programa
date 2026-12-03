import AppKit
import SwiftUI

struct SettingsAppearancePane: View {
    @AppStorage(AppearanceSettings.appearanceModeKey) private var appearanceMode = AppearanceSettings.defaultMode.rawValue
    @AppStorage(WorkspacePresentationModeSettings.modeKey)
    private var workspacePresentationMode = WorkspacePresentationModeSettings.defaultMode.rawValue
    @AppStorage(SidebarAppearanceKeys.showClaudeQuota) private var showClaudeQuota = true

    private var minimalModeBinding: Binding<Bool> {
        Binding(
            get: { WorkspacePresentationModeSettings.mode(for: workspacePresentationMode) == .minimal },
            set: { isMinimal in
                workspacePresentationMode = isMinimal
                    ? WorkspacePresentationModeSettings.Mode.minimal.rawValue
                    : WorkspacePresentationModeSettings.Mode.standard.rawValue
                SettingsWindowController.shared.preserveFocusAfterPreferenceMutation()
            }
        )
    }

    var body: some View {
        SettingsForm {
            Section {
                LabeledContent {
                    ThemePicker(selectedMode: appearanceMode) { mode in
                        appearanceMode = mode.rawValue
                    }
                } label: {
                    SettingsItem.appearance.label
                }
                .settingsRow(.appearance)

                Toggle(isOn: minimalModeBinding) { SettingsItem.minimalMode.label }
                    .accessibilityIdentifier("SettingsMinimalModeToggle")
                    .settingsRow(.minimalMode)
            }

            Section {
                Toggle(isOn: $showClaudeQuota) { SettingsItem.showClaudeQuota.label }
                    .settingsRow(.showClaudeQuota)
            } header: {
                Text(String(localized: "settings.section.sidebar", defaultValue: "Sidebar"))
            }
        }
    }
}
