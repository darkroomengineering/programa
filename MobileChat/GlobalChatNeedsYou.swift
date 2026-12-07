import SwiftUI

/// What needs the owner right now, pinned above the Global chat: terminals waiting on an answer and
/// workspaces whose pull request passed its checks. Agents that are only working stay out of it,
/// since they need nothing yet. It reads only the snapshot, so it says no more than the Mac has
/// verified. One item is a single tap straight to it; several collapse to one line of counts.
struct GlobalChatNeedsYou: View {
    let workspaces: [GlobalChatWorkspace]
    let open: (Item) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isExpanded = false
    @State private var listHeight: CGFloat = 0

    #if os(iOS)
    private static let rowHeight: CGFloat = 44
    #else
    private static let rowHeight: CGFloat = 28
    #endif
    private static let maximumListHeight: CGFloat = 260

    enum Kind: CaseIterable {
        case waiting, ready
    }

    struct Item: Identifiable, Equatable {
        let id: String
        let kind: Kind
        let workspaceID: UUID
        let surfaceID: UUID?
        /// The prompt a waiting terminal shows, whose card in the transcript takes the answer.
        var promptID: UUID? = nil
        let title: String
        let detail: String?
    }

    struct Bucket: Identifiable, Equatable {
        let kind: Kind
        let items: [Item]
        var id: Kind { kind }
    }

    /// A terminal showing a prompt or blocked is waiting. A workspace counts as ready for review
    /// only while none of its agents is waiting or working.
    static func groups(_ workspaces: [GlobalChatWorkspace]) -> [Bucket] {
        var waiting: [Item] = []
        var ready: [Item] = []
        for workspace in workspaces {
            var isBusy = false
            for surface in workspace.surfaces {
                if surface.prompt != nil || surface.activity == .blocked {
                    waiting.append(Item(
                        id: "\(workspace.id.uuidString)/\(surface.id.uuidString)", kind: .waiting,
                        workspaceID: workspace.id, surfaceID: surface.id, promptID: surface.prompt?.id,
                        title: workspace.title, detail: workspace.surfaces.count > 1 ? surface.title : nil
                    ))
                    isBusy = true
                } else if surface.activity == .working {
                    isBusy = true
                }
            }
            if !isBusy, let pullRequest = workspace.readyPullRequest {
                ready.append(Item(
                    id: workspace.id.uuidString, kind: .ready, workspaceID: workspace.id,
                    surfaceID: pullRequest.surfaceID ?? workspace.surfaces.first?.id, title: workspace.title,
                    detail: "\(pullRequest.label) #\(pullRequest.number)"
                ))
            }
        }
        return [Bucket(kind: .waiting, items: waiting), Bucket(kind: .ready, items: ready)]
            .filter { !$0.items.isEmpty }
    }

    var body: some View {
        let groups = Self.groups(workspaces)
        let items = groups.flatMap(\.items)
        if let first = items.first {
            VStack(alignment: .leading, spacing: 0) {
                if items.count == 1 {
                    row(first)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 2)
                } else {
                    toggle(groups)
                    if isExpanded {
                        Divider()
                        ScrollView {
                            list(groups)
                                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { listHeight = $0 }
                        }
                        .frame(height: min(listHeight, Self.maximumListHeight))
                        .scrollBounceBehavior(.basedOnSize)
                        .transition(.opacity)
                    }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            #if os(iOS)
            // It floats over the transcript, so it takes the composer's glass instead of a fill
            // the messages would show through.
            .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 16, style: .continuous))
            #else
            .background(.fill.tertiary, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            #endif
            .animation(reduceMotion ? .easeInOut(duration: 0.2) : .snappy, value: isExpanded)
            .animation(reduceMotion ? nil : .snappy, value: groups)
            .animation(reduceMotion ? nil : .snappy, value: listHeight)
            .frame(maxWidth: 720)
            .padding(.horizontal)
            .padding(.top, 8)
            #if os(iOS)
            .padding(.bottom, 8)
            #endif
            .frame(maxWidth: .infinity)
            .transition(.opacity)
            .onChange(of: items.count) { _, count in if count < 2 { isExpanded = false } }
        }
    }

    private func toggle(_ groups: [Bucket]) -> some View {
        Button {
            isExpanded.toggle()
        } label: {
            HStack(spacing: 8) {
                ForEach(Array(groups.enumerated()), id: \.element.id) { index, group in
                    if index > 0 {
                        Text(verbatim: "·").foregroundStyle(.tertiary).accessibilityHidden(true)
                    }
                    Label {
                        Text(Self.count(group.kind, group.items.count))
                            .contentTransition(reduceMotion ? .opacity : .numericText(value: Double(group.items.count)))
                    } icon: {
                        Image(systemName: Self.symbol(group.kind)).foregroundStyle(Self.tint(group.kind))
                    }
                    .labelStyle(.titleAndIcon)
                }
                Spacer(minLength: 0)
                Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .contentTransition(.symbolEffect(.replace))
            }
            .font(.subheadline.weight(.medium))
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .padding(.horizontal, 14)
            .frame(maxWidth: .infinity, minHeight: Self.rowHeight + 4, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(String(localized: "global.needsYou.title", defaultValue: "What Needs You"))
        .accessibilityValue(groups.map { Self.count($0.kind, $0.items.count) }.formatted(.list(type: .and)))
        .accessibilityHint(isExpanded
            ? String(localized: "global.needsYou.collapse", defaultValue: "Hides the list.")
            : String(localized: "global.needsYou.expand", defaultValue: "Shows each terminal."))
        .accessibilityAddTraits(.isButton)
    }

    private func list(_ groups: [Bucket]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(groups) { group in
                Label(Self.heading(group.kind), systemImage: Self.symbol(group.kind))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Self.tint(group.kind))
                    .padding(.top, 6)
                    .accessibilityAddTraits(.isHeader)
                ForEach(group.items) { item in
                    row(item)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.bottom, 8)
    }

    private func row(_ item: Item) -> some View {
        Button {
            isExpanded = false
            open(item)
        } label: {
            HStack(spacing: 8) {
                Image(systemName: Self.symbol(item.kind))
                    .foregroundStyle(Self.tint(item.kind))
                    .accessibilityHidden(true)
                Text(verbatim: item.title).foregroundStyle(.primary)
                if let detail = item.detail {
                    Text(verbatim: detail).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                if item.kind == .waiting {
                    Text(String(localized: "global.needsYou.reply", defaultValue: "Reply"))
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Self.tint(.waiting))
                } else {
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                }
            }
            .font(.callout)
            .lineLimit(1)
            .frame(maxWidth: .infinity, minHeight: Self.rowHeight, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
    }

    private static func count(_ kind: Kind, _ count: Int) -> String {
        switch kind {
        case .waiting: String(localized: "global.needsYou.waitingCount", defaultValue: "\(count) waiting on you")
        case .ready: String(localized: "global.needsYou.readyCount", defaultValue: "\(count) ready")
        }
    }

    private static func heading(_ kind: Kind) -> String {
        switch kind {
        case .waiting: String(localized: "global.needsYou.waiting", defaultValue: "Waiting on You")
        case .ready: String(localized: "global.needsYou.ready", defaultValue: "Ready for Review")
        }
    }

    private static func symbol(_ kind: Kind) -> String {
        switch kind {
        case .waiting: "hand.raised.fill"
        case .ready: "checkmark.seal.fill"
        }
    }

    private static func tint(_ kind: Kind) -> Color {
        switch kind {
        case .waiting: .orange
        case .ready: .green
        }
    }
}
