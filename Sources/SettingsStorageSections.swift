import AppKit
import SwiftUI

/// General > Links: the apps the external-open prompt was told to always allow, each revocable.
struct ExternalAppAllowlistSettingsSection: View {
    /// Observed so the list refreshes when the prompt or settings.json changes the allowlist.
    @AppStorage(ExternalOpenPolicy.allowlistKey) private var rawAllowlist = ""
    @EnvironmentObject private var fileStatus: SettingsFileStatusModel

    private struct Entry: Identifiable {
        let id: String
        let appName: String
        let bundleIdentifier: String
        let scheme: String
    }

    private var entries: [Entry] {
        _ = rawAllowlist
        return ExternalOpenPolicy.allowlist().map { entry in
            let parts = entry.split(separator: "|", maxSplits: 1).map(String.init)
            let bundleIdentifier = parts[0]
            let appName = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier)
                .map(ExternalOpenPolicy.applicationDisplayName(at:)) ?? bundleIdentifier
            return Entry(id: entry, appName: appName, bundleIdentifier: bundleIdentifier, scheme: parts[1])
        }
    }

    var body: some View {
        let entries = entries
        Section {
            LabeledContent {
                if entries.isEmpty {
                    Text(String(localized: "settings.links.allowedApps.none", defaultValue: "None"))
                        .foregroundStyle(.secondary)
                }
            } label: {
                SettingsItem.externalAppOpenAllowlist.label
            }
            .settingsRow(.externalAppOpenAllowlist)
            ForEach(entries) { entry in
                LabeledContent {
                    Button(String(localized: "settings.links.allowedApps.remove", defaultValue: "Remove")) {
                        ExternalOpenPolicy.removeFromAllowlist(entry.id)
                    }
                    .accessibilityLabel(String(
                        format: String(
                            localized: "settings.links.allowedApps.removeLabel",
                            defaultValue: "Remove %1$@ for %2$@: links"
                        ),
                        entry.appName,
                        entry.scheme
                    ))
                    .disabled(fileStatus.isManaged(.externalAppOpenAllowlist))
                } label: {
                    Text(entry.appName)
                    Text(String(
                        format: String(
                            localized: "settings.links.allowedApps.entry",
                            defaultValue: "%1$@: links · %2$@"
                        ),
                        entry.scheme,
                        entry.bundleIdentifier
                    ))
                }
            }
        } header: {
            Text(String(localized: "settings.section.links", defaultValue: "Links"))
        } footer: {
            if entries.isEmpty {
                Text(String(
                    localized: "settings.links.allowedApps.emptyHint",
                    defaultValue: "Choose Always Allow when Programa asks before a link opens another app, and the app appears here."
                ))
            }
        }
    }
}

/// Worktrees & Storage: where worktrees go and the automatic cleanup that settings.json's
/// `worktrees` and `storage` sections also control. `StorageSettings.read` resolves the values.
struct SettingsStoragePane: View {
    var body: some View {
        SettingsForm {
            StorageSettingsSection()
        }
    }
}

struct StorageSettingsSection: View {
    @AppStorage(StorageSettings.directoryKey) private var directory: String?
    @AppStorage(StorageSettings.autoRemoveMergedKey)
    private var autoRemoveMerged = StorageSettings.defaultAutoRemoveMerged
    @AppStorage(StorageSettings.autoRemoveAfterHoursKey)
    private var autoRemoveAfterHours = StorageSettings.defaultAutoRemoveAfterHours
    @AppStorage(StorageSettings.autoCleanCachesKey)
    private var autoCleanCaches = StorageSettings.defaultAutoCleanCaches
    @AppStorage(StorageSettings.lowDiskWarningGBKey)
    private var lowDiskWarningGB = StorageSettings.defaultLowDiskWarningGB

    @State private var directoryDraft = ""
    @FocusState private var directoryFieldFocused: Bool

    private static let directoryPlaceholder = "~/.programa/worktrees"

    /// Commits on Return, focus loss or Choose, never per keystroke, so a half-typed path never
    /// becomes the folder that cleanup scans. An empty field returns to the default folder.
    private func commitDirectory(_ value: String) {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        directory = trimmed.isEmpty ? nil : trimmed
        directoryDraft = trimmed
    }

    private func chooseDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = URL(fileURLWithPath: StorageSettings.read().directory, isDirectory: true)
        panel.prompt = String(localized: "settings.storage.worktreeDirectory.choosePrompt", defaultValue: "Use Folder")
        if panel.runModal() == .OK, let url = panel.url {
            commitDirectory((url.path as NSString).abbreviatingWithTildeInPath)
        }
    }

    /// Unit names and plurals come from the locale ("1 hour", "24 hours", "24時間").
    private static func formatted<UnitType: Dimension>(
        _ value: Double,
        _ unit: UnitType,
        width: Measurement<UnitType>.FormatStyle.UnitWidth
    ) -> String {
        Measurement(value: value, unit: unit).formatted(
            .measurement(width: width, usage: .asProvided, numberFormatStyle: .number.precision(.fractionLength(0...1)))
        )
    }

    var body: some View {
        Section {
            LabeledContent {
                HStack(spacing: 6) {
                    TextField(SettingsItem.worktreeDirectory.title(), text: $directoryDraft, prompt: Text(verbatim: Self.directoryPlaceholder))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 200)
                        .focused($directoryFieldFocused)
                        .onSubmit { commitDirectory(directoryDraft) }
                        .onChange(of: directoryFieldFocused) { _, isFocused in
                            if !isFocused { commitDirectory(directoryDraft) }
                        }
                    Button(String(localized: "settings.storage.worktreeDirectory.choose", defaultValue: "Choose…")) {
                        chooseDirectory()
                    }
                }
            } label: {
                SettingsItem.worktreeDirectory.label
            }
            .settingsRow(.worktreeDirectory)
            .onAppear { directoryDraft = directory ?? "" }
            .onChange(of: directory) { _, newValue in
                if !directoryFieldFocused { directoryDraft = newValue ?? "" }
            }

            Toggle(isOn: $autoRemoveMerged) { SettingsItem.autoRemoveMergedWorktrees.label }
                .settingsRow(.autoRemoveMergedWorktrees)

            LabeledContent {
                Stepper(value: $autoRemoveAfterHours, in: 1...720, step: 1) {
                    Text(Self.formatted(autoRemoveAfterHours, UnitDuration.hours, width: .wide))
                        .monospacedDigit()
                }
                .accessibilityLabel(SettingsItem.autoRemoveWorktreesAfterHours.title())
            } label: {
                SettingsItem.autoRemoveWorktreesAfterHours.label
            }
            .disabled(!autoRemoveMerged)
            .settingsRow(.autoRemoveWorktreesAfterHours)
        } header: {
            Text(String(localized: "settings.section.worktrees", defaultValue: "Worktrees"))
        }

        Section {
            Toggle(isOn: $autoCleanCaches) { SettingsItem.autoCleanCaches.label }
                .settingsRow(.autoCleanCaches)

            LabeledContent {
                Stepper(value: $lowDiskWarningGB, in: 0...1_000, step: 5) {
                    Text(lowDiskWarningGB > 0
                        ? Self.formatted(lowDiskWarningGB, UnitInformationStorage.gigabytes, width: .abbreviated)
                        : String(localized: "settings.storage.lowDiskWarning.off", defaultValue: "Off"))
                    .monospacedDigit()
                }
                .accessibilityLabel(SettingsItem.lowDiskWarning.title())
            } label: {
                SettingsItem.lowDiskWarning.label
            }
            .settingsRow(.lowDiskWarning)
        } header: {
            Text(String(localized: "settings.section.storage", defaultValue: "Storage"))
        }
    }

    /// Clears every value this section writes, so `StorageSettings` falls back to its defaults.
    static func resetToDefaults(defaults: UserDefaults = .standard) {
        for key in [
            StorageSettings.directoryKey,
            StorageSettings.autoRemoveMergedKey,
            StorageSettings.autoRemoveAfterHoursKey,
            StorageSettings.autoCleanCachesKey,
            StorageSettings.lowDiskWarningGBKey,
        ] {
            defaults.removeObject(forKey: key)
        }
    }
}
