import SwiftUI

/// A live, typeable view of one terminal: its screen as plain monospaced text, a key bar, and a text field.
/// Colors are not shown. `open` makes a session and is called again to reconnect.
struct LiveTerminalView: View {
    let workspaceID: UUID
    let surfaceID: UUID?
    let open: (UUID, UUID?) -> LiveTerminalSession?

    private enum Phase {
        case connecting(last: LiveTerminalScreen?)
        case live(LiveTerminalScreen)
        case ended(LiveTerminalEnd)
        case unsupported
    }

    @Environment(\.scenePhase) private var scenePhase
    @State private var phase: Phase = .connecting(last: nil)
    @State private var session: LiveTerminalSession?
    @State private var draft = ""
    @State private var controlArmed = false
    @State private var inputFailed = false
    /// The terminal the first screen named, kept across reconnects so a focus change on the Mac moves nothing.
    @State private var pinned: UUID?
    @FocusState private var fieldFocused: Bool

    private var screen: LiveTerminalScreen? {
        switch phase {
        case let .live(screen): screen
        case let .connecting(last): last
        case .ended, .unsupported: nil
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            if screen != nil { controls }
        }
        .navigationTitle(screen?.title ?? String(localized: "live.title", defaultValue: "Terminal"))
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .task(id: scenePhase) {
            guard scenePhase == .active else { return }
            await run()
        }
    }

    @ViewBuilder private var content: some View {
        switch phase {
        case .ended(.authPrompt):
            ContentUnavailableView(
                String(localized: "live.authPrompt", defaultValue: "Sign in on your Mac"),
                systemImage: "lock",
                description: Text(String(localized: "live.authPrompt.detail", defaultValue: "A sign-in is open in this terminal. The phone doesn’t show or type into it."))
            )
        case .ended(.unavailable), .unsupported:
            ContentUnavailableView(
                String(localized: "live.unavailable", defaultValue: "Terminal Unavailable"), systemImage: "terminal"
            )
        case .connecting(nil):
            ProgressView()
        case .live, .connecting:
            if let screen {
                ScrollView([.vertical, .horizontal]) {
                    Text(verbatim: GlobalChatTerminal.recent(screen.text))
                        .font(.system(globalChatMonoStyle, design: .monospaced))
                        .textSelection(.enabled)
                        .fixedSize(horizontal: true, vertical: false)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding()
                }
                .defaultScrollAnchor(.bottom)
                .overlay(alignment: .top) {
                    if case .connecting = phase {
                        Text(String(localized: "live.reconnecting", defaultValue: "Reconnecting…"))
                            .font(.footnote)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(.regularMaterial, in: Capsule())
                            .padding(.top, 8)
                    }
                }
            }
        }
    }

    private var controls: some View {
        VStack(spacing: 6) {
            if inputFailed {
                Text(String(localized: "live.inputFailed", defaultValue: "The Mac didn’t take that. Try again."))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    keyButton(String(localized: "live.key.escape", defaultValue: "Esc"), .key(.escape))
                    keyButton(String(localized: "live.key.tab", defaultValue: "Tab"), .key(.tab))
                    Button { controlArmed.toggle() } label: {
                        Text(String(localized: "live.key.ctrl", defaultValue: "Ctrl")).frame(minWidth: 44, minHeight: 44)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(controlArmed ? .accentColor : .gray)
                    .accessibilityAddTraits(controlArmed ? .isSelected : [])
                    keyButton("←", .key(.left), label: String(localized: "live.key.left", defaultValue: "Left Arrow"))
                    keyButton("↓", .key(.down), label: String(localized: "live.key.down", defaultValue: "Down Arrow"))
                    keyButton("↑", .key(.up), label: String(localized: "live.key.up", defaultValue: "Up Arrow"))
                    keyButton("→", .key(.right), label: String(localized: "live.key.right", defaultValue: "Right Arrow"))
                    keyButton(String(localized: "live.key.interrupt", defaultValue: "Ctrl-C"), .key(.ctrlC))
                    keyButton("⏎", .key(.enter), label: String(localized: "live.key.enter", defaultValue: "Enter"))
                }
                .padding(.horizontal)
            }
            HStack(spacing: 8) {
                TextField(String(localized: "live.field", defaultValue: "Type to the terminal"), text: $draft)
                    .textFieldStyle(.roundedBorder)
                    .focused($fieldFocused)
                    .submitLabel(.send)
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    #endif
                    .onSubmit { submit(enter: true) }
                Button { submit(enter: false) } label: {
                    Image(systemName: "text.insert").frame(minWidth: 44, minHeight: 44)
                }
                .accessibilityLabel(String(localized: "live.sendWithoutEnter", defaultValue: "Send Without Enter"))
                .disabled(draft.isEmpty)
                PasteButton(payloadType: String.self) { strings in
                    guard let text = strings.first, !text.isEmpty else { return }
                    deliver(.paste(text))
                }
                .labelStyle(.iconOnly)
                .frame(minWidth: 44, minHeight: 44)
            }
            .padding(.horizontal)
        }
        .buttonBorderShape(.capsule)
        .padding(.vertical, 8)
        .background(.bar)
    }

    private func keyButton(_ title: String, _ input: LiveTerminalInput, label: String? = nil) -> some View {
        Button { deliver(input) } label: {
            Text(verbatim: title).frame(minWidth: 44, minHeight: 44)
        }
        .buttonStyle(.bordered)
        .accessibilityLabel(label ?? title)
    }

    /// With Ctrl armed, the first letter of the field goes as Ctrl plus that letter; otherwise the field goes as text,
    /// with Return after it when `enter` is set.
    private func submit(enter: Bool) {
        let text = draft
        if controlArmed {
            controlArmed = false
            draft = ""
            if let letter = text.lowercased().first(where: { $0.isASCII && $0.isLetter }) { deliver(.control(String(letter))) }
            return
        }
        guard !text.isEmpty else {
            if enter { deliver(.key(.enter)) }
            return
        }
        // Text and Return travel as one input, so Return never runs without the text before it.
        draft = ""
        deliver(.text(enter ? text + "\r" : text)) { if draft.isEmpty { draft = text } }
        fieldFocused = true
    }

    private func deliver(_ input: LiveTerminalInput, onFailure: @escaping () -> Void = {}) {
        guard let session, let surface = screen?.surfaceID else { return }
        if case .key = input { controlArmed = false }
        Task {
            let sent = input.isAcceptable ? await session.send(surface, input) : false
            inputFailed = !sent
            if !sent { onFailure() }
        }
    }

    /// Shows what the Mac pushes, and reconnects after a break until the Mac ends the stream or the view goes away.
    /// A locked terminal is asked for again, since the prompt is finished on the Mac.
    private func run() async {
        var failures = 0
        connecting: while !Task.isCancelled {
            guard let next = open(workspaceID, pinned ?? surfaceID) else { phase = .unsupported; return }
            session = next
            do {
                for try await update in next.updates {
                    failures = 0
                    switch update {
                    case let .screen(screen):
                        pinned = screen.surfaceID
                        phase = .live(screen)
                    case .locked: phase = .ended(.authPrompt)
                    case .end(.authPrompt):
                        phase = .ended(.authPrompt)
                        try await Task.sleep(for: .seconds(2))
                        continue connecting
                    case let .end(reason): phase = .ended(reason); return
                    }
                }
            } catch {
                if Task.isCancelled { return }
            }
            phase = .connecting(last: screen)
            failures += 1
            do { try await Task.sleep(for: .seconds(min(2 * failures, 10))) } catch { return }
        }
    }
}
