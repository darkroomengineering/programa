import AppKit
import SwiftUI

struct SettingsShortcutsPane: View {
    private let chordDocsURL = URL(string: "https://github.com/darkroomengineering/programa/blob/main/docs/keyboard-shortcuts.md#action-ids-and-chord-syntax")!
    @ObservedObject private var shortcutsObserver = KeyboardShortcutSettingsObserver.shared
    @EnvironmentObject private var navigation: SettingsNavigationModel

    var body: some View {
        let _ = shortcutsObserver.revision
        let filter = navigation.state.shortcutsFilter
        let shortcuts = Dictionary(uniqueKeysWithValues: KeyboardShortcutSettings.Action.allCases.map {
            ($0, KeyboardShortcutSettings.shortcut(for: $0))
        })
        let conflicts = KeyboardShortcutConflicts.find(in: shortcuts)
        let visible = KeyboardShortcutSettings.Action.allCases.filter {
            ShortcutFilter.matches($0, shortcut: shortcuts[$0] ?? .unbound, query: filter)
        }
        SettingsForm {
            Section {
                SettingsSearchField(
                    text: Binding(
                        get: { navigation.state.shortcutsFilter },
                        set: { navigation.setShortcutsFilter($0) }
                    ),
                    prompt: String(localized: "settings.shortcuts.filter", defaultValue: "Filter by action or shortcut"),
                    accessibilityIdentifier: "SettingsShortcutsFilter"
                )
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

            ForEach(ShortcutGroup.allCases) { group in
                let actions = visible.filter { ShortcutGroup.of($0) == group }
                if !actions.isEmpty {
                    Section(group.title) {
                        ForEach(actions) { action in
                            ShortcutSettingRow(
                                action: action,
                                shortcut: shortcuts[action] ?? .unbound,
                                conflicts: conflicts[action] ?? []
                            )
                        }
                    }
                }
            }

            if visible.isEmpty {
                Section {
                    Text(String(localized: "settings.shortcuts.noMatches", defaultValue: "No shortcuts match."))
                        .foregroundStyle(.secondary)
                }
            }
        }
    }
}

/// The headers the Shortcuts category groups actions under, in the order of the comment groups
/// in `KeyboardShortcutSettings.Action`.
enum ShortcutGroup: CaseIterable, Identifiable {
    case appAndWindow
    case interface
    case navigation
    case panes
    case panels

    var id: Self { self }

    var title: String {
        switch self {
        case .appAndWindow: String(localized: "settings.shortcuts.group.appAndWindow", defaultValue: "App and Window")
        case .interface: String(localized: "settings.shortcuts.group.interface", defaultValue: "Workspaces and Interface")
        case .navigation: String(localized: "settings.shortcuts.group.navigation", defaultValue: "Tabs and Navigation")
        case .panes: String(localized: "settings.shortcuts.group.panes", defaultValue: "Panes and Splits")
        case .panels: String(localized: "settings.shortcuts.group.panels", defaultValue: "Find and Panels")
        }
    }

    static func of(_ action: KeyboardShortcutSettings.Action) -> ShortcutGroup {
        switch action {
        case .openSettings, .reloadConfiguration, .newWindow, .closeWindow, .toggleFullScreen, .toggleQuickTerminal, .quit:
            .appAndWindow
        case .toggleSidebar, .newTab, .newClaudeWorkspace, .openFolder, .goToWorkspace, .commandPalette,
             .sendFeedback, .showNotifications, .jumpToUnread, .triggerFlash:
            .interface
        case .nextSurface, .prevSurface, .selectSurfaceByNumber, .nextSidebarTab, .prevSidebarTab,
             .selectWorkspaceByNumber, .renameTab, .renameWorkspace, .editWorkspaceDescription, .closeTab,
             .closeOtherTabsInPane, .closeWorkspace, .reopenClosedTerminal, .newSurface, .toggleTerminalCopyMode,
             .jumpToPreviousLandmark, .jumpToNextLandmark, .jumpToLastRead:
            .navigation
        case .focusLeft, .focusRight, .focusUp, .focusDown, .splitRight, .splitDown, .toggleSplitZoom:
            .panes
        case .find, .findNext, .findPrevious, .hideFind, .useSelectionForFind, .openReview:
            .panels
        }
    }
}

/// Which actions trigger on the same keystrokes. Unbound actions never conflict.
enum KeyboardShortcutConflicts {
    private struct Stroke: Hashable {
        let key: String
        let command: Bool
        let shift: Bool
        let option: Bool
        let control: Bool

        init(_ stroke: ShortcutStroke, key: String? = nil) {
            self.key = (key ?? stroke.key).lowercased()
            command = stroke.command
            shift = stroke.shift
            option = stroke.option
            control = stroke.control
        }
    }

    /// For each action that collides with another, the actions it collides with, in enum order.
    static func find(
        in shortcuts: [KeyboardShortcutSettings.Action: StoredShortcut]
    ) -> [KeyboardShortcutSettings.Action: [KeyboardShortcutSettings.Action]] {
        let bound = KeyboardShortcutSettings.Action.allCases.compactMap { action -> (KeyboardShortcutSettings.Action, [[Stroke]])? in
            guard let shortcut = shortcuts[action], !shortcut.isUnbound else { return nil }
            return (action, sequences(for: action, shortcut: shortcut))
        }
        var conflicts: [KeyboardShortcutSettings.Action: [KeyboardShortcutSettings.Action]] = [:]
        for (index, (action, sequences)) in bound.enumerated() {
            for (other, otherSequences) in bound[(index + 1)...] where collide(sequences, otherSequences) {
                conflicts[action, default: []].append(other)
                conflicts[other, default: []].append(action)
            }
        }
        return conflicts
    }

    /// The keystroke sequences that trigger the action. A numbered action answers to every digit
    /// from 1 to 9 with its modifiers.
    private static func sequences(for action: KeyboardShortcutSettings.Action, shortcut: StoredShortcut) -> [[Stroke]] {
        guard action.usesNumberedDigitMatching else {
            return [[Stroke(shortcut.firstStroke)] + (shortcut.secondStroke.map { [Stroke($0)] } ?? [])]
        }
        return (1...9).map { digit in
            if let second = shortcut.secondStroke {
                return [Stroke(shortcut.firstStroke), Stroke(second, key: String(digit))]
            }
            return [Stroke(shortcut.firstStroke, key: String(digit))]
        }
    }

    /// Two sequences collide when one starts with the other: the same keys, or a single shortcut
    /// that is also the first stroke of a chord.
    private static func collide(_ lhs: [[Stroke]], _ rhs: [[Stroke]]) -> Bool {
        lhs.contains { left in
            rhs.contains { right in
                let length = min(left.count, right.count)
                return Array(left.prefix(length)) == Array(right.prefix(length))
            }
        }
    }
}

/// The Shortcuts filter: an action matches by name, by id, or by its shortcut, typed either as
/// symbols (⌘D) or as words (cmd+d, cmd shift d).
enum ShortcutFilter {
    private static let modifierWords: [String: Character] = [
        "cmd": "⌘", "command": "⌘", "shift": "⇧", "opt": "⌥", "option": "⌥", "alt": "⌥",
        "ctrl": "⌃", "control": "⌃",
    ]
    private static let modifierSymbols: Set<Character> = ["⌘", "⇧", "⌥", "⌃"]

    static func matches(_ action: KeyboardShortcutSettings.Action, shortcut: StoredShortcut, query: String) -> Bool {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return true }
        let folded = query.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
        let label = action.label.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
        if label.contains(folded) || action.rawValue.lowercased().contains(folded) {
            return true
        }
        guard !shortcut.isUnbound else { return false }

        var modifiers = Set<Character>()
        var key = ""
        for token in folded.split(whereSeparator: { $0 == "+" || $0 == " " }) {
            if let symbol = modifierWords[String(token)] {
                modifiers.insert(symbol)
                continue
            }
            for character in token {
                if modifierSymbols.contains(character) {
                    modifiers.insert(character)
                } else {
                    key.append(character)
                }
            }
        }
        guard !modifiers.isEmpty || !key.isEmpty else { return false }

        // A query matches one stroke's modifiers and key together; a chord matches when either
        // stroke does. A numbered action's digit stroke stands for every digit from 1 to 9.
        let strokes = [shortcut.firstStroke] + (shortcut.secondStroke.map { [$0] } ?? [])
        let digitStrokeIndex = action.usesNumberedDigitMatching ? strokes.count - 1 : nil
        return strokes.enumerated().contains { index, stroke in
            guard modifiers.isSubset(of: Set(stroke.modifierDisplayString)) else { return false }
            guard !key.isEmpty else { return true }
            if index == digitStrokeIndex {
                return key.count == 1 && "123456789".contains(key)
            }
            return stroke.keyDisplayString.lowercased().contains(key)
        }
    }
}

private struct ShortcutSettingRow: View {
    let action: KeyboardShortcutSettings.Action
    let shortcut: StoredShortcut
    let conflicts: [KeyboardShortcutSettings.Action]
    @State private var isRecording = false

    private var isManaged: Bool {
        KeyboardShortcutSettings.isManagedBySettingsFile(action)
    }

    private var binding: Binding<StoredShortcut> {
        Binding(
            get: { shortcut },
            set: { KeyboardShortcutSettings.setShortcut($0, for: action) }
        )
    }

    var body: some View {
        let anchor = SettingsItem.shortcutAnchor(for: action)
        LabeledContent {
            HStack(spacing: 6) {
                ShortcutRecorderButton(
                    shortcut: binding,
                    isRecording: $isRecording,
                    accessibilityLabel: action.label,
                    displayString: { shortcut in
                        shortcut.isUnbound
                            ? String(localized: "settings.shortcuts.unbound", defaultValue: "None")
                            : action.displayedShortcutString(for: shortcut)
                    },
                    transformRecordedShortcut: { action.normalizedRecordedShortcut($0) }
                )
                .frame(width: 150)
                Menu {
                    Button(String(localized: "settings.shortcuts.resetToDefault", defaultValue: "Reset to Default")) {
                        KeyboardShortcutSettings.resetShortcut(for: action)
                    }
                    .disabled(shortcut == action.defaultShortcut)
                    if !action.usesNumberedDigitMatching {
                        Button(String(localized: "settings.shortcuts.clear", defaultValue: "Clear Shortcut")) {
                            KeyboardShortcutSettings.clearShortcut(for: action)
                        }
                        .disabled(shortcut.isUnbound)
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help(String(localized: "settings.shortcuts.options", defaultValue: "Shortcut Options"))
                .accessibilityLabel(String(
                    format: String(localized: "settings.shortcuts.optionsFor", defaultValue: "Options for %@"),
                    action.label
                ))
            }
        } label: {
            Text(action.label)
            if !conflicts.isEmpty {
                SettingsStatusLabel(
                    String(
                        format: String(localized: "settings.shortcuts.conflict", defaultValue: "Also used by %@"),
                        ListFormatter.localizedString(byJoining: conflicts.map(\.label))
                    ),
                    severity: .warning
                )
                .accessibilityIdentifier("ShortcutConflict.\(action.rawValue)")
            }
        }
        .settingsRow(anchor: anchor, managedKeys: isManaged ? [anchor] : [])
    }
}

/// A native search field for filtering inside a form.
struct SettingsSearchField: NSViewRepresentable {
    @Binding var text: String
    let prompt: String
    let accessibilityIdentifier: String

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    func makeNSView(context: Context) -> NSSearchField {
        let field = NSSearchField()
        field.placeholderString = prompt
        field.delegate = context.coordinator
        field.sendsSearchStringImmediately = true
        field.setAccessibilityIdentifier(accessibilityIdentifier)
        field.setAccessibilityLabel(prompt)
        return field
    }

    func updateNSView(_ field: NSSearchField, context: Context) {
        context.coordinator.text = $text
        if field.stringValue != text {
            field.stringValue = text
        }
    }

    final class Coordinator: NSObject, NSSearchFieldDelegate {
        var text: Binding<String>

        init(text: Binding<String>) {
            self.text = text
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSSearchField else { return }
            text.wrappedValue = field.stringValue
        }
    }
}
