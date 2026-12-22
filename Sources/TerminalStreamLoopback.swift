#if DEBUG
import Foundation
import os

/// The real send loop with a reader inside this process instead of a phone, for `debug.terminal_stream.open`. The
/// terminal, the journal, the gate and the frames are the ones a phone gets. The permission is the loopback's own.
final class TerminalStreamLoopback: Sendable {
    enum Status: String {
        case streaming, finished, disconnected
    }

    /// Holds as much as a slow connection would before a write waits.
    private final class Pipe: TerminalStreamSink {
        private struct Contents {
            var bytes = Data()
            var status = Status.streaming
        }

        private static let capacity = 256 * 1024
        private let contents = OSAllocatedUnfairLock(initialState: Contents())

        var isGone: Bool { contents.withLock { $0.status == .disconnected } }

        func write(_ data: Data) async throws {
            while true {
                let isDone = try contents.withLock { contents in
                    guard contents.status == .streaming else { throw CancellationError() }
                    guard contents.bytes.count < Self.capacity else { return false }
                    contents.bytes.append(data)
                    return true
                }
                if isDone { return }
                try await Task.sleep(for: .milliseconds(5))
            }
        }

        func finish() {
            contents.withLock { if $0.status == .streaming { $0.status = .finished } }
        }

        func disconnect() {
            contents.withLock {
                $0.status = .disconnected
                $0.bytes = Data()
            }
        }

        func read(max: Int) -> (Data, Status) {
            contents.withLock { contents in
                let bytes = Data(contents.bytes.prefix(max))
                contents.bytes = Data(contents.bytes.dropFirst(bytes.count))
                // What was written before the end is still to be read.
                return (bytes, contents.status == .finished && !contents.bytes.isEmpty ? .streaming : contents.status)
            }
        }
    }

    @MainActor
    private final class Permission {
        var isOn = true
    }

    private static let open = OSAllocatedUnfairLock(initialState: [UUID: TerminalStreamLoopback]())

    let id = UUID()
    private let pipe = Pipe()
    private let permission: Permission
    private let source: TerminalStreamSurfaceSource
    private let task: Task<Void, Never>

    @MainActor
    init(workspaceID: UUID, surfaceID: UUID, resume: TerminalStreamResume?) {
        let permission = Permission()
        let source = TerminalStreamSurfaceSource(workspaceID: workspaceID, surfaceID: surfaceID) { permission.isOn }
        self.permission = permission
        self.source = source
        let loop = TerminalStreamLoop(source: source, sink: pipe, resume: resume) { true }
        task = Task.detached { await loop.run() }
        Self.open.withLock { $0[id] = self }
    }

    static func find(_ id: UUID) -> TerminalStreamLoopback? {
        open.withLock { $0[id] }
    }

    func read(max: Int) -> (Data, Status) { pipe.read(max: max) }

    @MainActor
    var snapshots: TerminalStreamSurfaceSource.SnapshotStats { source.stats }

    @MainActor
    func setAllowed(_ isAllowed: Bool) { permission.isOn = isAllowed }

    /// Leaves the way a phone does, and waits until the terminal is let go of.
    func close() async {
        _ = Self.open.withLock { $0.removeValue(forKey: id) }
        pipe.disconnect()
        await task.value
    }
}
#endif
