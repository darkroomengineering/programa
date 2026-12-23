import Foundation

/// Stands between a terminal's raw output, which any program can write, and the phone's terminal engine.
///
/// The engine only ever sees whole sequences: a control sequence is held until its last byte, so where the output was
/// split never matters. Images (Sixel, Kitty), every other device string, titles, links, notifications and clipboard
/// commands stop here. It keeps at most `maximumCommandBytes`, however long an unfinished sequence gets.
nonisolated struct TerminalStreamFilter: Sendable {
    enum Piece: Sendable, Equatable {
        /// Text and control sequences, ending outside a sequence.
        case bytes([UInt8])
        /// One scalar the engine adds to the character before the cursor. The engine sets no limit on how long that
        /// character gets, so its owner checks before feeding this.
        case joiner([UInt8])
        /// An OSC color command: its number and what follows it.
        case color(Int, [UInt8])
    }

    static let maximumControlBytes = 256
    static let maximumCommandBytes = 16 * 1024
    /// The only OSC commands that go through: set or reset a palette color, the foreground, background or cursor color.
    static let colorCommands: Set<Int> = [4, 10, 11, 12, 104, 110, 111, 112]

    private enum State: Sendable {
        case ground
        /// After ESC, with any intermediate bytes in `held`.
        case escape
        /// After ESC [, with everything since in `held`.
        case control
        case overlongControl
        /// After ESC ], with everything since in `held`.
        case command
        case skippedCommand
        /// Sixel arrives in one of these. High bytes are its content, as in Ghostty.
        case deviceString
        /// APC, which carries Kitty images, and SOS and PM. High bytes 0x80 to 0x9f end it, as in Ghostty.
        case applicationString
    }

    private static let escape: UInt8 = 0x1b
    private static let bell: UInt8 = 0x07
    private static let abort: Set<UInt8> = [0x18, 0x1a]

    private var state = State.ground
    private var held: [UInt8] = []
    private var partial = PartialScalar()
    /// Between a program's "begin" and "end synchronized update". The engine never sees either: it would end the update
    /// itself from a timer on the main queue, while the engine runs elsewhere.
    private(set) var isDrawing = false
    /// The most new characters the engine can have added to its character table, which it never empties.
    private(set) var tableEntries = 0

    /// How much an unfinished sequence holds.
    var heldBytes: Int { held.count }

    mutating func pieces(of data: Data) -> [Piece] {
        var output = Output()
        for byte in data { read(byte, into: &output) }
        return output.finish()
    }

    private mutating func read(_ byte: UInt8, into output: inout Output) {
        if byte == Self.escape {
            if case .ground = state, partial.cancel() { put("\u{FFFD}", into: &output) }
            if case .command = state { finishCommand(into: &output) }
            enter(.escape)
            return
        }
        switch state {
        case .ground:
            readText(byte, into: &output)

        case .escape:
            switch byte {
            case 0x20...0x2f:
                // Real sequences have one. The rest are dropped whole.
                guard held.count < 4 else { return }
                held.append(byte)
            case 0x30...0x7e:
                if held.isEmpty, let next = Self.introduced(by: byte) { return enter(next) }
                finishEscape(byte, into: &output)
            default:
                readInsideSequence(byte, into: &output)
            }

        case .control:
            switch byte {
            case 0x20...0x3f:
                if held.count < Self.maximumControlBytes { held.append(byte) } else { enter(.overlongControl) }
            case 0x40...0x7e:
                finishControl(byte, into: &output)
            default:
                readInsideSequence(byte, into: &output)
            }

        case .overlongControl:
            if (0x40...0x7e).contains(byte) { enter(.ground) } else { readInsideSequence(byte, into: &output) }

        case .command:
            if byte == Self.bell {
                finishCommand(into: &output)
                enter(.ground)
            } else if Self.abort.contains(byte) {
                enter(.ground)
            } else if byte >= 0x20 {
                held.append(byte)
                if !mayBeColorCommand { enter(.skippedCommand) }
            }

        case .skippedCommand:
            if byte == Self.bell || Self.abort.contains(byte) { enter(.ground) }

        case .deviceString:
            if Self.abort.contains(byte) { enter(.ground) }

        case .applicationString:
            if Self.abort.contains(byte) {
                enter(.ground)
            } else if (0x80...0x9f).contains(byte) {
                enter(Self.introduced(byHigh: byte))
            }
        }
    }

    /// Bytes that mean the same anywhere in an escape or control sequence.
    private mutating func readInsideSequence(_ byte: UInt8, into output: inout Output) {
        switch byte {
        case 0x18, 0x1a: enter(.ground)
        case 0x00..<0x20: output.append(byte)
        case 0x80...0x9f: enter(Self.introduced(byHigh: byte))
        default: break
        }
    }

    private mutating func enter(_ next: State) {
        state = next
        held.removeAll(keepingCapacity: held.capacity <= Self.maximumControlBytes * 2)
    }

    /// The state an ESC and `byte` begin, or nil when they are a sequence of their own.
    private static func introduced(by byte: UInt8) -> State? {
        switch byte {
        case UInt8(ascii: "P"): .deviceString
        case UInt8(ascii: "X"), UInt8(ascii: "^"), UInt8(ascii: "_"): .applicationString
        case UInt8(ascii: "["): .control
        case UInt8(ascii: "]"): .command
        default: nil
        }
    }

    /// The one-byte forms of the same, 0x80 to 0x9f.
    private static func introduced(byHigh byte: UInt8) -> State {
        introduced(by: byte - 0x40) ?? .ground
    }

    // MARK: - Sequences

    private mutating func finishEscape(_ final: UInt8, into output: inout Output) {
        defer { enter(.ground) }
        if held.isEmpty {
            // The end of a string this filter already ended.
            if final == UInt8(ascii: "\\") { return }
            if final == UInt8(ascii: "c") {
                isDrawing = false
                output.append(Self.showCursor)
            }
        }
        output.append([Self.escape] + held + [final])
    }

    private mutating func finishControl(_ final: UInt8, into output: inout Output) {
        defer { enter(.ground) }
        switch final {
        case UInt8(ascii: "h"), UInt8(ascii: "l"):
            let modes = held.drop { (0x3c...0x3f).contains($0) }
            let parameters = modes.split(omittingEmptySubsequences: false) { $0 == 0x3b || $0 == 0x3a }
            let kept = parameters.filter { parameter in
                Int(String(decoding: parameter.prefix { (0x30...0x39).contains($0) }, as: UTF8.self)) != 2026
            }
            if kept.count < parameters.count {
                isDrawing = final == UInt8(ascii: "h")
                guard !kept.isEmpty else { return }
                held = Array(held.prefix(held.count - modes.count)) + kept.joined(separator: [0x3b])
            }
        case UInt8(ascii: "t"):
            // Moves, resizes and names the window.
            return
        case UInt8(ascii: "p") where held == [UInt8(ascii: "!")]:
            output.append(Self.showCursor)
        default:
            break
        }
        output.append([Self.escape, UInt8(ascii: "[")] + held + [final])
    }

    /// A reset shows the cursor, but the engine reports only the explicit command.
    private static let showCursor = Array("\u{1b}[?25h".utf8)

    private var commandNumber: Int? {
        Int(String(decoding: held.prefix { $0 != UInt8(ascii: ";") }, as: UTF8.self))
    }

    private var mayBeColorCommand: Bool {
        guard held.count <= Self.maximumCommandBytes else { return false }
        // The longest number has three digits, so the fourth byte settles it. Later ones needn't look again.
        guard held.count <= 4, held.last == UInt8(ascii: ";") || held.count == 4 else { return true }
        return commandNumber.map(Self.colorCommands.contains) ?? false
    }

    private func finishCommand(into output: inout Output) {
        guard let number = commandNumber, Self.colorCommands.contains(number) else { return }
        output.append(.color(number, Array(held.drop { $0 != UInt8(ascii: ";") }.dropFirst())))
    }

    // MARK: - Text

    private mutating func readText(_ byte: UInt8, into output: inout Output) {
        if byte < 0x80 {
            if partial.cancel() { put("\u{FFFD}", into: &output) }
            if byte != 0x7f { output.append(byte) }
            return
        }
        switch partial.add(byte) {
        case .incomplete: break
        case let .scalar(scalar): put(scalar, into: &output)
        case let .invalid(startsAnother):
            put("\u{FFFD}", into: &output)
            if startsAnother { readText(byte, into: &output) }
        }
    }

    private mutating func put(_ scalar: Unicode.Scalar, into output: inout Output) {
        guard !(0x80...0x9f).contains(scalar.value) else { return }
        let bytes = Array(String(scalar).utf8)
        if Self.joins(scalar) {
            // The scalar makes one new character, and one more if a joiner makes the next scalar join too.
            tableEntries += 2
            output.append(.joiner(bytes))
        } else {
            if scalar.value > 0xffff { tableEntries += 1 }
            output.append(bytes)
        }
    }

    /// Whether the engine may add `scalar` to the character before the cursor, whatever that is.
    static func joins(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case ..<0x300: return false
        // Hangul vowels and finals, then skin tones.
        case 0x1160...0x11ff, 0xd7b0...0xd7ff, 0x1f3fb...0x1f3ff: return true
        default: break
        }
        switch scalar.properties.generalCategory {
        case .nonspacingMark, .spacingMark, .enclosingMark, .format, .lineSeparator, .paragraphSeparator: return true
        default: return scalar.properties.canonicalCombiningClass != .notReordered
        }
    }

    /// Joins neighboring bytes into one piece.
    private struct Output {
        private var pieces: [Piece] = []
        private var bytes: [UInt8] = []

        mutating func append(_ byte: UInt8) { bytes.append(byte) }
        mutating func append(_ more: [UInt8]) { bytes += more }
        mutating func append(_ piece: Piece) {
            flush()
            pieces.append(piece)
        }

        mutating func finish() -> [Piece] {
            flush()
            return pieces
        }

        private mutating func flush() {
            guard !bytes.isEmpty else { return }
            pieces.append(.bytes(bytes))
            bytes = []
        }
    }

    /// A UTF-8 sequence whose last bytes haven't come.
    private struct PartialScalar: Sendable {
        enum Step {
            case incomplete
            case scalar(Unicode.Scalar)
            /// What came before is not a scalar. `startsAnother` when the byte itself is still to be read.
            case invalid(startsAnother: Bool)
        }

        private var missing = 0
        private var value: UInt32 = 0
        private var minimum: UInt32 = 0

        /// Forgets the sequence. Returns whether there was one.
        mutating func cancel() -> Bool {
            defer { missing = 0 }
            return missing > 0
        }

        mutating func add(_ byte: UInt8) -> Step {
            if missing > 0 {
                guard byte & 0xc0 == 0x80 else {
                    missing = 0
                    return .invalid(startsAnother: true)
                }
                value = value << 6 | UInt32(byte & 0x3f)
                missing -= 1
                guard missing == 0 else { return .incomplete }
                guard value >= minimum, let scalar = Unicode.Scalar(value) else { return .invalid(startsAnother: false) }
                return .scalar(scalar)
            }
            switch byte {
            case 0xc2...0xdf: (missing, value, minimum) = (1, UInt32(byte & 0x1f), 0x80)
            case 0xe0...0xef: (missing, value, minimum) = (2, UInt32(byte & 0x0f), 0x800)
            case 0xf0...0xf4: (missing, value, minimum) = (3, UInt32(byte & 0x07), 0x10000)
            default: return .invalid(startsAnother: false)
            }
            return .incomplete
        }
    }
}
