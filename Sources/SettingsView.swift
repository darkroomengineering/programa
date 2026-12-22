import AppKit
import SwiftUI
import Darwin
import Bonsplit

/// The Settings window's content size. The window keeps the size the user gives it (saved with
/// its frame), so switching categories never resizes it.
enum SettingsWindowMetrics {
    static let defaultContentSize = NSSize(width: 840, height: 620)
    static let minContentSize = NSSize(width: 680, height: 460)
    static let frameAutosaveName = "programa.settings.window"
}

/// The Settings window: a sidebar of categories with a search field on top, and the selected
/// category's settings in the detail column.
struct SettingsRootView: View {
    @ObservedObject var navigation: SettingsNavigationModel
    @StateObject private var settingsFileStatus = SettingsFileStatusModel()
    /// Height of the title bar and toolbar over the window's content.
    @State private var titlebarHeight: CGFloat = 0

    var body: some View {
        NavigationSplitView {
            SettingsSidebar(navigation: navigation)
                .navigationSplitViewColumnWidth(min: 190, ideal: 210, max: 260)
        } detail: {
            SettingsDetail(category: navigation.state.category)
                .id(navigation.state.category)
        }
        // SwiftUI replaces the window's `contentMinSize` with this view's smallest size plus the title bar.
        .frame(
            minWidth: SettingsWindowMetrics.minContentSize.width,
            minHeight: SettingsWindowMetrics.minContentSize.height - titlebarHeight
        )
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.safeAreaInsets.top + proxy.safeAreaInsets.bottom
        } action: { height in
            titlebarHeight = height
        }
        .toggleStyle(.switch)
        .environmentObject(navigation)
        .environmentObject(settingsFileStatus)
        .background(WindowAccessor { window in
            configureSettingsWindow(window)
        })
    }

    private func configureSettingsWindow(_ window: NSWindow) {
        window.identifier = NSUserInterfaceItemIdentifier("programa.settings")
        SettingsAboutTitlebarStyleStore.shared.applyCurrentOptions(to: window, for: .settings)
        let accessories = window.titlebarAccessoryViewControllers
        for index in accessories.indices.reversed() {
            guard let identifier = accessories[index].view.identifier?.rawValue,
                  identifier.hasPrefix("programa.") else { continue }
            window.removeTitlebarAccessoryViewController(at: index)
        }
    }
}

/// The category list, or, while the search field has text, the matching rows grouped by category.
private struct SettingsSidebar: View {
    @ObservedObject var navigation: SettingsNavigationModel
    @AppStorage(SocketControlSettings.appStorageKey) private var socketControlMode = SocketControlSettings.defaultMode.rawValue
    @State private var selectedResult: String?

    private enum Item: Hashable {
        case category(SettingsCategory)
        case result(String)
    }

    private var query: Binding<String> {
        Binding(
            get: { navigation.state.query },
            set: { navigation.setQuery($0) }
        )
    }

    private var selection: Binding<Item?> {
        Binding(
            get: {
                if navigation.state.query.isEmpty {
                    return .category(navigation.state.category)
                }
                return selectedResult.map(Item.result)
            },
            set: { item in
                switch item {
                case .category(let category):
                    navigation.select(category)
                case .result(let id):
                    selectedResult = id
                    if let target = SettingsNavigationTarget(rawValue: id) {
                        navigation.open(target)
                    }
                case nil:
                    break
                }
            }
        )
    }

    var body: some View {
        List(selection: selection) {
            if navigation.state.query.isEmpty {
                ForEach(SettingsCategory.sidebarGroups()) { group in
                    Section(group.title) {
                        ForEach(group.categories) { category in
                            HStack(spacing: 8) {
                                SettingsIconTile(category, size: 20)
                                Text(category.title())
                                    .lineLimit(2)
                                    .fixedSize(horizontal: false, vertical: true)
                                Spacer(minLength: 4)
                                if category == .automation
                                    && SocketControlSettings.migrateMode(socketControlMode) == .allowAll {
                                    Circle()
                                        .fill(Color.red)
                                        .frame(width: 6, height: 6)
                                        .accessibilityLabel(
                                            String(localized: "settings.automation.openAccessBadge", defaultValue: "Open Access")
                                        )
                                }
                            }
                            .padding(.vertical, 1)
                            .tag(Item.category(category))
                            .accessibilityIdentifier("SettingsCategory.\(category.rawValue)")
                        }
                    }
                }
            } else {
                searchResults
            }
        }
        .listStyle(.sidebar)
        .searchable(
            text: query,
            placement: .sidebar,
            prompt: Text(String(localized: "settings.search.prompt", defaultValue: "Search"))
        )
        .onChange(of: navigation.state.query) { _, _ in
            selectedResult = nil
        }
    }

    @ViewBuilder
    private var searchResults: some View {
        let results = SettingsSearchIndex.search(
            navigation.state.query,
            in: SettingsSearchIndex.entries(shortcutRevision: KeyboardShortcutSettingsObserver.shared.revision)
        )
        if results.isEmpty {
            Label(String(localized: "settings.search.noResults", defaultValue: "No Results"), systemImage: "magnifyingglass")
                .foregroundStyle(.secondary)
                .padding(.vertical, 6)
                .accessibilityIdentifier("SettingsSearchNoResults")
        }
        ForEach(SettingsCategory.allCases) { category in
            let matches = results.filter { $0.category == category }
            if !matches.isEmpty {
                Section(category.title()) {
                    ForEach(matches) { entry in
                        HStack(spacing: 8) {
                            SettingsIconTile(category, size: 18)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(entry.title).fontWeight(.medium)
                                Text(entry.detail)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                            }
                            .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(.vertical, 3)
                        .accessibilityElement(children: .combine)
                        .help(entry.detail)
                        .tag(Item.result(entry.id))
                        .accessibilityIdentifier("SettingsSearchResult.\(entry.id)")
                    }
                }
            }
        }
    }
}

private struct SettingsDetail: View {
    let category: SettingsCategory

    var body: some View {
        switch category {
        case .general: SettingsGeneralPane()
        case .appearance: SettingsAppearancePane()
        case .terminal: SettingsTerminalPane()
        case .notifications: SettingsNotificationsPane()
        case .agents: SettingsAgentsPane()
        case .storage: SettingsStoragePane()
        case .automation: SettingsAutomationPane()
        case .integrations: SettingsIntegrationsPane()
        case .shortcuts: SettingsShortcutsPane()
        }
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
    /// Disables a setup assistant card row whose value settings.json controls (the store would revert any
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

/// The setup assistant's terminal light/dark theme pickers and font row, as card rows.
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

struct TerminalThemePopUp: NSViewRepresentable {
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

/// The Theme row of the setup assistant's appearance card.
struct ThemePickerRow: View {
    let selectedMode: String
    let onSelect: (AppearanceMode) -> Void

    static let thumbnailCornerRadius: CGFloat = 6

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Text(String(localized: "settings.app.theme", defaultValue: "Theme"))
                .font(.body)
                .frame(maxWidth: .infinity, alignment: .leading)

            ThemePicker(selectedMode: selectedMode, onSelect: onSelect)
                .layoutPriority(1)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The three appearance thumbnails. Each is a button in the key view loop, so the theme can be
/// chosen from the keyboard as well as with the pointer.
struct ThemePicker: View {
    let selectedMode: String
    let onSelect: (AppearanceMode) -> Void

    private let thumbWidth: CGFloat = 68
    private let thumbHeight: CGFloat = 44
    private let ringWidth: CGFloat = 3
    @FocusState private var focusedMode: AppearanceMode?

    var body: some View {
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
                                    cornerRadius: ThemePickerRow.thumbnailCornerRadius + ringWidth,
                                    style: .continuous
                                )
                                .strokeBorder(isSelected ? Color.accentColor : .clear, lineWidth: ringWidth)
                            )
                            // Outside the selection ring, so the selected theme shows focus too.
                            .overlay(
                                RoundedRectangle(
                                    cornerRadius: ThemePickerRow.thumbnailCornerRadius + ringWidth * 2,
                                    style: .continuous
                                )
                                .strokeBorder(Color(nsColor: .keyboardFocusIndicatorColor), lineWidth: ringWidth)
                                .padding(-ringWidth)
                                .opacity(focusedMode == mode ? 1 : 0)
                            )

                        Text(mode.displayName)
                            .font(.subheadline)
                            .fontWeight(isSelected ? .semibold : .regular)
                            .foregroundStyle(isSelected ? .primary : .secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .focusable()
                .focused($focusedMode, equals: mode)
                .focusEffectDisabled()
                .onKeyPress(.space) {
                    onSelect(mode)
                    return .handled
                }
                .accessibilityLabel(mode.displayName)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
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

