#if DEBUG
import SwiftTerm
import SwiftUI

/// INC-2106 spike: renders a Mac terminal's raw PTY bytes in SwiftTerm. Read-only: keystrokes go nowhere.
struct LiveTerminalView: View {
    let stream: AsyncThrowingStream<TerminalStreamFrame, Error>
    @State private var status = "Connecting"
    @State private var grid: (columns: Int, rows: Int)?
    @State private var feed = LiveTerminalFeed()

    var body: some View {
        VStack(spacing: 0) {
            ScrollView([.horizontal, .vertical]) {
                LiveTerminalRepresentable(feed: feed, grid: grid)
                    .frame(width: feed.size.width, height: feed.size.height)
            }
            Text(verbatim: status).font(.caption).foregroundStyle(.secondary).padding(6)
        }
        .task {
            do {
                for try await frame in stream {
                    switch frame {
                    case let .hello(columns, rows): grid = (columns, rows); status = "Live \(columns)x\(rows)"
                    case let .bytes(data): feed.feed(data)
                    case .end: status = "Ended"
                    }
                }
                if status.hasPrefix("Live") { status = "Disconnected" }
            } catch {
                status = "Unavailable"
            }
        }
    }
}

@MainActor
final class LiveTerminalFeed {
    let view = TerminalView(frame: .init(x: 0, y: 0, width: 600, height: 400))
    private let delegate = ReadOnlyDelegate()
    private(set) var size = CGSize(width: 600, height: 400)

    init() { view.terminalDelegate = delegate }

    func feed(_ data: Data) { view.feed(byteArray: ArraySlice([UInt8](data))) }

    /// Sizes the emulator to the Mac's grid; the bytes are laid out for it.
    func fit(columns: Int, rows: Int) {
        view.getTerminal().resize(cols: columns, rows: rows)
        let frame = view.getOptimalFrameSize()
        view.frame = frame
        size = frame.size
    }
}

private final class ReadOnlyDelegate: NSObject, TerminalViewDelegate {
    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {}
    func setTerminalTitle(source: TerminalView, title: String) {}
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    func send(source: TerminalView, data: ArraySlice<UInt8>) {}
    func scrolled(source: TerminalView, position: Double) {}
    func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {}
    func bell(source: TerminalView) {}
    func clipboardCopy(source: TerminalView, content: Data) {}
    func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {}
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
}

private struct LiveTerminalRepresentable: UIViewRepresentable {
    let feed: LiveTerminalFeed
    let grid: (columns: Int, rows: Int)?

    func makeUIView(context: Context) -> TerminalView { feed.view }

    func updateUIView(_ view: TerminalView, context: Context) {
        if let grid { feed.fit(columns: grid.columns, rows: grid.rows) }
    }
}

/// The shared chat screen opens the live view through this hook so it never depends on the iPhone client.
@MainActor
enum LiveTerminalLauncher {
    static func install(_ store: CompanionStore) {
        PhoneTerminalStreamHook.makeView = { workspaceID, surfaceID in
            AnyView(LiveTerminalLoader(store: store, workspaceID: workspaceID, surfaceID: surfaceID))
        }
    }
}

private struct LiveTerminalLoader: View {
    let store: CompanionStore
    let workspaceID: UUID
    let surfaceID: UUID
    @State private var stream: AsyncThrowingStream<TerminalStreamFrame, Error>?

    var body: some View {
        Group {
            if let stream { LiveTerminalView(stream: stream) } else { ProgressView() }
        }
        .task { stream = await store.streamTerminal(workspaceID: workspaceID, surfaceID: surfaceID) }
    }
}
#endif
