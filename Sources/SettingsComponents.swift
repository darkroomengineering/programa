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
            VStack(alignment: .leading, spacing: subtitle == nil ? 0 : 4) {
                Text(title)
                    .font(.body)
                if let subtitle {
                    Text(subtitle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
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

private struct SettingsPaneHeader: View {
    let category: SettingsCategory
    @AppStorage(SocketControlSettings.appStorageKey) private var socketControlMode = SocketControlSettings.defaultMode.rawValue

    private var showsOpenAccessBadge: Bool {
        category == .automation && SocketControlSettings.migrateMode(socketControlMode) == .allowAll
    }

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            SettingsIconTile(category, size: 44)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(category.title())
                        .font(.title2.bold())
                        .foregroundStyle(.primary)
                        .accessibilityAddTraits(.isHeader)
                    if showsOpenAccessBadge {
                        Label(
                            String(localized: "settings.automation.openAccessBadge", defaultValue: "Open Access"),
                            systemImage: "exclamationmark.triangle.fill"
                        )
                        .symbolRenderingMode(.multicolor)
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.primary)
                    }
                }
                Text(category.summary())
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 8)
        .textCase(nil)
    }
}

/// Keep the native window title available to accessibility and the Window menu,
/// even while the category heading is visible in the form.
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
                .navigationTitle(navigation.state.category.title())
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
            reveal(navigation.state.reveal, with: proxy)
        }
        .onChange(of: navigation.state.reveal) { _, reveal in
            self.reveal(reveal, with: proxy)
        }

        if #available(macOS 15.0, *) {
            let tracked = baseForm
                .toolbar(removing: showToolbarTitle ? nil : .title)
                .onScrollGeometryChange(for: Bool.self) { geometry in
                    (geometry.contentOffset.y + geometry.contentInsets.top) > 44
                } action: { _, scrolledPastHeader in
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
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) {
                highlightedAnchor = reveal.anchor
            }
        }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.6))
            if highlightedAnchor == reveal.anchor {
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) {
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

/// A disclosure group for macOS grouped `Form`s whose entire header row toggles expansion and
/// whose expanded children render as direct grouped-form rows instead of inside a single clipped cell.
struct SettingsDisclosureGroup<Content: View>: View {
    let title: String
    var subtitle: String? = nil
    var anchor: String? = nil
    @Binding var isExpanded: Bool
    @ViewBuilder let content: () -> Content

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.settingsHighlightedAnchor) private var highlightedAnchor

    var body: some View {
        headerRow
            .onAppear {
                expandIfHighlighted(highlightedAnchor)
            }
            .onChange(of: highlightedAnchor) { _, newValue in
                expandIfHighlighted(newValue)
            }

        if isExpanded {
            content()
        }
    }

    @ViewBuilder
    private var headerRow: some View {
        let button = Button {
            withAnimation(reduceMotion ? nil : .snappy(duration: 0.2)) {
                isExpanded.toggle()
            }
        } label: {
            HStack(alignment: .center, spacing: 8) {
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    .frame(width: 12, height: 12)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .foregroundStyle(.primary)
                    if let subtitle {
                        Text(subtitle)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(
            isExpanded
                ? String(localized: "settings.disclosure.expanded", defaultValue: "Expanded")
                : String(localized: "settings.disclosure.collapsed", defaultValue: "Collapsed")
        )

        if let anchor {
            button.settingsRow(anchor: anchor, managedKeys: [])
        } else {
            button
        }
    }

    private func expandIfHighlighted(_ current: String?) {
        guard let anchor, current == anchor, !isExpanded else { return }
        withAnimation(reduceMotion ? nil : .snappy(duration: 0.2)) {
            isExpanded = true
        }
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
                        .fill(Color.accentColor.opacity(0.12))
                        .strokeBorder(Color.accentColor, lineWidth: 1)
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

extension View {
    /// Draws the keyboard focus ring that macOS leaves out for a color well.
    func colorWellFocusRing() -> some View {
        overlay { ColorWellFocusRing().padding(-ColorWellFocusRingView.width).accessibilityHidden(true) }
    }
}

private struct ColorWellFocusRing: NSViewRepresentable {
    func makeNSView(context: Context) -> ColorWellFocusRingView { ColorWellFocusRingView() }
    func updateNSView(_ nsView: ColorWellFocusRingView, context: Context) {}
}

/// Follows the window's first responder, because `focused(_:)` stays false for a `ColorPicker`.
private final class ColorWellFocusRingView: NSView {
    static let width: CGFloat = 3
    private var observation: NSKeyValueObservation?

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        observation = window?.observe(\.firstResponder) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.needsDisplay = true }
        }
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let well = window?.firstResponder as? NSColorWell, convert(well.bounds, from: well).intersects(bounds) else { return }
        NSColor.keyboardFocusIndicatorColor.setStroke()
        let ring = bounds.insetBy(dx: Self.width / 2, dy: Self.width / 2)
        let path = NSBezierPath(roundedRect: ring, xRadius: ring.height / 2, yRadius: ring.height / 2)
        path.lineWidth = Self.width
        path.stroke()
    }
}
