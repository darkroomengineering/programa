import Foundation
import SwiftUI

/// The Settings window's sidebar categories. The raw value is the id `settings.open` accepts.
enum SettingsCategory: String, CaseIterable, Identifiable, Sendable {
    case general
    case appearance
    case terminal
    case notifications
    case agents
    case storage
    case automation
    case integrations
    case shortcuts

    var id: String { rawValue }

    static let lastSelectedKey = "settingsLastCategory"

    /// The category Settings shows when nothing asks for another one: the last one the user opened.
    static func lastSelected(defaults: UserDefaults = .standard) -> SettingsCategory {
        defaults.string(forKey: lastSelectedKey).flatMap(SettingsCategory.init(rawValue:)) ?? .general
    }

    func title(bundle: Bundle = .main, locale: Locale = .current) -> String {
        switch self {
        case .general: String(localized: "settings.tab.general", defaultValue: "General", bundle: bundle, locale: locale)
        case .appearance: String(localized: "settings.tab.appearance", defaultValue: "Appearance", bundle: bundle, locale: locale)
        case .terminal: String(localized: "settings.section.terminal", defaultValue: "Terminal", bundle: bundle, locale: locale)
        case .notifications: String(localized: "settings.section.notifications", defaultValue: "Notifications", bundle: bundle, locale: locale)
        case .agents: String(localized: "settings.section.agents", defaultValue: "Agents", bundle: bundle, locale: locale)
        case .storage: String(localized: "settings.category.storage", defaultValue: "Worktrees & Storage", bundle: bundle, locale: locale)
        case .automation: String(localized: "settings.tab.automation", defaultValue: "Automation", bundle: bundle, locale: locale)
        case .integrations: String(localized: "settings.tab.integrations", defaultValue: "Integrations", bundle: bundle, locale: locale)
        case .shortcuts: String(localized: "settings.tab.shortcuts", defaultValue: "Shortcuts", bundle: bundle, locale: locale)
        }
    }

    var symbolName: String {
        switch self {
        case .general: "gearshape"
        case .appearance: "paintbrush"
        case .terminal: "terminal"
        case .notifications: "bell.badge"
        case .agents: "sparkles"
        case .storage: "externaldrive"
        case .automation: "bolt"
        case .integrations: "puzzlepiece.extension"
        case .shortcuts: "keyboard"
        }
    }
}

/// Where `settings.open`, the help menu or a search result sends the Settings window: a whole
/// category, or one row inside it (scrolled into view and briefly highlighted).
enum SettingsNavigationTarget: Hashable, Sendable {
    case category(SettingsCategory)
    case row(anchor: String, category: SettingsCategory)

    /// The id the help menu and `programa shortcuts` have always sent; opens the Shortcuts category.
    static let keyboardShortcutsAlias = "keyboardShortcuts"
    static let keyboardShortcuts = SettingsNavigationTarget.category(.shortcuts)

    /// Resolves a `settings.open` target: a category id (`agents`), a row id (`automation.socketControlMode`,
    /// usually the row's settings.json key), a shortcut action (`shortcuts.bindings.splitRight`) or
    /// `keyboardShortcuts`. Nil for anything else. Pure, so the socket handler can call it off-main.
    init?(rawValue: String) {
        if rawValue == Self.keyboardShortcutsAlias {
            self = .keyboardShortcuts
        } else if let category = SettingsCategory(rawValue: rawValue) {
            self = .category(category)
        } else if let item = SettingsItem.resolving(rawValue) {
            self = .row(anchor: item.rawValue, category: item.category)
        } else if let action = SettingsItem.shortcutAction(forAnchor: rawValue) {
            self = .row(anchor: SettingsItem.shortcutAnchor(for: action), category: .shortcuts)
        } else {
            return nil
        }
    }

    var rawValue: String {
        switch self {
        case .category(let category): category.rawValue
        case .row(let anchor, _): anchor
        }
    }

    var category: SettingsCategory {
        switch self {
        case .category(let category): category
        case .row(_, let category): category
        }
    }

    var anchor: String? {
        if case .row(let anchor, _) = self { return anchor }
        return nil
    }
}

/// What the Settings window shows: the selected category, the sidebar search text, the Shortcuts
/// filter, and the row a deep link or search result is revealing. One value, so they can never
/// disagree: revealing a shortcut row clears the filter that would hide it.
struct SettingsNavigationState: Equatable {
    struct Reveal: Equatable {
        let anchor: String
        let id = UUID()
    }

    var category: SettingsCategory
    var query = ""
    var shortcutsFilter = ""
    var reveal: Reveal?
}

/// Owned by `SettingsWindowController`; the root view observes it and the controller drives it.
@MainActor
final class SettingsNavigationModel: ObservableObject {
    @Published private(set) var state: SettingsNavigationState
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        state = SettingsNavigationState(category: SettingsCategory.lastSelected(defaults: defaults))
    }

    func select(_ category: SettingsCategory) {
        state.category = category
        state.reveal = nil
        defaults.set(category.rawValue, forKey: SettingsCategory.lastSelectedKey)
    }

    func setQuery(_ query: String) {
        state.query = query
    }

    func setShortcutsFilter(_ filter: String) {
        state.shortcutsFilter = filter
    }

    func open(_ target: SettingsNavigationTarget) {
        select(target.category)
        guard let anchor = target.anchor else { return }
        if SettingsItem.shortcutAction(forAnchor: anchor) != nil {
            state.shortcutsFilter = ""
        }
        state.reveal = SettingsNavigationState.Reveal(anchor: revealAnchor(for: anchor))
    }

    /// The socket password row exists only in Password mode; in any other mode the reveal lands on
    /// the mode row, where the user can switch to it.
    private func revealAnchor(for anchor: String) -> String {
        guard anchor == SettingsItem.socketPassword.rawValue else { return anchor }
        let mode = SocketControlSettings.migrateMode(
            defaults.string(forKey: SocketControlSettings.appStorageKey) ?? SocketControlSettings.defaultMode.rawValue
        )
        return mode == .password ? anchor : SettingsItem.socketControlMode.rawValue
    }

    /// Ends the highlight of a finished reveal, unless a newer one replaced it.
    func finishReveal(_ reveal: SettingsNavigationState.Reveal) {
        if state.reveal == reveal {
            state.reveal = nil
        }
    }
}
