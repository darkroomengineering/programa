import AppKit
import SwiftUI

struct SettingsShortcutsPane: View {
    private let chordDocsURL = URL(string: "https://github.com/darkroomengineering/programa/blob/main/docs/keyboard-shortcuts.md#action-ids-and-chord-syntax")!
    @ObservedObject private var shortcutsObserver = KeyboardShortcutSettingsObserver.shared

    var body: some View {
        let _ = shortcutsObserver.revision
        SettingsForm {
            Section {
                LabeledContent {
                    Link(String(localized: "settings.shortcuts.chords.docsButton", defaultValue: "Chord docs"), destination: chordDocsURL)
                        .accessibilityIdentifier("SettingsKeyboardShortcutsChordDocsLink")
                } label: {
                    SettingsItem.shortcutChords.label
                }
                .settingsRow(.shortcutChords)
            } footer: {
                Text(String(localized: "settings.shortcuts.recordHint", defaultValue: "Click a shortcut value to record a new shortcut."))
                    .accessibilityIdentifier("ShortcutRecordingHint")
            }

            Section {
                ForEach(KeyboardShortcutSettings.Action.allCases) { action in
                    ShortcutSettingRow(action: action)
                }
            }
            .accessibilityIdentifier("SettingsKeyboardShortcutsSection")
        }
    }
}

private struct ShortcutSettingRow: View {
    let action: KeyboardShortcutSettings.Action

    private var shortcut: Binding<StoredShortcut> {
        Binding(
            get: { KeyboardShortcutSettings.shortcut(for: action) },
            set: { KeyboardShortcutSettings.setShortcut($0, for: action) }
        )
    }

    var body: some View {
        KeyboardShortcutRecorder(
            label: action.label,
            shortcut: shortcut,
            displayString: { action.displayedShortcutString(for: $0) },
            transformRecordedShortcut: { action.normalizedRecordedShortcut($0) },
            isDisabled: KeyboardShortcutSettings.isManagedBySettingsFile(action)
        )
        .settingsRow(
            anchor: SettingsItem.shortcutAnchor(for: action),
            managedKeys: KeyboardShortcutSettings.isManagedBySettingsFile(action)
                ? [SettingsItem.shortcutAnchor(for: action)] : []
        )
    }
}
