import AppKit
import SwiftUI
import Darwin

/// The card layout the setup assistant and its shared rows use. The Settings window itself uses
/// grouped `Form`s (see `SettingsForm`).
///
/// Card rows inset their text by this much; headers, footers and dividers align to it.
enum SettingsCardMetrics {
    static let textInset: CGFloat = 14
    static let cornerRadius: CGFloat = 10
}

struct SettingsSectionHeader: View {
    let title: String

    var body: some View {
        Text(title)
            .font(.headline)
            .foregroundStyle(.primary)
            .padding(.leading, SettingsCardMetrics.textInset)
            .padding(.top, 10)
            .padding(.bottom, -2)
    }
}

struct SettingsSectionFooter: View {
    let paragraphs: [String]
    /// Lands on each paragraph's `Text`, so UI tests find it as a static text.
    let accessibilityIdentifier: String?

    init(_ paragraphs: String..., accessibilityIdentifier: String? = nil) {
        self.paragraphs = paragraphs
        self.accessibilityIdentifier = accessibilityIdentifier
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(paragraphs, id: \.self) { paragraph in
                Text(paragraph)
                    .fixedSize(horizontal: false, vertical: true)
                    .applyIf(accessibilityIdentifier != nil) { $0.accessibilityIdentifier(accessibilityIdentifier!) }
            }
        }
        .font(.subheadline)
        .foregroundStyle(.secondary)
        .padding(.horizontal, SettingsCardMetrics.textInset)
        .padding(.top, -4)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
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

private extension View {
    @ViewBuilder
    func applyIf(_ condition: Bool, transform: (Self) -> some View) -> some View {
        if condition {
            transform(self)
        } else {
            self
        }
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

/// A Settings category's detail pane: a grouped form that shows the settings.json parse error on
/// top and scrolls to and highlights the row a deep link or search result asks for.
struct SettingsForm<Content: View>: View {
    @EnvironmentObject private var navigation: SettingsNavigationModel
    @EnvironmentObject private var fileStatus: SettingsFileStatusModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var highlightedAnchor: String?
    private let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        ScrollViewReader { proxy in
            Form {
                if let parseError = fileStatus.parseError {
                    SettingsFileParseErrorSection(message: parseError)
                }
                content
            }
            .formStyle(.grouped)
            .environment(\.settingsHighlightedAnchor, highlightedAnchor)
            .onAppear { reveal(navigation.state.reveal, with: proxy) }
            .onChange(of: navigation.state.reveal) { _, reveal in
                self.reveal(reveal, with: proxy)
            }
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
