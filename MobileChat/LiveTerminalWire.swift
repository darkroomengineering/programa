import Foundation

/// One frame of a `MobileChatRequest.liveTerminal` stream, framed like a push (`MobileChatWire.frame`).
nonisolated enum LiveTerminalFrame: Codable, Sendable, Equatable {
    /// The terminal's visible screen as it is now. Sent first, then again only when it changed.
    case screen(LiveTerminalScreen)
    /// Proves the stream is up while the screen is unchanged.
    case heartbeat
    /// The Mac closed the stream; nothing follows.
    case end(LiveTerminalEnd)
}

nonisolated struct LiveTerminalScreen: Codable, Sendable, Equatable {
    /// The terminal the stream resolved, which the phone names in its input requests.
    let surfaceID: UUID
    let title: String
    /// The visible rows as plain text. Colors and styles are not sent.
    let text: String
    let columns: Int?
    let rows: Int?
}

nonisolated enum LiveTerminalEnd: String, Codable, Sendable {
    /// The terminal is gone, private, or not shown to the phone.
    case unavailable
    /// A sign-in prompt is up; the Mac never shows or types into one from the phone.
    case authPrompt
}

/// What the phone types into the terminal. Never a raw key name: the Mac maps each case itself.
nonisolated enum LiveTerminalInput: Codable, Sendable, Equatable {
    /// Typed text. Line breaks and tabs act as Return and Tab keys, like `surface.send_text`.
    case text(String)
    /// One paste; the terminal decides how newlines arrive, like `surface.send_paste`.
    case paste(String)
    case key(LiveTerminalKey)
    /// Ctrl plus one letter, `a` to `z`.
    case control(String)
}

nonisolated enum LiveTerminalKey: String, Codable, Sendable, CaseIterable {
    case enter, tab, escape, backspace, up, down, left, right
    case ctrlC, ctrlD

    /// The key name `TerminalSurface.sendNamedKey` takes.
    var name: String {
        switch self {
        case .enter: "enter"
        case .tab: "tab"
        case .escape: "escape"
        case .backspace: "backspace"
        case .up: "up"
        case .down: "down"
        case .left: "left"
        case .right: "right"
        case .ctrlC: "ctrl+c"
        case .ctrlD: "ctrl+d"
        }
    }
}

extension LiveTerminalInput {
    static let maximumTextBytes = 4 * 1024
    /// Small enough that JSON escaping stays inside `MobileChatWire.maximumRequestBytes`.
    static let maximumPasteBytes = 6 * 1024

    /// Whether the Mac may deliver this input: bounded, and `control` names one ASCII letter.
    var isAcceptable: Bool {
        switch self {
        case let .text(text): !text.isEmpty && text.utf8.count <= Self.maximumTextBytes
        case let .paste(text): !text.isEmpty && text.utf8.count <= Self.maximumPasteBytes
        case .key: true
        case let .control(letter): letter.utf8.count == 1 && letter.utf8.allSatisfy { (0x61...0x7a).contains($0) }
        }
    }
}

/// A live terminal the phone holds open: the screens the Mac pushes, and a way to type back.
struct LiveTerminalSession: Sendable {
    let frames: AsyncThrowingStream<LiveTerminalFrame, Error>
    /// Delivers input to the terminal a screen named, in the order sent; false when the Mac refused it or could not be
    /// reached.
    let send: @Sendable (UUID, LiveTerminalInput) async -> Bool
}

/// Runs one delivery at a time in the order it was queued, so a fast typist's keys reach the Mac in order even though
/// each travels as its own request.
final class LiveTerminalInputQueue: @unchecked Sendable {
    private let deliver: @Sendable (UUID, LiveTerminalInput) async -> Bool
    private let lock = NSLock()
    private var tail: Task<Bool, Never>?

    init(deliver: @escaping @Sendable (UUID, LiveTerminalInput) async -> Bool) {
        self.deliver = deliver
    }

    func send(_ surface: UUID, _ input: LiveTerminalInput) async -> Bool {
        let task: Task<Bool, Never> = lock.withLock {
            let previous = tail
            let next = Task { [deliver] in
                _ = await previous?.value
                return await deliver(surface, input)
            }
            tail = next
            return next
        }
        return await task.value
    }
}
