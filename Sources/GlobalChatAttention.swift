import Foundation

/// The rules that decide when the owner hears about an agent. Signals go in with a clock and settings, and effects
/// come out: no AppKit, no I/O, no timers. Rules that need more than a signal's own data (limits, sending) belong
/// to `GlobalChatOutbox`, which acts on the effects.
nonisolated enum GlobalChatAttention {
    struct Settings: Equatable, Sendable {
        /// How long prompts that open close together wait to go out as one alert.
        var batchWindow: TimeInterval = 5
    }

    struct Prompt: Equatable, Sendable {
        let promptID: UUID
        let workspaceID: UUID
        let surfaceID: UUID
        let workspaceTitle: String
        let agent: String?
        let body: String
    }

    struct Terminal: Equatable, Sendable {
        let workspaceID: UUID
        let surfaceID: UUID
        let workspaceTitle: String
        let agent: String?
    }

    enum Signal: Equatable, Sendable {
        case promptOpened(Prompt)
        /// The prompt was answered or went away before its alert left.
        case promptClosed(UUID)
        case turnCompleted(Terminal)
        /// Time passed. The background tick and the batch's wake both send it.
        case tick
    }

    /// One alert for the owner. `.waiting` always holds two or more prompts.
    enum Alert: Equatable, Sendable {
        case prompt(Prompt)
        case waiting([Prompt])
        case completed(Terminal)
    }

    enum Effect: Equatable, Sendable {
        case deliver(Alert)
        /// Send `.tick` at this time, so a batch goes out without waiting for the next background tick.
        case wake(at: Date)
    }

    /// Prompts wait one `batchWindow` after the first one opens, so several agents blocking together make one alert.
    enum State: Equatable, Sendable {
        case idle
        case collecting(deadline: Date, prompts: [Prompt])
    }

    static func reduce(
        _ state: State, _ signal: Signal, now: Date, settings: Settings
    ) -> (state: State, effects: [Effect]) {
        var effects: [Effect] = []
        var state = state
        if case let .collecting(deadline, prompts) = state, now >= deadline {
            effects.append(.deliver(alert(for: prompts)))
            state = .idle
        }
        switch signal {
        case .tick:
            break
        case let .promptOpened(prompt):
            var prompts: [Prompt] = []
            var deadline = now.addingTimeInterval(settings.batchWindow)
            if case let .collecting(current, waiting) = state {
                prompts = waiting.filter { $0.workspaceID != prompt.workspaceID || $0.surfaceID != prompt.surfaceID }
                deadline = current
            } else {
                effects.append(.wake(at: deadline))
            }
            state = .collecting(deadline: deadline, prompts: prompts + [prompt])
        case let .promptClosed(promptID):
            if case let .collecting(deadline, prompts) = state {
                let remaining = prompts.filter { $0.promptID != promptID }
                state = remaining.isEmpty ? .idle : .collecting(deadline: deadline, prompts: remaining)
            }
        case let .turnCompleted(terminal):
            effects.append(.deliver(.completed(terminal)))
        }
        return (state, effects)
    }

    private static func alert(for prompts: [Prompt]) -> Alert {
        prompts.count == 1 ? .prompt(prompts[0]) : .waiting(prompts)
    }
}

extension GlobalChatAttention.Alert {
    /// This alert over only the prompts `isOpen` still accepts, or nil when none is left. A batch left with one prompt
    /// becomes that prompt's own alert.
    func keepingPrompts(where isOpen: (GlobalChatAttention.Prompt) -> Bool) -> Self? {
        switch self {
        case let .prompt(prompt):
            return isOpen(prompt) ? self : nil
        case let .waiting(prompts):
            let kept = prompts.filter(isOpen)
            switch kept.count {
            case 0: return nil
            case 1: return .prompt(kept[0])
            default: return .waiting(kept)
            }
        case .completed:
            return self
        }
    }
}
