import Foundation

/// What the phone shows of a terminal, and whether it may. A stream and the Mac's answers to single questions both
/// change it, and an answer can arrive after something newer.
nonisolated enum TerminalScreenPhase: Equatable, Sendable {
    struct Screen: Equatable, Sendable {
        var text: String
        var styled: LiveTerminalStyledScreen?
        var columns: Int?
        var surfaceID: UUID
        var shownAt: ContinuousClock.Instant
    }

    /// The Mac's answer when asked once for the terminal's text.
    enum Answer: Sendable {
        case text(String, surfaceID: UUID)
        case authPrompt
        case failed(String)
    }

    case loading
    case live(Screen)
    case reconnecting(last: Screen?)
    case authPrompt(since: ContinuousClock.Instant)
    case unavailable(String)

    var isLocked: Bool {
        if case .authPrompt = self { true } else { false }
    }

    var screen: Screen? {
        switch self {
        case let .live(screen): screen
        case let .reconnecting(last): last
        case .loading, .authPrompt, .unavailable: nil
        }
    }

    var text: String? { screen?.text }

    /// The connection broke. A lock outlasts it: only the Mac says when a password prompt is done.
    mutating func disconnect() {
        if !isLocked { self = .reconnecting(last: screen) }
    }

    /// Takes in what the Mac answered to a question asked at `asked`. While a terminal streams, the stream alone says
    /// what it shows, and an answer can only lock it.
    mutating func apply(_ answer: Answer, asked: ContinuousClock.Instant, now: ContinuousClock.Instant, streams: Bool) {
        if case .authPrompt = answer {
            // Unless a screen from after the prompt is already here.
            if let screen, screen.shownAt > asked { return }
            self = .authPrompt(since: now)
            return
        }
        guard !streams else { return }
        // An answer from before the lock can hold the screen the lock hides.
        if case let .authPrompt(since) = self, asked < since { return }
        switch answer {
        case let .text(text, surfaceID):
            // Colors belong to the text they came with. Older ones would hide a prompt that the new text has.
            let next = Screen(
                text: text, styled: screen?.text == text ? screen?.styled : nil, columns: screen?.columns,
                surfaceID: surfaceID, shownAt: now
            )
            if case .reconnecting = self { self = .reconnecting(last: next) } else { self = .live(next) }
        case let .failed(label):
            if screen == nil { self = .unavailable(label) }
        case .authPrompt:
            break
        }
    }
}
