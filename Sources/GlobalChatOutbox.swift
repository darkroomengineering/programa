import Foundation

/// What `GlobalChatAttention` decided, run through the limits that keep the phone from being flooded. Pure, so the
/// batching and the limits are testable with an injected clock.
nonisolated struct GlobalChatOutboxCore: Sendable {
    var settings = GlobalChatAttention.Settings()
    private(set) var attention = GlobalChatAttention.State.idle
    private var limiter = PhonePushLimiter()

    mutating func ingest(_ signal: GlobalChatAttention.Signal, now: Date) -> [GlobalChatAttention.Effect] {
        let step = GlobalChatAttention.reduce(attention, signal, now: now, settings: settings)
        attention = step.state
        return step.effects
    }

    /// The APNs alert to send now, or nil when the limiter refuses all of it. A batch goes out as one alert over the
    /// prompts that pass the per-prompt and per-terminal limits, and counts once against the Mac-wide cap.
    mutating func admit(_ alert: GlobalChatAttention.Alert, now: Date) -> APNsAlert? {
        switch alert {
        case let .prompt(prompt):
            return admitted([prompt], now: now).first.map(Self.alert)
        case let .waiting(prompts):
            let passed = admitted(prompts, now: now)
            switch passed.count {
            case 0: return nil
            case 1: return Self.alert(passed[0])
            default:
                return APNsAlert(
                    title: PhonePushText.title(workspace: "", agent: nil), body: PhonePushText.waitingBody(count: passed.count),
                    threadID: "waiting", collapseID: "waiting-\(passed[0].promptID.uuidString)", userInfo: [:]
                )
            }
        case let .completed(terminal):
            guard limiter.admit(
                kind: .completed, workspaceID: terminal.workspaceID, surfaceID: terminal.surfaceID, promptID: nil, now: now
            ) else { return nil }
            return APNsAlert(
                title: PhonePushText.title(workspace: terminal.workspaceTitle, agent: terminal.agent),
                body: PhonePushText.completedBody, threadID: terminal.workspaceID.uuidString,
                collapseID: "done-\(terminal.surfaceID.uuidString)",
                userInfo: ["workspaceID": terminal.workspaceID.uuidString, "surfaceID": terminal.surfaceID.uuidString]
            )
        }
    }

    private mutating func admitted(_ prompts: [GlobalChatAttention.Prompt], now: Date) -> [GlobalChatAttention.Prompt] {
        let ids = Set(limiter.admit(
            prompts: prompts.map { (workspaceID: $0.workspaceID, surfaceID: $0.surfaceID, promptID: $0.promptID) }, now: now
        ))
        return prompts.filter { ids.contains($0.promptID) }
    }

    private static func alert(_ prompt: GlobalChatAttention.Prompt) -> APNsAlert {
        APNsAlert(
            title: PhonePushText.title(workspace: prompt.workspaceTitle, agent: prompt.agent), body: prompt.body,
            threadID: prompt.workspaceID.uuidString, collapseID: "prompt-\(prompt.promptID.uuidString)",
            userInfo: [
                "workspaceID": prompt.workspaceID.uuidString, "surfaceID": prompt.surfaceID.uuidString,
                "promptID": prompt.promptID.uuidString,
            ]
        )
    }
}

/// The one place alerts for the owner leave the Mac. Signals from the agent hooks are queued and reduced on the next
/// main hop, never inside the hook's own mutation, and a 60 s tick runs whether or not the app is active.
@MainActor
final class GlobalChatOutbox {
    static let shared = GlobalChatOutbox()
    static let tickInterval: TimeInterval = 60

    private var core = GlobalChatOutboxCore()
    private var queue: [(signal: GlobalChatAttention.Signal, at: Date)] = []
    private var tick: DispatchSourceTimer?

    private init() {}

    func promptOpened(workspaceID: UUID, surfaceID: UUID, workspaceTitle: String, agent: String?, prompt: GlobalChatPrompt) {
        enqueue(.promptOpened(GlobalChatAttention.Prompt(
            promptID: prompt.id, workspaceID: workspaceID, surfaceID: surfaceID, workspaceTitle: workspaceTitle,
            agent: agent, body: PhonePushText.body(for: prompt)
        )))
    }

    func promptClosed(promptID: UUID) {
        enqueue(.promptClosed(promptID))
    }

    func turnCompleted(workspaceID: UUID, surfaceID: UUID, workspaceTitle: String, agent: String?) {
        enqueue(.turnCompleted(GlobalChatAttention.Terminal(
            workspaceID: workspaceID, surfaceID: surfaceID, workspaceTitle: workspaceTitle, agent: agent
        )))
    }

    private func enqueue(_ signal: GlobalChatAttention.Signal) {
        startTickIfNeeded()
        queue.append((signal, .now))
        if queue.count == 1 { Task { @MainActor [self] in drain() } }
    }

    private func drain() {
        let signals = queue
        queue.removeAll()
        for (signal, at) in signals { run(core.ingest(signal, now: at)) }
    }

    private func run(_ effects: [GlobalChatAttention.Effect]) {
        for effect in effects {
            switch effect {
            case let .deliver(alert):
                PhonePushNotifier.shared.deliver { [weak self] in
                    guard let self, let open = alert.keepingPrompts(where: {
                        GlobalWorkspaceAccess.shared.isShowing(promptID: $0.promptID, workspaceID: $0.workspaceID, surfaceID: $0.surfaceID)
                    }) else { return nil }
                    return self.core.admit(open, now: .now)
                }
            case let .wake(date):
                Task { @MainActor [self] in
                    try? await Task.sleep(for: .seconds(max(0, date.timeIntervalSinceNow)))
                    enqueue(.tick)
                }
            }
        }
    }

    /// Strict, unlike the active-only polling in `TabManager+GitMetadataPolling`, so the owner is reached while away.
    private func startTickIfNeeded() {
        guard tick == nil else { return }
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: .main)
        timer.schedule(deadline: .now() + Self.tickInterval, repeating: Self.tickInterval, leeway: .seconds(1))
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.enqueue(.tick) }
        }
        tick = timer
        timer.resume()
    }
}
