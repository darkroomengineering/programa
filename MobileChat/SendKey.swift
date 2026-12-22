import Foundation

/// What an edit to a multi-line draft means when the keyboard's return key says Send. A multi-line field answers
/// that key by adding a line break to the draft and reports no submit, so the break is the only sign of the key.
nonisolated enum SendKeyEdit: Equatable, Sendable {
    /// Any other edit. The draft stays as edited.
    case text
    /// The key was pressed on a blank draft. The draft goes back to this and nothing is sent.
    case ignored(String)
    /// The key was pressed. This is the draft to send, without the line break.
    case send(String)

    // SHORTCUT: SwiftUI reports text, not keys. ceiling: pasting or dictating exactly one line break at the end
    // also sends. upgrade: read the key in a UITextView if a draft is ever sent that way by surprise.
    init(before: String, after: String) {
        guard after == before + "\n" else {
            self = .text
            return
        }
        let isBlank = before.allSatisfy(\.isWhitespace)
        self = isBlank ? .ignored(before) : .send(before)
    }
}
