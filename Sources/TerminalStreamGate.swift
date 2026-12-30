import Darwin
import Foundation

/// Decides whether a terminal's output may leave the Mac.
///
/// A password prompt is a terminal that reads whole lines and doesn't echo them (`getpass`, `read -s`), the same rule
/// Ghostty uses for its lock icon. Echo alone says nothing: agents, editors and pagers turn it off with line reading
/// and draw what is typed themselves.
enum TerminalStreamGate: Equatable {
    struct LineMode: Equatable {
        let readsLines: Bool
        let echoes: Bool

        init(readsLines: Bool, echoes: Bool) {
            self.readsLines = readsLines
            self.echoes = echoes
        }

        /// Reads the mode a program set on the terminal whose master side is `descriptor`. Nil when it can't be read.
        init?(descriptor: Int32) {
            var attributes = termios()
            guard descriptor >= 0, tcgetattr(descriptor, &attributes) == 0 else { return nil }
            readsLines = attributes.c_lflag & tcflag_t(ICANON) != 0
            echoes = attributes.c_lflag & tcflag_t(ECHO) != 0
        }
    }

    case open
    case held(TerminalStreamFrame.Hold)

    /// Streams can still show the last screen of a terminal whose process has exited.
    static func evaluate(isSigningIn: Bool, lineMode: LineMode?) -> TerminalStreamGate {
        evaluateIfAvailable(isSigningIn: isSigningIn, lineMode: lineMode) ?? .open
    }

    /// Ultra requires a readable mode before treating a terminal as open.
    static func evaluateIfAvailable(isSigningIn: Bool, lineMode: LineMode?) -> TerminalStreamGate? {
        if isSigningIn { return .held(.authPrompt) }
        guard let lineMode else { return nil }
        if lineMode.readsLines, !lineMode.echoes { return .held(.passwordPrompt) }
        return .open
    }

    @MainActor
    static func evaluate(_ panel: TerminalPanel) -> TerminalStreamGate {
        evaluateIfAvailable(panel) ?? .open
    }

    @MainActor
    static func evaluateIfAvailable(_ panel: TerminalPanel) -> TerminalStreamGate? {
        evaluateIfAvailable(
            isSigningIn: panel.surface.activePromptHold()?.kind == .auth || panel.programStatus.root?.kind == .auth,
            lineMode: panel.surface.surface.flatMap { LineMode(descriptor: ghostty_surface_pty_master_fd($0)) }
        )
    }
}

/// A watched terminal, as the send loop needs it.
@MainActor
protocol TerminalStreamSource: AnyObject, Sendable {
    /// Starts journaling. Nil when the terminal can't be streamed now.
    func attach() -> TerminalStreamJournal?
    func check(readingCursor: Bool) -> TerminalStreamCheck
    /// The journal is the one to read the output after a `.ready` snapshot from.
    func snapshot(scrollbackRows: Int) -> (TerminalStreamSnapshot, TerminalStreamJournal?)
    func detach()
}

/// A terminal in an open workspace. Every call resolves it again, because it can close, move or become private.
@MainActor
final class TerminalStreamSurfaceSource: TerminalStreamSource {
    struct SnapshotStats {
        var milliseconds: [Double] = []
        var bytes: [Int] = []
    }

    /// Fewer scrollback rows are asked for when a snapshot is larger.
    static let seedBytesTarget = 512 * 1024

    private let workspaceID: UUID
    private let surfaceID: UUID
    private let isAllowed: @MainActor () -> Bool
    private let holder = UUID()
    private var context: SessionWALStore.Context?
    private var grid: (columns: UInt16, rows: UInt16)?
    private var isHeld = false
    /// How long each snapshot kept the main actor. The terminal's lock was held for less than that.
    private(set) var stats = SnapshotStats()

    init(workspaceID: UUID, surfaceID: UUID, isAllowed: @escaping @MainActor () -> Bool) {
        self.workspaceID = workspaceID
        self.surfaceID = surfaceID
        self.isAllowed = isAllowed
    }

    func attach() -> TerminalStreamJournal? {
        guard case .open = target(), let journal = TerminalStreamHub.shared.attach(surfaceID: surfaceID, holder: holder) else {
            return nil
        }
        context = GlobalWorkspaceAccess.shared.streamPanel(workspaceID: workspaceID, surfaceID: surfaceID)?.surface.outputStreamContext
        return journal
    }

    func detach() {
        context = nil
        TerminalStreamHub.shared.detach(surfaceID: surfaceID, holder: holder)
    }

    private enum Target {
        case open(TerminalPanel, ghostty_surface_t)
        case ended(TerminalStreamFrame.End)
    }

    private func target() -> Target {
        let access = GlobalWorkspaceAccess.shared
        guard isAllowed(), !access.isPrivate(workspaceID: workspaceID) else { return .ended(.disabled) }
        guard let panel = access.streamPanel(workspaceID: workspaceID, surfaceID: surfaceID),
              let handle = panel.surface.surface else { return .ended(.closed) }
        // A restored terminal registers its output tap again, and the old journal hears nothing more.
        if let context, panel.surface.outputStreamContext !== context { return .ended(.unavailable) }
        return .open(panel, handle)
    }

    func check(readingCursor: Bool) -> TerminalStreamCheck {
        switch target() {
        case let .ended(reason):
            return .ended(reason)
        case let .open(panel, handle):
            if case let .held(reason) = TerminalStreamGate.evaluate(panel) {
                // Whatever is printed during the hold must not be served to a phone that resumes from before it.
                if !isHeld { TerminalStreamHub.shared.renewEpoch(surfaceID: surfaceID) }
                isHeld = true
                return .held(reason)
            }
            isHeld = false
            let size = ghostty_surface_size(handle)
            if let grid, grid != (size.columns, size.rows) {
                TerminalStreamHub.shared.renewEpoch(surfaceID: surfaceID)
            }
            grid = (size.columns, size.rows)
            return .open(.init(columns: size.columns, rows: size.rows, cursor: readingCursor ? cursor(handle) : nil))
        }
    }

    func snapshot(scrollbackRows: Int) -> (TerminalStreamSnapshot, TerminalStreamJournal?) {
        let before = check(readingCursor: false)
        guard case .open = before, case let .open(_, handle) = target() else { return (.refused(before), nil) }

        var offset: UInt64 = 0
        var columns: UInt16 = 0
        var rows: UInt16 = 0
        let clock = ContinuousClock()
        let started = clock.now
        let exported = ghostty_surface_snapshot_vt(handle, UInt(scrollbackRows), &offset, &columns, &rows)
        let elapsed = clock.now - started
        defer { ghostty_string_free(exported) }
        guard let pointer = exported.ptr else { return (.notReady, nil) }
        stats.milliseconds.append(elapsed / .milliseconds(1))
        stats.bytes.append(Int(exported.len))

        // A program can turn echo off while the screen is being formatted.
        let after = check(readingCursor: false)
        guard case .open = after else { return (.refused(after), nil) }
        let limit = scrollbackRows > 0 ? Self.seedBytesTarget : TerminalStreamWire.maximumSeedBytes
        guard exported.len <= limit else { return (.tooLarge, nil) }
        guard let journal = TerminalStreamHub.shared.renewEpoch(surfaceID: surfaceID, from: offset) else {
            return (.stale, nil)
        }
        let seed = TerminalStreamSeed(
            epoch: journal.epoch, offset: offset,
            screen: .init(columns: columns, rows: rows, cursor: cursor(handle)),
            bytes: Data(bytes: pointer, count: Int(exported.len))
        )
        return (.ready(seed), journal)
    }

    private func cursor(_ handle: ghostty_surface_t) -> TerminalStreamCheck.Screen.Cursor {
        var x = 0.0, y = 0.0, width = 0.0, height = 0.0
        ghostty_surface_ime_point(handle, &x, &y, &width, &height)
        return .init(x: x, y: y)
    }
}
