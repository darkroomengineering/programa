import AppKit
import SwiftUI
import Darwin

/// The card layout the setup assistant and its shared rows use. The Settings window itself uses
/// grouped `Form`s (see `SettingsForm`).
///
/// Card rows inset their text by this much; dividers align to it.
enum SettingsCardMetrics {
    static let textInset: CGFloat = 14
    static let cornerRadius: CGFloat = 10
}

struct SettingsCard<Content: View>: View {
    @ViewBuilder let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            content
        }
        .background(
            RoundedRectangle(cornerRadius: SettingsCardMetrics.cornerRadius, style: .continuous)
                .fill(Color(nsColor: .quaternarySystemFill))
        )
    }
}

struct SettingsCardRow<Trailing: View>: View {
    let title: String
    let subtitle: String?
    let controlWidth: CGFloat?
    @ViewBuilder let trailing: Trailing

    init(
        _ title: String,
        subtitle: String? = nil,
        controlWidth: CGFloat? = nil,
        @ViewBuilder trailing: () -> Trailing
    ) {
        self.title = title
        self.subtitle = subtitle
        self.controlWidth = controlWidth
        self.trailing = trailing()
    }

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: subtitle == nil ? 0 : 2) {
                Text(title)
                    .font(.body)
                if let subtitle {
                    Text(subtitle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Group {
                if let controlWidth {
                    trailing
                        .frame(width: controlWidth, alignment: .trailing)
                } else {
                    trailing
                }
            }
                .layoutPriority(1)
        }
        .padding(.horizontal, SettingsCardMetrics.textInset)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct SettingsCardDivider: View {
    var body: some View {
        Divider()
            .padding(.horizontal, SettingsCardMetrics.textInset)
    }
}

struct SettingsCardNote: View {
    let text: String

    init(_ text: String) {
        self.text = text
    }

    var body: some View {
        Text(text)
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .padding(.horizontal, SettingsCardMetrics.textInset)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Settings window form rows

/// A rounded colored tile with a white SF Symbol, matching macOS System Settings.
struct SettingsIconTile: View {
    let symbolName: String
    let tint: Color
    var size: CGFloat = 20

    init(_ category: SettingsCategory, size: CGFloat = 20) {
        self.symbolName = category.symbolName
        self.tint = category.tintColor
        self.size = size
    }

    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.25, style: .continuous)
            .fill(tint.gradient)
            .overlay {
                Image(systemName: symbolName)
                    .font(.system(size: size * 0.54, weight: .semibold))
                    .foregroundStyle(.white)
                    .symbolRenderingMode(.monochrome)
            }
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

/// Centered hero header for each Settings pane (matches macOS System Settings):
/// icon tile, category title, and plain-English summary with no card chrome.
private struct SettingsPaneHeader: View {
    let category: SettingsCategory
    @AppStorage(SocketControlSettings.appStorageKey) private var socketControlMode = SocketControlSettings.defaultMode.rawValue

    private var showsOpenAccessBadge: Bool {
        category == .automation && SocketControlSettings.migrateMode(socketControlMode) == .allowAll
    }

    var body: some View {
        VStack(spacing: 8) {
            SettingsIconTile(category, size: 48)
                .shadow(color: .black.opacity(0.12), radius: 3, y: 1)
            HStack(spacing: 8) {
                Text(category.title())
                    .font(.title2.weight(.bold))
                    .foregroundStyle(.primary)
                    .accessibilityAddTraits(.isHeader)
                if showsOpenAccessBadge {
                    HStack(spacing: 4) {
                        Circle().fill(Color.red).frame(width: 6, height: 6)
                        Text(String(localized: "settings.automation.openAccessBadge", defaultValue: "Open Access"))
                    }
                    .font(.caption.weight(.medium))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2.5)
                    .background(.quaternary.opacity(0.6), in: Capsule())
                    .overlay(Capsule().strokeBorder(.red.opacity(0.35), lineWidth: 0.5))
                }
            }
            Text(category.summary())
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 420)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 8)
        .padding(.bottom, 12)
        .textCase(nil)
    }
}

/// A Settings category's detail pane: a grouped form that shows the centered category hero header
/// at scroll top and cross-fades the title into the native toolbar once the header scrolls past.
struct SettingsForm<Content: View>: View {
    @EnvironmentObject private var navigation: SettingsNavigationModel
    @EnvironmentObject private var fileStatus: SettingsFileStatusModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var highlightedAnchor: String?
    @State private var showToolbarTitle = false
    private let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        ScrollViewReader { proxy in
            settingsForm(proxy: proxy)
                .navigationTitle("")
                .toolbar {
                    ToolbarItem(placement: .navigation) {
                        Text(navigation.state.category.title())
                            .font(.headline)
                            .foregroundStyle(.primary)
                            .opacity(showToolbarTitle ? 1 : 0)
                            .offset(y: showToolbarTitle || reduceMotion ? 0 : 4)
                            .animation(reduceMotion ? nil : .easeInOut(duration: 0.16), value: showToolbarTitle)
                            .accessibilityHidden(!showToolbarTitle)
                    }
                }
        }
    }

    @ViewBuilder
    private func settingsForm(proxy: ScrollViewProxy) -> some View {
        let baseForm = Form {
            Section {
                EmptyView()
            } header: {
                SettingsPaneHeader(category: navigation.state.category)
            }
            if let parseError = fileStatus.parseError {
                SettingsFileParseErrorSection(message: parseError)
            }
            content
        }
        .formStyle(.grouped)
        .environment(\.settingsHighlightedAnchor, highlightedAnchor)
        .onAppear {
            if #unavailable(macOS 15.0) {
                showToolbarTitle = true
            }
            reveal(navigation.state.reveal, with: proxy)
        }
        .onChange(of: navigation.state.reveal) { _, reveal in
            self.reveal(reveal, with: proxy)
        }

        if #available(macOS 15.0, *) {
            let tracked = baseForm.onScrollGeometryChange(for: Bool.self) { geometry in
                (geometry.contentOffset.y + geometry.contentInsets.top) > 68
            } action: { _, scrolledPastHeader in
                guard showToolbarTitle != scrolledPastHeader else { return }
                showToolbarTitle = scrolledPastHeader
            }
            #if compiler(>=6.2)
            if #available(macOS 26.0, *) {
                tracked.scrollEdgeEffectStyle(.soft, for: .top)
            } else {
                tracked
            }
            #else
            tracked
            #endif
        } else {
            baseForm
        }
    }

    private func reveal(_ reveal: SettingsNavigationState.Reveal?, with proxy: ScrollViewProxy) {
        guard let reveal else { return }
        // Deferred one turn: a pane that just appeared has not laid its rows out yet.
        DispatchQueue.main.async {
            withAnimation(reduceMotion ? nil : .smooth) {
                proxy.scrollTo(reveal.anchor, anchor: .center)
            }
            withAnimation(.easeOut(duration: 0.2)) {
                highlightedAnchor = reveal.anchor
            }
        }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.6))
            if highlightedAnchor == reveal.anchor {
                withAnimation(.easeOut(duration: 0.5)) {
                    highlightedAnchor = nil
                }
            }
            navigation.finishReveal(reveal)
        }
    }
}

private struct SettingsHighlightedAnchorKey: EnvironmentKey {
    static let defaultValue: String? = nil
}

extension EnvironmentValues {
    var settingsHighlightedAnchor: String? {
        get { self[SettingsHighlightedAnchorKey.self] }
        set { self[SettingsHighlightedAnchorKey.self] = newValue }
    }
}

extension SettingsItem {
    /// A form row's label: the title, with the description as its subtitle.
    @ViewBuilder
    var label: some View {
        Text(title())
        Text(help())
    }
}

extension View {
    /// Marks a form row as `item`'s: deep links and search scroll to it, and while settings.json
    /// sets the value the row is disabled and a note under it names the key.
    func settingsRow(_ item: SettingsItem, disablesRow: Bool = true) -> some View {
        modifier(SettingsRowModifier(anchor: item.rawValue, managedKeys: .item(item), disablesRow: disablesRow))
    }

    /// The same for a row with no `SettingsItem`, such as one keyboard shortcut.
    func settingsRow(anchor: String, managedKeys: [String]) -> some View {
        modifier(SettingsRowModifier(anchor: anchor, managedKeys: .explicit(managedKeys), disablesRow: true))
    }
}

private struct SettingsRowModifier: ViewModifier {
    enum ManagedKeys {
        case item(SettingsItem)
        case explicit([String])
    }

    let anchor: String
    let managedKeys: ManagedKeys
    let disablesRow: Bool
    @EnvironmentObject private var fileStatus: SettingsFileStatusModel
    @Environment(\.settingsHighlightedAnchor) private var highlightedAnchor

    private var resolvedManagedKeys: [String] {
        switch managedKeys {
        case .explicit(let keys):
            return keys
        case .item(let item):
            return item.settingsRows.filter(fileStatus.isManaged).compactMap(\.settingsFileKey)
        }
    }

    func body(content: Content) -> some View {
        let keys = resolvedManagedKeys
        Group {
            content
                .disabled(disablesRow && !keys.isEmpty)
                .id(anchor)
                .background {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.accentColor.opacity(0.18))
                        .padding(-6)
                        .opacity(highlightedAnchor == anchor ? 1 : 0)
                        .accessibilityHidden(true)
                }
            if !keys.isEmpty {
                SettingsManagedNote(keys: keys)
            }
        }
    }
}

/// Shown under a row whose value settings.json sets: names the key and opens the file.
struct SettingsManagedNote: View {
    let keys: [String]

    private var text: AttributedString {
        var text = AttributedString(
            String(localized: "settings.managedByFile.note", defaultValue: "Set in settings.json:") + " "
        )
        var key = AttributedString(keys.joined(separator: ", "))
        key.font = .system(.callout, design: .monospaced)
        text.append(key)
        return text
    }

    var body: some View {
        LabeledContent {
            Button(String(localized: "settings.managedByFile.open", defaultValue: "Open settings.json")) {
                openProgramaSettingsFileInTextEdit()
            }
        } label: {
            Label {
                Text(text)
            } icon: {
                Image(systemName: "doc.badge.gearshape")
            }
            .font(.callout)
            .foregroundStyle(.secondary)
        }
        .accessibilityIdentifier("SettingsManagedByFileNote")
    }
}

/// A warning or error inside a form: an SF Symbol in the system color next to the message.
struct SettingsStatusLabel: View {
    enum Severity {
        case warning
        case error
    }

    let message: String
    let severity: Severity

    init(_ message: String, severity: Severity) {
        self.message = message
        self.severity = severity
    }

    var body: some View {
        Label {
            Text(message)
                .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: severity == .error ? "xmark.octagon.fill" : "exclamationmark.triangle.fill")
                .symbolRenderingMode(.multicolor)
        }
    }
}

/// The settings.json parse-error banner at the top of every category.
private struct SettingsFileParseErrorSection: View {
    let message: String

    var body: some View {
        Section {
            LabeledContent {
                Button(String(localized: "settings.managedByFile.open", defaultValue: "Open settings.json")) {
                    openProgramaSettingsFileInTextEdit()
                }
            } label: {
                SettingsStatusLabel(
                    String(
                        format: String(
                            localized: "conf.settingsFile.parseError",
                            defaultValue: "settings.json could not be read, so the last valid settings stay in effect. %@"
                        ),
                        message
                    ),
                    severity: .warning
                )
            }
            .accessibilityIdentifier("SettingsFileParseErrorBanner")
        }
    }
}
