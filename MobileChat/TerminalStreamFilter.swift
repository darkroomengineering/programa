import Foundation

/// Stands between a terminal's raw output, which any program can write, and the phone's terminal engine.
///
/// The engine only ever sees whole sequences: a control sequence is held until its last byte, so where the output was
/// split never matters. Images (Sixel, Kitty), every other device string, titles, links, notifications and clipboard
/// commands stop here. It keeps at most `maximumCommandBytes`, however long an unfinished sequence gets.
///
/// The engine also runs commands that the Mac's terminal ignores, and reads some that both know differently. Either
/// would make the phone show other text than the Mac. So a control sequence is read the way Ghostty reads it
/// (`stream.zig`), and only the ones that change the screen go through, written so that the engine does the same.
nonisolated struct TerminalStreamFilter: Sendable {
    enum Piece: Sendable, Equatable {
        /// Text and control characters, ending outside a sequence.
        case bytes([UInt8])
        /// One whole control or escape sequence.
        case control([UInt8])
        /// One character, to be drawn this many times: at most a screenful and a line.
        case repeated([UInt8], Int)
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

    private let columns: Int
    private let rows: Int

    private var state = State.ground
    private var held: [UInt8] = []
    private var partial = PartialScalar()
    /// Between a program's "begin" and "end synchronized update". The engine never sees either: it would end the update
    /// itself from a timer on the main queue, while the engine runs elsewhere.
    private(set) var isDrawing = false
    /// The most new characters the engine can have added to its character table, which it never empties.
    private(set) var tableEntries = 0
    /// What the program set that Ghostty and the engine keep differently.
    private var modes = Modes()

    private struct Modes: Sendable {
        var wraps = true
        var wrapsBackward = false
        var hasSideMargins = false
        var startsLines = false
        var switchesColumns = false
        /// What is printed goes to a status line that no one draws.
        var printsToStatusLine = false
        /// What REP repeats: the last character printed, wherever the cursor went since.
        var lastPrinted: Unicode.Scalar?
    }

    init(columns: Int, rows: Int) {
        self.columns = columns
        self.rows = rows
    }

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
        let final = Character(Unicode.Scalar(final))
        switch (String(decoding: held, as: UTF8.self), final) {
        case ("", "c"):
            isDrawing = false
            modes = Modes()
            output.append(Self.showCursor)
            // The engine leaves the program's own screen as it was, with the cursor.
            output.append(control: "?47h")
            output.append(control: "2J")
            output.append(control: "?47l")
            output.append(escape: "c")
            output.append(control: "H")
        case ("", "8"):
            output.append(escape: "8")
            restoreModes(into: &output)
        case ("", "6"), ("", "7"), ("", "9"), ("", "D"), ("", "E"), ("", "H"), ("", "M"), ("", "n"), ("", "o"):
            output.append(escape: "\(final)")
        case ("#", "8"):
            // Fills the screen with E. Ghostty also drops the margins.
            output.append(control: "?6l")
            output.append(control: "r")
            if modes.hasSideMargins { output.append(control: "s") }
            output.append(escape: "#8")
        case ("(", "0"), ("(", "A"), ("(", "B"), (")", "0"), (")", "A"), (")", "B"),
             ("*", "0"), ("*", "A"), ("*", "B"), ("+", "0"), ("+", "A"), ("+", "B"):
            output.append(escape: String(decoding: held, as: UTF8.self) + "\(final)")
        default:
            break
        }
    }

    /// Commands with one number: how many times or how far. A zero means one, or nothing at all.
    private struct Counted {
        let final: String
        let maximum: KeyPath<TerminalStreamFilter, Int>?
        let runsForZero: Bool

        init(_ final: String, upTo maximum: KeyPath<TerminalStreamFilter, Int>? = nil, runsForZero: Bool = true) {
            self.final = final
            self.maximum = maximum
            self.runsForZero = runsForZero
        }
    }

    /// The engine repeats some of these far more often than its screen has room for, which a few bytes could use to
    /// keep the phone busy.
    private static func counted(_ command: String) -> Counted? {
        switch command {
        case "A", "B", "C", "D", "E", "F", "G", "`", "d": Counted(command)
        case "a", "e": Counted(command, runsForZero: false)
        case "k": Counted("A")
        case "j": Counted("D")
        case "I", "Z": Counted(command, upTo: \.columns, runsForZero: false)
        case "L", "M", "S", "T": Counted(command, upTo: \.rows, runsForZero: false)
        case "P": Counted(command, upTo: \.columns, runsForZero: false)
        case "@", "X", "'}", "'~": Counted(command, upTo: \.columns)
        default: nil
        }
    }

    private mutating func finishControl(_ final: UInt8, into output: inout Output) {
        defer { enter(.ground) }
        guard let sequence = ControlSequence(held) else { return }
        let numbers = sequence.numbers
        let command = sequence.marks + String(Unicode.Scalar(final))
        if command == "m" {
            // A separator at the end adds nothing. The engine would read a reset after it.
            let content = held.last == 0x3b && held.count > 1 ? held.dropLast() : held[...]
            return output.append(control: String(decoding: content, as: UTF8.self) + "m")
        }
        // Only colors and styles have parts within a number.
        guard !sequence.hasColon else { return }

        if let counted = Self.counted(command) {
            guard numbers.count <= 1 else { return }
            var count = numbers.first ?? 1
            guard count > 0 || counted.runsForZero else { return }
            if let maximum = counted.maximum { count = min(count, self[keyPath: maximum]) }
            return output.append(control: "\(count)\(counted.final)")
        }
        switch command {
        case "H", "f":
            guard numbers.count <= 2 else { return }
            output.append(control: "\(numbers.first ?? 1);\(numbers.dropFirst().first ?? 1)H")
        case "J", "?J":
            // Kitty's 22 clears the screen too, and keeps what was on it in the history.
            guard numbers.count <= 1, let kind = [0: 0, 1: 1, 2: 2, 3: 3, 22: 2][numbers.first ?? 0] else { return }
            output.append(control: "\(kind)J")
        case "K", "?K":
            guard numbers.count <= 1, (numbers.first ?? 0) <= 2 else { return }
            output.append(control: "\(numbers.first ?? 0)K")
        case "b":
            guard numbers.count <= 1, let last = modes.lastPrinted, !modes.printsToStatusLine else { return }
            var count = max(numbers.first ?? 1, 1)
            // More than a screenful looks the same as one that ends in the same column for 1-column ASCII without side margins.
            if !modes.hasSideMargins, last.value >= 0x20, last.value < 0x7f, count > columns * rows {
                count = columns * rows + (count - columns * rows) % columns
            }
            output.append(.repeated(Array(String(last).utf8), count))
        case "g":
            guard numbers.count <= 1, [0, 3].contains(numbers.first ?? 0) else { return }
            output.append(control: "\(numbers.first ?? 0)g")
        case "r":
            guard numbers.count <= 2, let (top, bottom) = Self.margins(numbers, within: rows) else { return }
            output.append(control: "\(top);\(bottom)r")
        case "s":
            if modes.hasSideMargins {
                guard numbers.count <= 2, let (left, right) = Self.margins(numbers, within: columns) else { return }
                output.append(control: "\(left);\(right)s")
                output.append(control: "H")
            } else if numbers.isEmpty {
                output.append(control: "s")
            }
        case "u":
            output.append(control: "u")
            restoreModes(into: &output)
        case "h", "l", "?h", "?l":
            for number in numbers { set(command, number, into: &output) }
        case "$}":
            if numbers == [0] || numbers == [1] { modes.printsToStatusLine = numbers == [1] }
        case "!p":
            guard numbers.isEmpty else { return }
            (modes.wraps, modes.wrapsBackward, modes.hasSideMargins) = (true, false, false)
            modes.printsToStatusLine = false
            output.append(Self.showCursor)
            output.append(control: "!p")
            output.append(control: "4l")
            for set in "()*+" { output.append(escape: "\(set)B") }
            output.append(0x0f)
            restoreModes(into: &output)
            output.append(.color(104, []))
        default:
            // Questions, keyboard and mouse settings, window commands, and everything Ghostty doesn't run.
            break
        }
    }

    /// The first and last line or column of a scrolling region, or nil when Ghostty ignores it.
    private static func margins(_ numbers: [Int], within size: Int) -> (Int, Int)? {
        let first = max(numbers.first ?? 0, 1)
        let given = numbers.dropFirst().first ?? 0
        let last = given == 0 ? size : min(given, size)
        return first < last ? (first, last) : nil
    }

    private mutating func set(_ command: String, _ number: Int, into output: inout Output) {
        let isOn = command.hasSuffix("h")
        if command.hasPrefix("?") {
            switch number {
            case 6, 25, 47, 1047, 1048, 1049: break
            case 7: modes.wraps = isOn
            case 45: modes.wrapsBackward = isOn
            case 69:
                // Turning them off also forgets where they were.
                if modes.hasSideMargins, !isOn { output.append(control: "s") }
                modes.hasSideMargins = isOn
            case 40:
                modes.switchesColumns = isOn
                return
            case 3:
                // 80 or 132 columns. The size is the Mac's to choose, and the rest of the command clears the screen.
                guard modes.switchesColumns else { return }
                output.append(control: "r")
                if modes.hasSideMargins { output.append(control: "s") }
                output.append(control: "2J")
                output.append(control: "H")
                return
            case 2026:
                isDrawing = isOn
                return
            default: return
            }
        } else if number == 20 {
            modes.startsLines = isOn
        } else if number != 4 {
            return
        }
        output.append(control: "\(command.dropLast())\(number)\(command.suffix(1))")
        if command.hasPrefix("?"), number == 6 { output.append(control: "H") }
        if !isOn, number == 1048 || number == 1049 { restoreModes(into: &output) }
    }

    /// The engine changes these when it restores the cursor or resets, and Ghostty leaves them as they are.
    private func restoreModes(into output: inout Output) {
        output.append(control: "?7\(modes.wraps ? "h" : "l")")
        output.append(control: "?45\(modes.wrapsBackward ? "h" : "l")")
        output.append(control: "?69\(modes.hasSideMargins ? "h" : "l")")
        output.append(control: "20\(modes.startsLines ? "h" : "l")")
    }

    /// What is between CSI and the last byte, read as Ghostty reads it.
    private struct ControlSequence {
        /// Ghostty drops a sequence with more numbers.
        static let maximumNumbers = 24

        /// The prefix and the bytes before the last one, which make it another command.
        var marks = ""
        /// A separator at the end adds no number.
        var numbers: [Int] = []
        var hasColon = false

        /// Nil when Ghostty would skip the whole sequence.
        init?(_ bytes: [UInt8]) {
            var rest = bytes[...]
            if let first = rest.first, (0x3c...0x3f).contains(first) {
                marks.unicodeScalars.append(Unicode.Scalar(first))
                rest.removeFirst()
            } else if rest.first == 0x3a {
                return nil
            }
            var number: Int?
            while let byte = rest.first, (0x30...0x3b).contains(byte) {
                rest.removeFirst()
                if byte >= 0x3a {
                    numbers.append(number ?? 0)
                    number = nil
                    hasColon = hasColon || byte == 0x3a
                } else {
                    number = min((number ?? 0) * 10 + Int(byte - 0x30), Int(UInt16.max))
                }
            }
            // Ghostty counts before the last number is in.
            guard numbers.count < Self.maximumNumbers, rest.allSatisfy({ (0x20...0x2f).contains($0) }) else { return nil }
            if let number { numbers.append(number) }
            // It keeps four of these, and no command has more than two.
            marks += String(decoding: rest, as: UTF8.self)
        }
    }

    /// A reset shows the cursor, but the engine reports only the explicit command.
    private static let showCursor = Piece.control(Array("\u{1b}[?25h".utf8))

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
            if byte == 0x09 {
                output.append(.control([byte]))
            } else if byte < 0x20 {
                output.append(byte)
            } else if byte != 0x7f, !modes.printsToStatusLine {
                modes.lastPrinted = Unicode.Scalar(byte)
                output.append(byte)
            }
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
        guard !(0x80...0x9f).contains(scalar.value), !modes.printsToStatusLine else { return }
        let bytes = Array(String(scalar).utf8)
        if Self.joins(scalar) {
            // The scalar makes one new character, and one more if a joiner makes the next scalar join too.
            tableEntries += 2
            output.append(.joiner(bytes))
        } else {
            modes.lastPrinted = scalar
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
        mutating func append(escape rest: String) { append(.control(Array("\u{1b}\(rest)".utf8))) }
        mutating func append(control rest: String) { append(escape: "[" + rest) }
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
