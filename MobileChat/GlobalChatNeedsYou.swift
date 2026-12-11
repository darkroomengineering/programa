import SwiftUI

/// What needs the owner right now, pinned above the Global chat: waiting agent prompts, pending
/// decision cards, usage limits, ready pull requests, the structured live digest, and resolved
/// decision history. It reads only the snapshot, so it says no more than the Mac has verified.
struct GlobalChatNeedsYou: View {
    let workspaces: [GlobalChatWorkspace]
    let digest: GlobalChatDigest?
    let cards: [GlobalChatCard]
    let usageLimits: [GlobalChatAction]
    let resolvedDecisions: [GlobalChatResolvedDecision]
    let onAnswerPrompt: ((UUID, Bool) -> Void)?
    let onPickPrompt: ((UUID, Int) -> Void)?
    let onDeliverCard: ((UUID) -> Void)?
    let onDismissCard: ((UUID) -> Void)?
    let onChooseAsk: ((UUID, Int) -> Void)?
    let onStartTask: ((UUID, GlobalChatTaskProposal.Source) -> Void)?
    let open: (Item) -> Void

    init(workspaces: [GlobalChatWorkspace], open: @escaping (Item) -> Void) {
        self.init(
            workspaces: workspaces,
            digest: nil,
            cards: [],
            usageLimits: [],
            resolvedDecisions: [],
            open: open
        )
    }

    init(
        workspaces: [GlobalChatWorkspace],
        digest: GlobalChatDigest? = nil,
        cards: [GlobalChatCard] = [],
        usageLimits: [GlobalChatAction] = [],
        resolvedDecisions: [GlobalChatResolvedDecision] = [],
        onAnswerPrompt: ((UUID, Bool) -> Void)? = nil,
        onPickPrompt: ((UUID, Int) -> Void)? = nil,
        onDeliverCard: ((UUID) -> Void)? = nil,
        onDismissCard: ((UUID) -> Void)? = nil,
        onChooseAsk: ((UUID, Int) -> Void)? = nil,
        onStartTask: ((UUID, GlobalChatTaskProposal.Source) -> Void)? = nil,
        open: @escaping (Item) -> Void
    ) {
        self.workspaces = workspaces
        self.digest = digest
        self.cards = cards
        self.usageLimits = usageLimits
        self.resolvedDecisions = resolvedDecisions
        self.onAnswerPrompt = onAnswerPrompt
        self.onPickPrompt = onPickPrompt
        self.onDeliverCard = onDeliverCard
        self.onDismissCard = onDismissCard
        self.onChooseAsk = onChooseAsk
        self.onStartTask = onStartTask
        self.open = open
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isExpanded = false
    @State private var selectedTab: QueueTab = .needsYou
    @State private var listHeight: CGFloat = 0
    @State private var expandedProofEntryIDs: Set<String> = []

    #if os(iOS)
    private static let rowHeight: CGFloat = 44
    private static let maximumListHeight: CGFloat = 340
    #else
    private static let rowHeight: CGFloat = 28
    private static let maximumListHeight: CGFloat = 300
    #endif

    enum Kind: CaseIterable {
        case waiting, decision, usageLimit, ready
    }

    struct Item: Identifiable, Equatable {
        let id: String
        let kind: Kind
        let workspaceID: UUID
        let surfaceID: UUID?
        /// The prompt a waiting terminal shows, whose card in the transcript takes the answer.
        var promptID: UUID? = nil
        /// The pending card in the transcript for a follow-up, task, ship, or ask decision.
        var cardID: UUID? = nil
        let title: String
        let detail: String?
    }

    struct Bucket: Identifiable, Equatable {
        let kind: Kind
        let items: [Item]
        var id: Kind { kind }
    }

    private enum QueueTab: Hashable {
        case needsYou, resolved
    }

    private struct WaitingEntry: Identifiable {
        let item: Item
        let prompt: GlobalChatPrompt?
        let seatName: String?
        var id: String { item.id }
    }

    private struct CardEntry: Identifiable {
        let card: GlobalChatCard
        let item: Item
        var id: UUID { card.id }
    }

    private struct LimitEntry: Identifiable {
        let action: GlobalChatAction
        let limit: GlobalChatUsageLimit
        let item: Item
        var id: UUID { action.id }
    }

    private struct InProgressEntry: Identifiable {
        let id: String
        let workspaceID: UUID?
        let surfaceID: UUID?
        let title: String
        let detail: String?
        let seatName: String?
    }

    private struct ProofDoneEntry: Identifiable {
        let id: String
        let workspaceID: UUID
        let surfaceID: UUID?
        let title: String
        let detail: String?
        let seatName: String?
        let verdict: UltronProofVerdict
        let topReceipt: UltronProofReceipt?
        let receipts: [UltronProofReceipt]
    }

    private enum OutcomeTone {
        case positive, neutral, negative
    }

    private struct ResolvedEntry: Identifiable {
        let id: UUID
        let kind: GlobalChatResolvedDecision.Kind
        let workspaceID: UUID?
        let surfaceID: UUID?
        let workspaceTitle: String
        let surfaceTitle: String?
        let summary: String
        let outcome: String
        let outcomeTone: OutcomeTone
        let resolvedBy: GlobalChatResolvedDecision.Resolver
        let resolvedAt: Date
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
        let waitingEntries = buildWaitingEntries()
        let cardEntries = buildPendingCardEntries()
        let limitEntries = buildUsageLimitEntries()
        let proofAttentionEntries = buildProofAttentionEntries()
        let proofAttentionIDs = Set(proofAttentionEntries.map(\.id))
        let proofAttentionWorkspaceIDs = Set(proofAttentionEntries.map(\.workspaceID))
        let verifiedProofEntries = buildVerifiedProofEntries(excluding: proofAttentionIDs)
        let readyItems = (Self.groups(workspaces).first(where: { $0.kind == .ready })?.items ?? [])
            .filter { !proofAttentionWorkspaceIDs.contains($0.workspaceID) }
        let inProgressEntries = buildInProgressEntries()
        let resolvedEntries = buildResolvedEntries()

        let pendingCount = waitingEntries.count + cardEntries.count + limitEntries.count + readyItems.count + proofAttentionEntries.count
        let hasDigestActivity = digest.map {
            $0.needsYou > 0 || $0.inProgress > 0 || $0.done > 0
                || ($0.unverifiedDone ?? 0) > 0 || ($0.failedProofs ?? 0) > 0
        } ?? false
        let shouldShow = pendingCount > 0 || hasDigestActivity || !verifiedProofEntries.isEmpty || !resolvedEntries.isEmpty

        let singleWaitingHasInlineActions = waitingEntries.count == 1
            && waitingEntries[0].prompt != nil
            && (onAnswerPrompt != nil || onPickPrompt != nil)
        let usesSingleRowFastPath = digest == nil
            && resolvedEntries.isEmpty
            && cardEntries.isEmpty
            && limitEntries.isEmpty
            && proofAttentionEntries.isEmpty
            && verifiedProofEntries.isEmpty
            && !singleWaitingHasInlineActions
            && (waitingEntries.count + readyItems.count) == 1

        let animationSignature = [
            pendingCount,
            waitingEntries.count,
            cardEntries.count,
            limitEntries.count,
            readyItems.count,
            proofAttentionEntries.count,
            verifiedProofEntries.count,
            inProgressEntries.count,
            resolvedEntries.count,
            digest?.needsYou ?? -1,
            digest?.inProgress ?? -1,
            digest?.done ?? -1,
            digest?.unverifiedDone ?? -1,
            digest?.failedProofs ?? -1,
        ]

        if shouldShow {
            VStack(alignment: .leading, spacing: 0) {
                if usesSingleRowFastPath, let first = waitingEntries.first?.item ?? readyItems.first {
                    row(first)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 2)
                } else {
                    headerBar(
                        waitingCount: waitingEntries.count,
                        cardCount: cardEntries.count,
                        limitCount: limitEntries.count,
                        readyCount: readyItems.count,
                        proofAttentionCount: proofAttentionEntries.count,
                        verifiedProofCount: verifiedProofEntries.count,
                        inProgressCount: inProgressEntries.count,
                        resolvedCount: resolvedEntries.count
                    )
                    if isExpanded {
                        Divider()
                        expandedDrawer(
                            waitingEntries: waitingEntries,
                            cardEntries: cardEntries,
                            limitEntries: limitEntries,
                            readyItems: readyItems,
                            proofAttentionEntries: proofAttentionEntries,
                            verifiedProofEntries: verifiedProofEntries,
                            inProgressEntries: inProgressEntries,
                            resolvedEntries: resolvedEntries
                        )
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
            .animation(reduceMotion ? .easeInOut(duration: 0.15) : .snappy, value: selectedTab)
            .animation(reduceMotion ? .easeInOut(duration: 0.15) : .snappy, value: expandedProofEntryIDs)
            .animation(reduceMotion ? nil : .snappy, value: animationSignature)
            .animation(reduceMotion ? nil : .snappy, value: listHeight)
            .frame(maxWidth: 720)
            .padding(.horizontal)
            .padding(.top, 8)
            #if os(iOS)
            .padding(.bottom, 8)
            #endif
            .frame(maxWidth: .infinity)
            .transition(.opacity)
            .onChange(of: usesSingleRowFastPath) { _, isSingle in
                if isSingle { isExpanded = false }
            }
        }
    }

    // MARK: - Header Bar

    @ViewBuilder
    private func headerBar(
        waitingCount: Int,
        cardCount: Int,
        limitCount: Int,
        readyCount: Int,
        proofAttentionCount: Int,
        verifiedProofCount: Int,
        inProgressCount: Int,
        resolvedCount: Int
    ) -> some View {
        let pendingNeedsCount = waitingCount + cardCount + limitCount
        let totalPendingCount = pendingNeedsCount + readyCount + proofAttentionCount
        Button {
            if !isExpanded, totalPendingCount == 0, inProgressCount == 0, verifiedProofCount == 0, resolvedCount > 0 {
                selectedTab = .resolved
            } else if !isExpanded, totalPendingCount > 0 {
                selectedTab = .needsYou
            }
            isExpanded.toggle()
        } label: {
            if let digest {
                digestHeaderContent(
                    digest,
                    pendingNeedsCount: pendingNeedsCount,
                    readyCount: readyCount,
                    resolvedCount: resolvedCount
                )
            } else {
                legacyToggleContent(
                    waitingCount: waitingCount,
                    decisionCount: cardCount + limitCount,
                    readyCount: readyCount,
                    resolvedCount: resolvedCount
                )
            }
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(String(localized: "global.needsYou.title", defaultValue: "What Needs You"))
        .accessibilityValue(headerAccessibilityValue(
            waitingCount: waitingCount,
            decisionCount: cardCount + limitCount,
            readyCount: readyCount,
            resolvedCount: resolvedCount
        ))
        .accessibilityHint(isExpanded
            ? String(localized: "global.needsYou.collapseQueue", defaultValue: "Hides the decision queue.")
            : String(localized: "global.needsYou.expandQueue", defaultValue: "Shows pending decisions and resolved history."))
        .accessibilityAddTraits(.isButton)
    }

    private func digestHeaderContent(
        _ digest: GlobalChatDigest,
        pendingNeedsCount: Int,
        readyCount: Int,
        resolvedCount: Int
    ) -> some View {
        let needsCount = max(digest.needsYou, pendingNeedsCount)
        let workingCount = digest.inProgress
        let doneCount = max(digest.done, readyCount)
        let unverifiedCount = digest.unverifiedDone ?? 0
        let failedCount = digest.failedProofs ?? 0
        let indicatorColor: Color = failedCount > 0 ? .red : (needsCount > 0 || unverifiedCount > 0 ? .orange : (workingCount > 0 ? .blue : (doneCount > 0 ? .green : .secondary)))
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Circle()
                    .fill(indicatorColor)
                    .frame(width: 8, height: 8)
                    .accessibilityHidden(true)
                Text(verbatim: digest.headline)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                Spacer(minLength: 4)
                Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .contentTransition(.symbolEffect(.replace))
            }
            HStack(spacing: 6) {
                if needsCount > 0 {
                    compactCountPill(
                        count: needsCount,
                        text: String(localized: "global.needsYou.digest.needsYouCount", defaultValue: "\(needsCount) needs you"),
                        symbol: "hand.raised.fill",
                        tint: .orange
                    )
                }
                if workingCount > 0 {
                    compactCountPill(
                        count: workingCount,
                        text: String(localized: "global.needsYou.digest.workingCount", defaultValue: "\(workingCount) working"),
                        symbol: "bolt.fill",
                        tint: .blue
                    )
                }
                if doneCount > 0 {
                    compactCountPill(
                        count: doneCount,
                        text: String(localized: "global.needsYou.digest.readyCount", defaultValue: "\(doneCount) ready"),
                        symbol: "checkmark.seal.fill",
                        tint: .green
                    )
                }
                if unverifiedCount > 0 {
                    compactCountPill(
                        count: unverifiedCount,
                        text: String(localized: "global.needsYou.digest.unverifiedCount", defaultValue: "\(unverifiedCount) unverified"),
                        symbol: "questionmark.circle.fill",
                        tint: .orange
                    )
                }
                if failedCount > 0 {
                    compactCountPill(
                        count: failedCount,
                        text: String(localized: "global.needsYou.digest.failedCount", defaultValue: "\(failedCount) failed"),
                        symbol: "xmark.octagon.fill",
                        tint: .red
                    )
                }
                if needsCount == 0 && workingCount == 0 && doneCount == 0 && unverifiedCount == 0 && failedCount == 0 && resolvedCount > 0 {
                    compactCountPill(
                        count: resolvedCount,
                        text: String(localized: "global.needsYou.resolvedCount", defaultValue: "\(resolvedCount) resolved"),
                        symbol: "clock.arrow.circlepath",
                        tint: .secondary
                    )
                }
                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, minHeight: Self.rowHeight + 4, alignment: .leading)
        .contentShape(Rectangle())
    }

    private func compactCountPill(count: Int, text: String, symbol: String, tint: Color) -> some View {
        HStack(spacing: 4) {
            Image(systemName: symbol)
                .font(.caption2.weight(.semibold))
            Text(verbatim: text)
                .font(.caption2.weight(.semibold))
                .contentTransition(reduceMotion ? .opacity : .numericText(value: Double(count)))
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 7)
        .padding(.vertical, 2)
        .background(tint.opacity(0.14), in: Capsule())
        .lineLimit(1)
    }

    private func legacyToggleContent(
        waitingCount: Int,
        decisionCount: Int,
        readyCount: Int,
        resolvedCount: Int
    ) -> some View {
        let segments: [(id: String, symbol: String, tint: Color, label: String, count: Int)] = {
            var list: [(String, String, Color, String, Int)] = []
            if waitingCount > 0 {
                list.append(("waiting", Self.symbol(.waiting), Self.tint(.waiting), Self.count(.waiting, waitingCount), waitingCount))
            }
            if decisionCount > 0 {
                list.append(("decision", Self.symbol(.decision), Self.tint(.decision), Self.count(.decision, decisionCount), decisionCount))
            }
            if readyCount > 0 {
                list.append(("ready", Self.symbol(.ready), Self.tint(.ready), Self.count(.ready, readyCount), readyCount))
            }
            if list.isEmpty && resolvedCount > 0 {
                list.append((
                    "resolved", "clock.arrow.circlepath", .secondary,
                    String(localized: "global.needsYou.resolvedCount", defaultValue: "\(resolvedCount) resolved"),
                    resolvedCount
                ))
            }
            return list
        }()

        return HStack(spacing: 8) {
            ForEach(Array(segments.enumerated()), id: \.element.id) { index, segment in
                if index > 0 {
                    Text(verbatim: "·").foregroundStyle(.tertiary).accessibilityHidden(true)
                }
                Label {
                    Text(verbatim: segment.label)
                        .contentTransition(reduceMotion ? .opacity : .numericText(value: Double(segment.count)))
                } icon: {
                    Image(systemName: segment.symbol).foregroundStyle(segment.tint)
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

    private func headerAccessibilityValue(
        waitingCount: Int,
        decisionCount: Int,
        readyCount: Int,
        resolvedCount: Int
    ) -> String {
        if let digest {
            var parts = [digest.headline]
            if let unverified = digest.unverifiedDone, unverified > 0 {
                parts.append(String(localized: "global.needsYou.digest.unverifiedCount", defaultValue: "\(unverified) unverified"))
            }
            if let failed = digest.failedProofs, failed > 0 {
                parts.append(String(localized: "global.needsYou.digest.failedCount", defaultValue: "\(failed) failed"))
            }
            return parts.joined(separator: ", ")
        }
        var parts: [String] = []
        if waitingCount > 0 { parts.append(Self.count(.waiting, waitingCount)) }
        if decisionCount > 0 { parts.append(Self.count(.decision, decisionCount)) }
        if readyCount > 0 { parts.append(Self.count(.ready, readyCount)) }
        if parts.isEmpty && resolvedCount > 0 {
            parts.append(String(localized: "global.needsYou.resolvedCount", defaultValue: "\(resolvedCount) resolved"))
        }
        return parts.formatted(.list(type: .and))
    }

    // MARK: - Expanded Drawer

    private func expandedDrawer(
        waitingEntries: [WaitingEntry],
        cardEntries: [CardEntry],
        limitEntries: [LimitEntry],
        readyItems: [Item],
        proofAttentionEntries: [ProofDoneEntry],
        verifiedProofEntries: [ProofDoneEntry],
        inProgressEntries: [InProgressEntry],
        resolvedEntries: [ResolvedEntry]
    ) -> some View {
        let pendingCount = waitingEntries.count + cardEntries.count + limitEntries.count + readyItems.count + proofAttentionEntries.count
        return VStack(alignment: .leading, spacing: 0) {
            Picker(
                String(localized: "global.needsYou.tab.label", defaultValue: "Queue View"),
                selection: $selectedTab
            ) {
                Text(tabTitle(
                    String(localized: "global.needsYou.tab.needsYou", defaultValue: "Needs You"),
                    count: pendingCount
                ))
                .tag(QueueTab.needsYou)
                Text(tabTitle(
                    String(localized: "global.needsYou.tab.resolved", defaultValue: "Resolved"),
                    count: resolvedEntries.count
                ))
                .tag(QueueTab.resolved)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, 14)
            .padding(.vertical, 8)

            ScrollView {
                Group {
                    switch selectedTab {
                    case .needsYou:
                        needsYouTab(
                            waitingEntries: waitingEntries,
                            cardEntries: cardEntries,
                            limitEntries: limitEntries,
                            readyItems: readyItems,
                            proofAttentionEntries: proofAttentionEntries,
                            verifiedProofEntries: verifiedProofEntries,
                            inProgressEntries: inProgressEntries
                        )
                    case .resolved:
                        resolvedTab(resolvedEntries)
                    }
                }
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { listHeight = $0 }
            }
            .frame(height: min(max(listHeight, 44), Self.maximumListHeight))
            .scrollBounceBehavior(.basedOnSize)
        }
    }

    private func tabTitle(_ title: String, count: Int) -> String {
        count > 0 ? "\(title) (\(count))" : title
    }

    // MARK: - Needs You Tab

    private func needsYouTab(
        waitingEntries: [WaitingEntry],
        cardEntries: [CardEntry],
        limitEntries: [LimitEntry],
        readyItems: [Item],
        proofAttentionEntries: [ProofDoneEntry],
        verifiedProofEntries: [ProofDoneEntry],
        inProgressEntries: [InProgressEntry]
    ) -> some View {
        let isEmpty = waitingEntries.isEmpty && cardEntries.isEmpty && limitEntries.isEmpty
            && readyItems.isEmpty && proofAttentionEntries.isEmpty && verifiedProofEntries.isEmpty
            && inProgressEntries.isEmpty
        return VStack(alignment: .leading, spacing: 6) {
            if isEmpty {
                Text(String(localized: "global.needsYou.allClear", defaultValue: "All clear — nothing needs your input right now."))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: Self.rowHeight, alignment: .center)
                    .padding(.vertical, 8)
            } else {
                if !waitingEntries.isEmpty {
                    sectionHeader(Self.heading(.waiting), symbol: Self.symbol(.waiting), tint: Self.tint(.waiting))
                    ForEach(waitingEntries) { entry in
                        waitingRow(entry)
                    }
                }
                if !cardEntries.isEmpty {
                    sectionHeader(Self.heading(.decision), symbol: Self.symbol(.decision), tint: Self.tint(.decision))
                    ForEach(cardEntries) { entry in
                        pendingCardRow(entry)
                    }
                }
                if !limitEntries.isEmpty {
                    sectionHeader(Self.heading(.usageLimit), symbol: Self.symbol(.usageLimit), tint: Self.tint(.usageLimit))
                    ForEach(limitEntries) { entry in
                        usageLimitRow(entry)
                    }
                }
                if !readyItems.isEmpty {
                    sectionHeader(Self.heading(.ready), symbol: Self.symbol(.ready), tint: Self.tint(.ready))
                    ForEach(readyItems) { item in
                        row(item)
                    }
                }
                if !proofAttentionEntries.isEmpty {
                    let hasFailed = proofAttentionEntries.contains { $0.verdict == .fail }
                    sectionHeader(
                        String(localized: "global.needsYou.unverifiedDone", defaultValue: "Needs Verification"),
                        symbol: hasFailed ? "xmark.octagon.fill" : "questionmark.circle.fill",
                        tint: hasFailed ? .red : .orange
                    )
                    ForEach(proofAttentionEntries) { entry in
                        proofDoneRow(entry)
                    }
                }
                if !verifiedProofEntries.isEmpty {
                    sectionHeader(
                        String(localized: "global.needsYou.verifiedDone", defaultValue: "Verified"),
                        symbol: "checkmark.seal.fill",
                        tint: .green
                    )
                    ForEach(verifiedProofEntries) { entry in
                        proofDoneRow(entry)
                    }
                }
                if !inProgressEntries.isEmpty {
                    sectionHeader(
                        String(localized: "global.needsYou.inProgress", defaultValue: "In Progress"),
                        symbol: "bolt.fill",
                        tint: .blue
                    )
                    ForEach(inProgressEntries) { entry in
                        inProgressRow(entry)
                    }
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.bottom, 10)
    }

    private func sectionHeader(_ title: String, symbol: String, tint: Color) -> some View {
        Label(title, systemImage: symbol)
            .font(.caption.weight(.semibold))
            .foregroundStyle(tint)
            .padding(.top, 6)
            .accessibilityAddTraits(.isHeader)
    }

    private func waitingRow(_ entry: WaitingEntry) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Button {
                isExpanded = false
                open(entry.item)
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 8) {
                        Image(systemName: Self.symbol(.waiting))
                            .foregroundStyle(Self.tint(.waiting))
                            .accessibilityHidden(true)
                        Text(verbatim: entry.item.title)
                            .foregroundStyle(.primary)
                            .fontWeight(.medium)
                        if let seatName = entry.seatName {
                            Text(verbatim: "@\(seatName)")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(Color.accentColor)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(Color.accentColor.opacity(0.14), in: Capsule())
                        } else if let detail = entry.item.detail {
                            Text(verbatim: detail)
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                        Text(String(localized: "global.needsYou.reply", defaultValue: "Reply"))
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Self.tint(.waiting))
                    }
                    if let promptText = entry.prompt?.text.trimmingCharacters(in: .whitespacesAndNewlines), !promptText.isEmpty {
                        Text(verbatim: promptText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                            .padding(.leading, 24)
                    }
                }
                .font(.callout)
                .lineLimit(1)
                .frame(maxWidth: .infinity, minHeight: Self.rowHeight, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .combine)

            if let prompt = entry.prompt {
                inlinePromptActions(prompt, entry: entry)
            }
        }
    }

    @ViewBuilder
    private func inlinePromptActions(_ prompt: GlobalChatPrompt, entry: WaitingEntry) -> some View {
        if prompt.kind == .permission, let onAnswerPrompt {
            HStack(spacing: 8) {
                if prompt.reportsWholeCommand {
                    actionChip(
                        String(localized: "global.ask.allow", defaultValue: "Allow"),
                        prominent: true
                    ) {
                        onAnswerPrompt(prompt.id, true)
                    }
                } else {
                    actionChip(
                        String(localized: "global.needsYou.review", defaultValue: "Review"),
                        prominent: true
                    ) {
                        isExpanded = false
                        open(entry.item)
                    }
                }
                actionChip(
                    String(localized: "global.ask.deny", defaultValue: "Deny"),
                    prominent: false
                ) {
                    onAnswerPrompt(prompt.id, false)
                }
                Spacer(minLength: 0)
            }
            .padding(.leading, 24)
        } else if prompt.kind == .question, let onPickPrompt {
            if let labels = prompt.optionLabels, !labels.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(Array(labels.prefix(6).enumerated()), id: \.offset) { idx, label in
                            let number = idx + 1
                            actionChip("\(number). \(label)", prominent: false) {
                                onPickPrompt(prompt.id, number)
                            }
                            .accessibilityLabel(label.isEmpty
                                ? String(localized: "global.pick.option", defaultValue: "Option \(number)")
                                : label)
                        }
                    }
                }
                .padding(.leading, 24)
            } else if let optionCount = prompt.optionCount, optionCount > 0 {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(1...min(optionCount, 9), id: \.self) { number in
                            actionChip("\(number)", prominent: false) {
                                onPickPrompt(prompt.id, number)
                            }
                            .accessibilityLabel(String(localized: "global.pick.option", defaultValue: "Option \(number)"))
                        }
                    }
                }
                .padding(.leading, 24)
            }
        }
    }

    @ViewBuilder
    private func pendingCardRow(_ entry: CardEntry) -> some View {
        switch entry.card.content {
        case let .ask(ask):
            decisionCardContainer(
                item: entry.item,
                symbol: "questionmark.bubble.fill",
                tint: .orange,
                title: ask.workspaceTitle,
                detail: ask.provider?.title ?? ask.surfaceTitle,
                summary: ask.question
            ) {
                if let onChooseAsk {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(Array(ask.options.enumerated()), id: \.offset) { index, option in
                                actionChip(option, prominent: index == 0) {
                                    onChooseAsk(entry.card.id, index)
                                }
                            }
                            if let onDismissCard {
                                actionChip(
                                    String(localized: "global.agentAsk.dismiss", defaultValue: "Dismiss"),
                                    prominent: false
                                ) {
                                    onDismissCard(entry.card.id)
                                }
                            }
                        }
                    }
                } else if let onDismissCard {
                    actionChip(
                        String(localized: "global.agentAsk.dismiss", defaultValue: "Dismiss"),
                        prominent: false
                    ) {
                        onDismissCard(entry.card.id)
                    }
                }
            }
        case let .followUp(action):
            decisionCardContainer(
                item: entry.item,
                symbol: "paperplane.fill",
                tint: .orange,
                title: action.workspaceTitle,
                detail: action.surfaceTitle,
                summary: action.text
            ) {
                HStack(spacing: 8) {
                    if let onDeliverCard {
                        actionChip(
                            String(localized: "global.action.send", defaultValue: "Send It"),
                            prominent: true
                        ) {
                            onDeliverCard(action.id)
                        }
                    }
                    if let onDismissCard {
                        actionChip(
                            String(localized: "global.action.skip", defaultValue: "Don’t Send"),
                            prominent: false
                        ) {
                            onDismissCard(action.id)
                        }
                    }
                    Spacer(minLength: 0)
                }
            }
        case let .task(task):
            decisionCardContainer(
                item: entry.item,
                symbol: "play.circle.fill",
                tint: .orange,
                title: task.title,
                detail: task.repositoryName,
                summary: task.prompt
            ) {
                HStack(spacing: 8) {
                    if let onStartTask, task.source != .unsupported {
                        actionChip(
                            String(localized: "global.task.start", defaultValue: "Start"),
                            prominent: true
                        ) {
                            onStartTask(task.id, task.source)
                        }
                    }
                    if let onDismissCard {
                        actionChip(
                            String(localized: "global.task.cancel", defaultValue: "Cancel"),
                            prominent: false
                        ) {
                            onDismissCard(task.id)
                        }
                    }
                    Spacer(minLength: 0)
                }
            }
        case let .ship(ship):
            decisionCardContainer(
                item: entry.item,
                symbol: "arrow.triangle.merge",
                tint: .green,
                title: ship.workspaceTitle,
                detail: "\(ship.label) #\(ship.number)",
                summary: nil
            ) {
                HStack(spacing: 8) {
                    if let onDeliverCard {
                        actionChip(
                            String(localized: "global.ship.ship", defaultValue: "Ship"),
                            prominent: true
                        ) {
                            onDeliverCard(entry.card.id)
                        }
                    }
                    if let onDismissCard {
                        actionChip(
                            String(localized: "global.ship.hold", defaultValue: "Hold"),
                            prominent: false
                        ) {
                            onDismissCard(entry.card.id)
                        }
                    }
                    Spacer(minLength: 0)
                }
            }
        case .unsupported:
            EmptyView()
        }
    }

    private func usageLimitRow(_ entry: LimitEntry) -> some View {
        let summary = entry.limit.notice.trimmingCharacters(in: .whitespacesAndNewlines)
        return decisionCardContainer(
            item: entry.item,
            symbol: Self.symbol(.usageLimit),
            tint: Self.tint(.usageLimit),
            title: entry.action.workspaceTitle,
            detail: entry.limit.provider.title,
            summary: summary.isEmpty ? nil : summary
        ) {
            HStack(spacing: 8) {
                if entry.limit.resumeAt == nil, entry.limit.resetsAt != nil, let onDeliverCard {
                    actionChip(
                        String(localized: "global.needsYou.resume", defaultValue: "Resume"),
                        prominent: true
                    ) {
                        onDeliverCard(entry.action.id)
                    }
                }
                if let onDismissCard {
                    actionChip(
                        entry.limit.resumeAt == nil
                            ? String(localized: "global.limit.dismiss", defaultValue: "Dismiss")
                            : String(localized: "global.limit.cancel", defaultValue: "Don’t Resume"),
                        prominent: false
                    ) {
                        onDismissCard(entry.action.id)
                    }
                }
                Spacer(minLength: 0)
            }
        }
    }

    private func decisionCardContainer<Actions: View>(
        item: Item,
        symbol: String,
        tint: Color,
        title: String,
        detail: String?,
        summary: String?,
        @ViewBuilder actions: () -> Actions
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Button {
                isExpanded = false
                open(item)
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 8) {
                        Image(systemName: symbol)
                            .foregroundStyle(tint)
                            .accessibilityHidden(true)
                        Text(verbatim: title)
                            .foregroundStyle(.primary)
                            .fontWeight(.medium)
                        if let detail, !detail.isEmpty {
                            Text(verbatim: detail)
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                            .accessibilityHidden(true)
                    }
                    if let summary, !summary.isEmpty {
                        Text(verbatim: summary)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                            .padding(.leading, 24)
                    }
                }
                .font(.callout)
                .lineLimit(1)
                .frame(maxWidth: .infinity, minHeight: Self.rowHeight, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .combine)

            actions()
                .padding(.leading, 24)
        }
    }

    private func proofDoneRow(_ entry: ProofDoneEntry) -> some View {
        let style = Self.proofVerdictStyle(entry.verdict)
        let hasReceipts = !entry.receipts.isEmpty
        let isRowExpanded = hasReceipts && expandedProofEntryIDs.contains(entry.id)
        let summaryText: String? = {
            if let receipt = entry.topReceipt {
                let trimmed = receipt.summary.trimmingCharacters(in: .whitespacesAndNewlines)
                let base = trimmed.isEmpty ? (receipt.command?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "") : trimmed
                if let exitCode = receipt.exitCode {
                    return base.isEmpty ? "exit \(exitCode)" : "\(base) · exit \(exitCode)"
                }
                return base.isEmpty ? nil : base
            }
            let detail = entry.detail?.trimmingCharacters(in: .whitespacesAndNewlines)
            return (detail?.isEmpty == false) ? detail : nil
        }()
        return VStack(alignment: .leading, spacing: 6) {
            Button {
                if hasReceipts {
                    if expandedProofEntryIDs.contains(entry.id) {
                        expandedProofEntryIDs.remove(entry.id)
                    } else {
                        expandedProofEntryIDs.insert(entry.id)
                    }
                } else {
                    openProofEntry(entry)
                }
            } label: {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Image(systemName: style.symbol)
                            .foregroundStyle(style.tint)
                            .accessibilityHidden(true)
                        Text(verbatim: entry.title)
                            .foregroundStyle(.primary)
                            .fontWeight(.medium)
                        if let seatName = entry.seatName, !seatName.isEmpty {
                            Text(verbatim: "@\(seatName)")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(Color.accentColor)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(Color.accentColor.opacity(0.14), in: Capsule())
                        }
                        Spacer(minLength: 4)
                        Text(verbatim: style.label)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(style.tint)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(style.tint.opacity(0.14), in: Capsule())
                            .lineLimit(1)
                        if hasReceipts {
                            Image(systemName: isRowExpanded ? "chevron.up" : "chevron.down")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .accessibilityHidden(true)
                        }
                    }
                    if !isRowExpanded, let summaryText {
                        HStack(spacing: 6) {
                            Text(verbatim: summaryText)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                            if entry.receipts.count > 1 {
                                Text(String(
                                    localized: "global.proof.receiptCount",
                                    defaultValue: "\(entry.receipts.count) checks"
                                ))
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                            }
                        }
                        .padding(.leading, 24)
                    }
                }
                .font(.callout)
                .lineLimit(1)
                .padding(.vertical, 4)
                .frame(maxWidth: .infinity, minHeight: Self.rowHeight, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .combine)
            .accessibilityHint(
                hasReceipts
                    ? (isRowExpanded
                        ? String(localized: "global.proof.collapseReceipts", defaultValue: "Hides proof receipts.")
                        : String(localized: "global.proof.expandReceipts", defaultValue: "Shows all proof receipts."))
                    : ""
            )

            if isRowExpanded {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(entry.receipts) { receipt in
                        proofReceiptCard(receipt)
                    }
                    HStack {
                        actionChip(
                            String(localized: "global.proof.openWorkspace", defaultValue: "Open Workspace"),
                            prominent: false
                        ) {
                            openProofEntry(entry)
                        }
                        Spacer(minLength: 0)
                    }
                }
                .padding(.leading, 24)
                .padding(.bottom, 4)
                .transition(.opacity)
            }
        }
    }

    private func openProofEntry(_ entry: ProofDoneEntry) {
        isExpanded = false
        open(Item(
            id: "proof/\(entry.id)",
            kind: .ready,
            workspaceID: entry.workspaceID,
            surfaceID: entry.surfaceID,
            title: entry.title,
            detail: entry.detail
        ))
    }

    private func proofReceiptCard(_ receipt: UltronProofReceipt) -> some View {
        let style = Self.proofVerdictStyle(receipt.verdict)
        let kindLabel = Self.proofKindLabel(receipt.kind)
        let summary = receipt.summary.trimmingCharacters(in: .whitespacesAndNewlines)
        let command = receipt.command?.trimmingCharacters(in: .whitespacesAndNewlines)
        let artifactPath = receipt.artifactPath?.trimmingCharacters(in: .whitespacesAndNewlines)

        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                HStack(spacing: 3) {
                    Image(systemName: style.symbol)
                        .font(.caption2.weight(.semibold))
                        .accessibilityHidden(true)
                    Text(verbatim: receipt.verdict.rawValue)
                        .font(.caption2.weight(.semibold).monospaced())
                }
                .foregroundStyle(style.tint)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(style.tint.opacity(0.14), in: Capsule())

                Text(verbatim: kindLabel)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.primary.opacity(0.08), in: Capsule())

                Text(verbatim: style.label)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                Spacer(minLength: 4)

                if let exitCode = receipt.exitCode {
                    let exitTint: Color = exitCode == 0 ? .green : .red
                    Text(verbatim: "exit \(exitCode)")
                        .font(.caption2.weight(.medium).monospaced())
                        .foregroundStyle(exitTint)
                }
            }

            if !summary.isEmpty {
                Text(verbatim: summary)
                    .font(.caption)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let command, !command.isEmpty {
                Text(verbatim: "$ \(command)")
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let artifactPath, !artifactPath.isEmpty {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Image(systemName: "doc.text")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                    Text(verbatim: artifactPath)
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .accessibilityElement(children: .combine)
    }

    private func inProgressRow(_ entry: InProgressEntry) -> some View {
        Button {
            guard let workspaceID = entry.workspaceID else { return }
            isExpanded = false
            open(Item(
                id: "progress/\(entry.id)",
                kind: .ready,
                workspaceID: workspaceID,
                surfaceID: entry.surfaceID,
                title: entry.title,
                detail: entry.detail
            ))
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "bolt.fill")
                    .foregroundStyle(.blue)
                    .accessibilityHidden(true)
                Text(verbatim: entry.title)
                    .foregroundStyle(.primary)
                if let seatName = entry.seatName, !seatName.isEmpty {
                    Text(verbatim: "@\(seatName)")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(Color.accentColor.opacity(0.14), in: Capsule())
                }
                if let detail = entry.detail, !detail.isEmpty {
                    Text(verbatim: detail)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                if entry.workspaceID != nil {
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
        .disabled(entry.workspaceID == nil)
        .accessibilityElement(children: .combine)
    }

    // MARK: - Resolved Tab

    private func resolvedTab(_ entries: [ResolvedEntry]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if entries.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.title3)
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                    Text(String(localized: "global.needsYou.resolvedEmpty", defaultValue: "No resolved decisions yet."))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, minHeight: 72)
                .padding(.vertical, 8)
            } else {
                ForEach(entries) { entry in
                    resolvedRow(entry)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.bottom, 10)
    }

    private func resolvedRow(_ entry: ResolvedEntry) -> some View {
        let canOpen = entry.workspaceID != nil
        return Button {
            guard let workspaceID = entry.workspaceID else { return }
            isExpanded = false
            open(Item(
                id: "resolved/\(entry.id.uuidString)",
                kind: .ready,
                workspaceID: workspaceID,
                surfaceID: entry.surfaceID,
                title: entry.workspaceTitle,
                detail: entry.surfaceTitle
            ))
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Image(systemName: Self.resolvedSymbol(entry.kind))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    Text(verbatim: entry.workspaceTitle)
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    if let surfaceTitle = entry.surfaceTitle, !surfaceTitle.isEmpty {
                        Text(verbatim: surfaceTitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    Text(entry.resolvedAt, format: .relative(presentation: .named))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
                if !entry.summary.isEmpty {
                    Text(verbatim: entry.summary)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }
                HStack(spacing: 6) {
                    Text(verbatim: entry.outcome)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Self.toneColor(entry.outcomeTone))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Self.toneColor(entry.outcomeTone).opacity(0.14), in: Capsule())
                        .lineLimit(1)
                    Text(Self.resolverLabel(entry.resolvedBy))
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Color.primary.opacity(0.07), in: Capsule())
                        .lineLimit(1)
                    Spacer(minLength: 0)
                }
            }
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, minHeight: Self.rowHeight, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!canOpen)
        .accessibilityElement(children: .combine)
    }

    // MARK: - Shared Controls & Rows

    private func actionChip(_ title: String, prominent: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(verbatim: title)
                .font(.caption.weight(.semibold))
                .lineLimit(1)
                .foregroundStyle(prominent ? Color.white : Color.primary)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(
                    prominent ? Color.accentColor : Color.primary.opacity(0.09),
                    in: Capsule()
                )
                .frame(minWidth: 44, minHeight: Self.rowHeight)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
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

    // MARK: - Queue Builders

    private func buildWaitingEntries() -> [WaitingEntry] {
        var result: [WaitingEntry] = []
        for workspace in workspaces {
            for surface in workspace.surfaces {
                if surface.prompt != nil || surface.activity == .blocked {
                    let seat = surface.seatName?.trimmingCharacters(in: .whitespacesAndNewlines)
                    let item = Item(
                        id: "\(workspace.id.uuidString)/\(surface.id.uuidString)",
                        kind: .waiting,
                        workspaceID: workspace.id,
                        surfaceID: surface.id,
                        promptID: surface.prompt?.id,
                        title: workspace.title,
                        detail: workspace.surfaces.count > 1 ? surface.title : nil
                    )
                    result.append(WaitingEntry(
                        item: item,
                        prompt: surface.prompt,
                        seatName: (seat?.isEmpty == false) ? seat : nil
                    ))
                }
            }
        }
        return result
    }

    private func buildPendingCardEntries() -> [CardEntry] {
        cards.compactMap { card in
            guard card.state.isPending else { return nil }
            switch card.content {
            case let .ask(ask):
                let item = Item(
                    id: "card/\(card.id.uuidString)",
                    kind: .decision,
                    workspaceID: ask.workspaceID,
                    surfaceID: ask.surfaceID,
                    cardID: card.id,
                    title: ask.workspaceTitle,
                    detail: ask.provider?.title ?? ask.surfaceTitle
                )
                return CardEntry(card: card, item: item)
            case let .followUp(action):
                let item = Item(
                    id: "card/\(card.id.uuidString)",
                    kind: .decision,
                    workspaceID: action.workspaceID,
                    surfaceID: action.surfaceID,
                    cardID: card.id,
                    title: action.workspaceTitle,
                    detail: action.surfaceTitle
                )
                return CardEntry(card: card, item: item)
            case let .task(task):
                let item = Item(
                    id: "card/\(card.id.uuidString)",
                    kind: .decision,
                    workspaceID: card.id,
                    surfaceID: nil,
                    cardID: card.id,
                    title: task.title,
                    detail: task.repositoryName
                )
                return CardEntry(card: card, item: item)
            case let .ship(ship):
                let item = Item(
                    id: "card/\(card.id.uuidString)",
                    kind: .decision,
                    workspaceID: ship.workspaceID,
                    surfaceID: ship.surfaceID,
                    cardID: card.id,
                    title: ship.workspaceTitle,
                    detail: "\(ship.label) #\(ship.number)"
                )
                return CardEntry(card: card, item: item)
            case .unsupported:
                return nil
            }
        }
    }

    private func buildUsageLimitEntries() -> [LimitEntry] {
        usageLimits.compactMap { action in
            guard let limit = action.usageLimit else { return nil }
            let item = Item(
                id: "limit/\(action.id.uuidString)",
                kind: .usageLimit,
                workspaceID: action.workspaceID,
                surfaceID: action.surfaceID,
                title: action.workspaceTitle,
                detail: limit.provider.title
            )
            return LimitEntry(action: action, limit: limit, item: item)
        }
    }

    private func buildProofAttentionEntries() -> [ProofDoneEntry] {
        guard let digest else { return [] }
        var seenIDs = Set<String>()
        var result: [ProofDoneEntry] = []

        func appendEntry(_ entry: GlobalChatDigestEntry, verdict: UltronProofVerdict) {
            guard seenIDs.insert(entry.id).inserted else { return }
            let receipts = entry.proofReceipts ?? []
            let topReceipt = receipts.first(where: { $0.verdict == verdict }) ?? receipts.first
            result.append(ProofDoneEntry(
                id: entry.id,
                workspaceID: entry.workspaceID,
                surfaceID: entry.surfaceID,
                title: entry.title,
                detail: entry.detail,
                seatName: entry.seatName,
                verdict: verdict,
                topReceipt: topReceipt,
                receipts: receipts
            ))
        }

        for entry in digest.needsYouEntries ?? [] where entry.proofVerdict == .fail {
            appendEntry(entry, verdict: .fail)
        }
        for entry in digest.doneEntries ?? [] {
            guard let verdict = entry.proofVerdict, verdict == .cannotTell || verdict == .fail else {
                continue
            }
            appendEntry(entry, verdict: verdict)
        }
        return result
    }

    private func buildVerifiedProofEntries(excluding excludedIDs: Set<String>) -> [ProofDoneEntry] {
        guard let digest else { return [] }
        var seenIDs = excludedIDs
        var result: [ProofDoneEntry] = []
        for entry in digest.doneEntries ?? [] {
            guard entry.proofVerdict == .pass,
                  let receipts = entry.proofReceipts, !receipts.isEmpty,
                  seenIDs.insert(entry.id).inserted else {
                continue
            }
            result.append(ProofDoneEntry(
                id: entry.id,
                workspaceID: entry.workspaceID,
                surfaceID: entry.surfaceID,
                title: entry.title,
                detail: entry.detail,
                seatName: entry.seatName,
                verdict: .pass,
                topReceipt: receipts.first,
                receipts: receipts
            ))
        }
        return result
    }

    private static func proofKindLabel(_ kind: UltronProofKind) -> String {
        switch kind {
        case .build: String(localized: "global.proof.kind.build", defaultValue: "Build")
        case .test: String(localized: "global.proof.kind.test", defaultValue: "Test")
        case .browsee: String(localized: "global.proof.kind.browsee", defaultValue: "Browser")
        case .ax: String(localized: "global.proof.kind.ax", defaultValue: "AX")
        case .ci: String(localized: "global.proof.kind.ci", defaultValue: "CI")
        case .command: String(localized: "global.proof.kind.command", defaultValue: "Command")
        }
    }

    private static func proofVerdictStyle(_ verdict: UltronProofVerdict) -> (label: String, symbol: String, tint: Color) {
        switch verdict {
        case .pass:
            (
                String(localized: "global.proof.verdict.verified", defaultValue: "Verified"),
                "checkmark.seal.fill",
                .green
            )
        case .fail:
            (
                String(localized: "global.proof.verdict.failed", defaultValue: "Failed proof"),
                "xmark.octagon.fill",
                .red
            )
        case .cannotTell:
            (
                String(localized: "global.proof.verdict.unverified", defaultValue: "Unverified (cannot_tell)"),
                "questionmark.circle.fill",
                .orange
            )
        }
    }

    private func buildInProgressEntries() -> [InProgressEntry] {
        guard let digest else { return [] }
        if let entries = digest.inProgressEntries, !entries.isEmpty {
            return entries.map { entry in
                InProgressEntry(
                    id: entry.id,
                    workspaceID: entry.workspaceID,
                    surfaceID: entry.surfaceID,
                    title: entry.title,
                    detail: entry.detail,
                    seatName: entry.seatName
                )
            }
        }
        return digest.inProgressItems.enumerated().map { idx, title in
            let workspace = workspaces.first { $0.title == title }
            let workingSurface = workspace?.surfaces.first { $0.activity == .working } ?? workspace?.surfaces.first
            return InProgressEntry(
                id: "item-\(idx)-\(title)",
                workspaceID: workspace?.id,
                surfaceID: workingSurface?.id,
                title: title,
                detail: nil,
                seatName: workingSurface?.seatName
            )
        }
    }

    private func buildResolvedEntries() -> [ResolvedEntry] {
        var seen = Set<UUID>()
        var result: [ResolvedEntry] = []

        for decision in resolvedDecisions {
            seen.insert(decision.id)
            result.append(ResolvedEntry(
                id: decision.id,
                kind: decision.kind,
                workspaceID: decision.workspaceID,
                surfaceID: decision.surfaceID,
                workspaceTitle: decision.workspaceTitle,
                surfaceTitle: decision.surfaceTitle,
                summary: decision.summary,
                outcome: decision.outcome,
                outcomeTone: Self.outcomeTone(for: decision.outcome),
                resolvedBy: decision.resolvedBy,
                resolvedAt: decision.resolvedAt
            ))
        }

        for card in cards where !card.state.isPending && !seen.contains(card.id) {
            guard let entry = Self.resolvedEntry(from: card) else { continue }
            seen.insert(card.id)
            result.append(entry)
        }

        return result.sorted { $0.resolvedAt > $1.resolvedAt }
    }

    private static func resolvedEntry(from card: GlobalChatCard) -> ResolvedEntry? {
        let (outcomeText, tone, resolver) = cardOutcomeSummary(card.state)
        switch card.content {
        case let .followUp(action):
            return ResolvedEntry(
                id: card.id,
                kind: .followUp,
                workspaceID: action.workspaceID,
                surfaceID: action.surfaceID,
                workspaceTitle: action.workspaceTitle,
                surfaceTitle: action.surfaceTitle,
                summary: action.text,
                outcome: outcomeText,
                outcomeTone: tone,
                resolvedBy: resolver,
                resolvedAt: card.date
            )
        case let .task(task):
            return ResolvedEntry(
                id: card.id,
                kind: .task,
                workspaceID: nil,
                surfaceID: nil,
                workspaceTitle: task.repositoryName,
                surfaceTitle: task.title,
                summary: task.prompt,
                outcome: outcomeText,
                outcomeTone: tone,
                resolvedBy: resolver,
                resolvedAt: card.date
            )
        case let .ship(ship):
            return ResolvedEntry(
                id: card.id,
                kind: .ship,
                workspaceID: ship.workspaceID,
                surfaceID: ship.surfaceID,
                workspaceTitle: ship.workspaceTitle,
                surfaceTitle: "\(ship.label) #\(ship.number)",
                summary: "",
                outcome: outcomeText,
                outcomeTone: tone,
                resolvedBy: resolver,
                resolvedAt: card.date
            )
        case let .ask(ask):
            return ResolvedEntry(
                id: card.id,
                kind: .ask,
                workspaceID: ask.workspaceID,
                surfaceID: ask.surfaceID,
                workspaceTitle: ask.workspaceTitle,
                surfaceTitle: ask.provider?.title ?? ask.surfaceTitle,
                summary: ask.question,
                outcome: outcomeText,
                outcomeTone: tone,
                resolvedBy: resolver,
                resolvedAt: card.date
            )
        case .unsupported:
            return nil
        }
    }

    private static func cardOutcomeSummary(_ state: GlobalChatCardState) -> (String, OutcomeTone, GlobalChatResolvedDecision.Resolver) {
        switch state {
        case let .answered(choice):
            switch choice.lowercased() {
            case "send": return (String(localized: "global.card.sent", defaultValue: "Sent."), .positive, .companion)
            case "start": return (String(localized: "global.card.started", defaultValue: "Started."), .positive, .companion)
            case "ship": return (String(localized: "global.card.mergeRequested", defaultValue: "Asked its agent to merge. Waiting for the merge."), .positive, .companion)
            default: return (String(localized: "global.card.answered", defaultValue: "You answered “\(choice)”."), .positive, .companion)
            }
        case .shipped:
            return (String(localized: "global.card.shipped", defaultValue: "Merged."), .positive, .system)
        case .dismissed:
            return (String(localized: "global.card.dismissed", defaultValue: "Dismissed."), .neutral, .companion)
        case .replaced:
            return (String(localized: "global.card.replaced", defaultValue: "The agent asked again below."), .neutral, .system)
        case .closed:
            return (String(localized: "global.card.askClosed", defaultValue: "The agent closed this question."), .neutral, .system)
        case .superseded, .pending:
            return (String(localized: "global.card.superseded", defaultValue: "No longer current."), .neutral, .system)
        case .failed:
            return (String(localized: "global.card.notSent", defaultValue: "Not sent."), .negative, .system)
        }
    }

    private static func outcomeTone(for outcome: String) -> OutcomeTone {
        let lower = outcome.lowercased()
        if lower.contains("allow") || lower.contains("sent") || lower.contains("start") || lower.contains("ship")
            || lower.contains("merge") || lower.contains("resume") || lower.contains("pick") || lower.contains("answer") {
            return .positive
        }
        if lower.contains("deny") || lower.contains("denied") || lower.contains("fail") || lower.contains("reject") {
            return .negative
        }
        return .neutral
    }

    private static func toneColor(_ tone: OutcomeTone) -> Color {
        switch tone {
        case .positive: .green
        case .neutral: .secondary
        case .negative: .orange
        }
    }

    private static func resolverLabel(_ resolver: GlobalChatResolvedDecision.Resolver) -> String {
        switch resolver {
        case .companion: String(localized: "global.needsYou.resolver.companion", defaultValue: "Phone")
        case .terminal: String(localized: "global.needsYou.resolver.terminal", defaultValue: "Terminal")
        case .autopilot: String(localized: "global.needsYou.resolver.autopilot", defaultValue: "Autopilot")
        case .system: String(localized: "global.needsYou.resolver.system", defaultValue: "System")
        }
    }

    private static func resolvedSymbol(_ kind: GlobalChatResolvedDecision.Kind) -> String {
        switch kind {
        case .prompt: "hand.raised.fill"
        case .ask: "questionmark.bubble.fill"
        case .followUp: "paperplane.fill"
        case .task: "play.circle.fill"
        case .ship: "arrow.triangle.merge"
        case .usageLimit: "gauge.with.dots.needle.33percent"
        }
    }

    // MARK: - Kind Metadata

    private static func count(_ kind: Kind, _ count: Int) -> String {
        switch kind {
        case .waiting: String(localized: "global.needsYou.waitingCount", defaultValue: "\(count) waiting on you")
        case .decision, .usageLimit: String(localized: "global.needsYou.decisionsCount", defaultValue: "\(count) pending")
        case .ready: String(localized: "global.needsYou.readyCount", defaultValue: "\(count) ready")
        }
    }

    private static func heading(_ kind: Kind) -> String {
        switch kind {
        case .waiting: String(localized: "global.needsYou.waiting", defaultValue: "Waiting on You")
        case .decision: String(localized: "global.needsYou.decisions", defaultValue: "Pending Decisions")
        case .usageLimit: String(localized: "global.needsYou.usageLimits", defaultValue: "Usage Limits")
        case .ready: String(localized: "global.needsYou.ready", defaultValue: "Ready for Review")
        }
    }

    private static func symbol(_ kind: Kind) -> String {
        switch kind {
        case .waiting: "hand.raised.fill"
        case .decision: "checklist"
        case .usageLimit: "gauge.with.dots.needle.33percent"
        case .ready: "checkmark.seal.fill"
        }
    }

    private static func tint(_ kind: Kind) -> Color {
        switch kind {
        case .waiting: .orange
        case .decision: .orange
        case .usageLimit: .orange
        case .ready: .green
        }
    }
}
