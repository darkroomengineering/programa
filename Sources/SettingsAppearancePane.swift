import AppKit
import SwiftUI

struct SettingsAppearancePane: View {
    @AppStorage(AppearanceSettings.appearanceModeKey) private var appearanceMode = AppearanceSettings.defaultMode.rawValue
    @AppStorage(WorkspacePresentationModeSettings.modeKey)
    private var workspacePresentationMode = WorkspacePresentationModeSettings.defaultMode.rawValue
    @AppStorage(SidebarAppearanceKeys.showClaudeQuota) private var showClaudeQuota = true
    @AppStorage(SidebarActiveTabIndicatorSettings.styleKey)
    private var activeTabIndicatorStyle = SidebarActiveTabIndicatorSettings.defaultStyle.rawValue
    @AppStorage(SidebarAppearanceKeys.selectionColorHex) private var selectionColorHex: String?
    @AppStorage(SidebarAppearanceKeys.notificationBadgeColorHex) private var notificationBadgeColorHex: String?
    @AppStorage(ShortcutHintDebugSettings.alwaysShowHintsKey)
    private var alwaysShowShortcutHints = ShortcutHintDebugSettings.defaultAlwaysShowHints
    @AppStorage(SidebarAppearanceKeys.matchTerminalBackground) private var matchTerminalBackground = false
    @AppStorage(SidebarAppearanceKeys.tintHex) private var sidebarTintHex = SidebarTintDefaults.hex
    @AppStorage(SidebarAppearanceKeys.tintOpacity) private var sidebarTintOpacity = SidebarTintDefaults.opacity
    @AppStorage(SidebarAppearanceKeys.tintHexLight) private var sidebarTintHexLight: String?
    @AppStorage(SidebarAppearanceKeys.tintHexDark) private var sidebarTintHexDark: String?
    @AppStorage(ProgramaGlassSettings.windowEnabledKey) private var windowGlassEnabled = false
    @AppStorage(ProgramaGlassSettings.tabBarEnabledKey) private var tabBarGlassEnabled = false
    @AppStorage(ProgramaGlassSettings.overlaysEnabledKey) private var overlayGlassEnabled = false
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorScheme) private var colorScheme
    @State private var isFallbackTintExpanded = false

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

    private var activeTabIndicatorBinding: Binding<String> {
        Binding(
            get: { SidebarActiveTabIndicatorSettings.resolvedStyle(rawValue: activeTabIndicatorStyle).rawValue },
            set: { activeTabIndicatorStyle = $0 }
        )
    }

    /// The sidebar background rows only matter where `SidebarSurface` draws its own backdrop:
    /// without system glass (macOS 14 and 15), or with Reduce Transparency on.
    private var sidebarBackgroundApplies: Bool {
        !WindowGlassEffect.isAvailable || reduceTransparency
    }

    /// `SidebarSurface` draws the light or dark tint from the Ghostty config instead of the base
    /// tint when the config sets one for the current color scheme.
    private var sidebarTintOverridden: Bool {
        (colorScheme == .dark ? sidebarTintHexDark : sidebarTintHexLight) != nil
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

                Picker(selection: activeTabIndicatorBinding) {
                    ForEach(SidebarActiveTabIndicatorStyle.allCases) { style in
                        Text(style.displayName).tag(style.rawValue)
                    }
                } label: {
                    SettingsItem.activeTabIndicator.label
                }
                .settingsRow(.activeTabIndicator)

                colorRow(
                    .selectionColor,
                    hex: $selectionColorHex,
                    fallback: programaAccentNSColor(for: colorScheme)
                )
                colorRow(
                    .notificationBadgeColor,
                    hex: $notificationBadgeColorHex,
                    fallback: programaAccentNSColor(for: colorScheme)
                )

                Toggle(isOn: $alwaysShowShortcutHints) { SettingsItem.alwaysShowShortcutHints.label }
                    .settingsRow(.alwaysShowShortcutHints)
            } header: {
                Text(String(localized: "settings.section.sidebar", defaultValue: "Sidebar"))
            }

            if sidebarBackgroundApplies {
                Section {
                    sidebarBackgroundRows
                } header: {
                    Text(String(localized: "settings.section.sidebarBackground", defaultValue: "Sidebar Background"))
                } footer: {
                    Text(String(
                        localized: "settings.section.sidebarBackground.footer",
                        defaultValue: "Used when the sidebar has no system glass: on macOS 14 and 15, or when Reduce Transparency is on."
                    ))
                }
            } else {
                Section {
                    SettingsDisclosureGroup(
                        title: String(localized: "settings.section.sidebarBackgroundFallback", defaultValue: "Fallback Tint (when Liquid Glass is off)"),
                        isExpanded: $isFallbackTintExpanded
                    ) {
                        sidebarBackgroundRows
                            .disabled(true)
                    }
                } header: {
                    Text(String(localized: "settings.section.sidebarBackground", defaultValue: "Sidebar Background"))
                } footer: {
                    Text(String(
                        localized: "settings.section.sidebarBackground.footer",
                        defaultValue: "Used when the sidebar has no system glass: on macOS 14 and 15, or when Reduce Transparency is on."
                    ))
                }
            }

            Section {
                Toggle(isOn: $windowGlassEnabled) { SettingsItem.windowGlass.label }
                    .settingsRow(.windowGlass)
                Toggle(isOn: $tabBarGlassEnabled) { SettingsItem.tabBarGlass.label }
                    .disabled(!WindowGlassEffect.isAvailable)
                    .settingsRow(.tabBarGlass)
                Toggle(isOn: $overlayGlassEnabled) { SettingsItem.overlayGlass.label }
                    .disabled(!WindowGlassEffect.isAvailable)
                    .settingsRow(.overlayGlass)
            } header: {
                Text(String(localized: "settings.section.glass", defaultValue: "Glass"))
            }
        }
    }

    @ViewBuilder
    private var sidebarBackgroundRows: some View {
        Toggle(isOn: $matchTerminalBackground) { SettingsItem.matchTerminalBackground.label }
            .settingsRow(.matchTerminalBackground)

        LabeledContent {
            ColorPicker(
                SettingsItem.sidebarTint.title(),
                selection: Binding(
                    get: { Color(nsColor: NSColor(hex: sidebarTintHex) ?? .black) },
                    set: { sidebarTintHex = NSColor($0).hexString() }
                ),
                supportsOpacity: false
            )
            .labelsHidden()
            .colorWellFocusRing()
        } label: {
            SettingsItem.sidebarTint.label
        }
        .disabled(matchTerminalBackground || sidebarTintOverridden)
        .settingsRow(.sidebarTint)
        if sidebarTintOverridden {
            Text(String(
                localized: "settings.sidebar.tint.overriddenByGhostty",
                defaultValue: "Your Ghostty config sets the sidebar tint for light/dark mode."
            ))
            .font(.callout)
            .foregroundStyle(.secondary)
        }

        LabeledContent {
            HStack(spacing: 8) {
                Slider(value: $sidebarTintOpacity, in: 0...0.7)
                    .frame(width: 140)
                    .accessibilityLabel(SettingsItem.sidebarTintOpacity.title())
                Text(sidebarTintOpacity.formatted(.percent.precision(.fractionLength(0))))
                    .monospacedDigit()
                    .frame(width: 40, alignment: .trailing)
            }
        } label: {
            SettingsItem.sidebarTintOpacity.label
        }
        .disabled(matchTerminalBackground)
        .settingsRow(.sidebarTintOpacity)
    }

    /// A color well for an optional hex preference, with a button that returns it to the default.
    private func colorRow(_ item: SettingsItem, hex: Binding<String?>, fallback: NSColor) -> some View {
        LabeledContent {
            HStack(spacing: 8) {
                if hex.wrappedValue != nil {
                    Button(String(localized: "settings.color.useDefault", defaultValue: "Use Default")) {
                        hex.wrappedValue = nil
                    }
                    .accessibilityLabel(String(
                        format: String(localized: "settings.color.useDefaultFor", defaultValue: "Use the default %@"),
                        item.title()
                    ))
                }
                ColorPicker(
                    item.title(),
                    selection: Binding(
                        get: { Color(nsColor: hex.wrappedValue.flatMap { NSColor(hex: $0) } ?? fallback) },
                        set: { hex.wrappedValue = NSColor($0).hexString() }
                    ),
                    supportsOpacity: false
                )
                .labelsHidden()
                .colorWellFocusRing()
            }
        } label: {
            item.label
        }
        .settingsRow(item)
    }
}
