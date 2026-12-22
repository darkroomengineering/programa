import Foundation

/// Where a phone's copy of a terminal ends: every byte of the epoch's output before `offset` has been applied.
nonisolated struct TerminalStreamResume: Codable, Sendable, Equatable {
    let epoch: UUID
    let offset: UInt64
}

/// One frame of a `MobileChatRequest.terminalStream` answer. Offsets count the terminal's raw output in bytes.
nonisolated enum TerminalStreamFrame: Sendable, Equatable {
    /// Why the Mac sends nothing. `other` is a reason from a newer Mac.
    enum Hold: UInt8, Sendable {
        case other = 0, authPrompt, passwordPrompt, resizing
    }

    /// Why nothing follows. `other` is a reason from a newer Mac.
    enum End: UInt8, Sendable {
        case other = 0, unavailable, disabled, closed
    }

    /// Precedes every `snapshot` and `resumed`, and names the epoch their offsets belong to.
    case hello(version: UInt8, epoch: UUID)
    /// The resume point holds: `data` follows from `offset`.
    case resumed(offset: UInt64)
    /// A new screen of this grid follows, as `seedBytes` bytes of `seed` and then `data` from `offset`.
    case snapshot(offset: UInt64, columns: UInt16, rows: UInt16, seedBytes: UInt32)
    /// The next bytes that rebuild the screen. They can end inside an escape sequence that `data` completes.
    case seed(Data)
    case data(offset: UInt64, Data)
    case hold(Hold)
    /// Sent while nothing else is, so a silent connection is a lost one.
    case heartbeat
    case end(End)
}

/// The binary form of `TerminalStreamFrame`: the body's length as four big-endian bytes, one type byte, the payload.
/// The length covers the type byte. Integers are big-endian.
nonisolated enum TerminalStreamWire {
    static let version: UInt8 = 1
    static let headerBytes = 4
    /// The most terminal bytes one `seed` or `data` frame carries.
    static let maximumContentBytes = 64 * 1024
    static let maximumBodyBytes = 1 + 8 + maximumContentBytes
    static let maximumSeedBytes = 4 * 1024 * 1024
    static let maximumGridCells = 1 << 21
    static let heartbeatSeconds = 5
    /// The code and reason the Mac closes a stream's connection with to discard what it queued: a hold began, or the
    /// permission went away. The phone asks again at once and hears why.
    static let interruptedCode: Int64 = 2
    static let interruptedReason = "programa.stream-interrupted"

    enum Malformed: Error, Equatable {
        case length, payload
    }

    private enum Kind: UInt8 {
        case hello = 1, resumed, snapshot, seed, data, hold, heartbeat, end
    }

    static func encode(_ frame: TerminalStreamFrame) -> Data {
        var body = Data()
        func put(_ value: some FixedWidthInteger) {
            withUnsafeBytes(of: value.bigEndian) { body.append(contentsOf: $0) }
        }
        switch frame {
        case let .hello(version, epoch):
            put(Kind.hello.rawValue)
            put(version)
            withUnsafeBytes(of: epoch.uuid) { body.append(contentsOf: $0) }
        case let .resumed(offset):
            put(Kind.resumed.rawValue)
            put(offset)
        case let .snapshot(offset, columns, rows, seedBytes):
            put(Kind.snapshot.rawValue)
            put(offset)
            put(columns)
            put(rows)
            put(seedBytes)
        case let .seed(bytes):
            put(Kind.seed.rawValue)
            body.append(bytes)
        case let .data(offset, bytes):
            put(Kind.data.rawValue)
            put(offset)
            body.append(bytes)
        case let .hold(reason):
            put(Kind.hold.rawValue)
            put(reason.rawValue)
        case .heartbeat:
            put(Kind.heartbeat.rawValue)
        case let .end(reason):
            put(Kind.end.rawValue)
            put(reason.rawValue)
        }
        var framed = withUnsafeBytes(of: UInt32(body.count).bigEndian) { Data($0) }
        framed.append(body)
        return framed
    }

    /// The size of the body that follows `header`. Checked before anything is allocated for it.
    static func bodyLength(_ header: Data) throws -> Int {
        guard header.count == headerBytes else { throw Malformed.length }
        let length = header.reduce(0) { $0 << 8 | Int($1) }
        guard (1...maximumBodyBytes).contains(length) else { throw Malformed.length }
        return length
    }

    /// Returns nil for a type this version doesn't know, which the reader skips.
    static func decode(_ body: Data) throws -> TerminalStreamFrame? {
        guard body.count <= maximumBodyBytes, let type = body.first else { throw Malformed.length }
        guard let kind = Kind(rawValue: type) else { return nil }
        var rest = body.dropFirst()

        func take<Value: FixedWidthInteger>(_: Value.Type = Value.self) throws -> Value {
            let size = MemoryLayout<Value>.size
            guard rest.count >= size else { throw Malformed.payload }
            defer { rest = rest.dropFirst(size) }
            return rest.prefix(size).reduce(0) { $0 << 8 | Value($1) }
        }
        func content() throws -> Data {
            guard (1...maximumContentBytes).contains(rest.count) else { throw Malformed.payload }
            defer { rest = Data() }
            return Data(rest)
        }

        let frame: TerminalStreamFrame
        switch kind {
        case .hello:
            let version: UInt8 = try take()
            guard rest.count >= 16 else { throw Malformed.payload }
            var uuid = UUID().uuid
            withUnsafeMutableBytes(of: &uuid) { $0.copyBytes(from: rest.prefix(16)) }
            // A newer version may add fields after these.
            return .hello(version: version, epoch: UUID(uuid: uuid))
        case .resumed:
            frame = .resumed(offset: try take())
        case .snapshot:
            let offset: UInt64 = try take()
            let columns: UInt16 = try take()
            let rows: UInt16 = try take()
            let seedBytes: UInt32 = try take()
            guard columns > 0, rows > 0, Int(columns) * Int(rows) <= maximumGridCells,
                  seedBytes <= maximumSeedBytes else { throw Malformed.payload }
            frame = .snapshot(offset: offset, columns: columns, rows: rows, seedBytes: seedBytes)
        case .seed:
            frame = .seed(try content())
        case .data:
            let offset: UInt64 = try take()
            let bytes = try content()
            guard !offset.addingReportingOverflow(UInt64(bytes.count)).overflow else { throw Malformed.payload }
            frame = .data(offset: offset, bytes)
        case .hold:
            frame = .hold(.init(rawValue: try take()) ?? .other)
        case .heartbeat:
            frame = .heartbeat
        case .end:
            frame = .end(.init(rawValue: try take()) ?? .other)
        }
        guard rest.isEmpty else { throw Malformed.payload }
        return frame
    }
}
