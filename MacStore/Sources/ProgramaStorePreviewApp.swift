import SwiftUI
import UniformTypeIdentifiers
import RemoteTerminalSSH

@main
struct ProgramaStorePreviewApp: App {
    var body: some Scene {
        Window(String(localized: "remote.title", defaultValue: "Programa Remote"), id: "remote") {
            RemoteStoreWindow()
        }
        .defaultSize(width: 860, height: 580)
    }
}

private struct RemoteStoreWindow: View {
    @State private var connection = RemoteStoreConnection()
    @State private var choosingKey = false

    var body: some View {
        VStack(spacing: 0) {
            if !connection.isConnecting, let terminal = connection.terminal {
                HStack {
                    Text(connection.connectedHost)
                    Spacer()
                    Button(
                        connection.isConnected
                            ? String(localized: "remote.disconnect", defaultValue: "Disconnect")
                            : String(localized: "remote.newConnection", defaultValue: "New Connection"),
                        action: connection.disconnect
                    )
                }
                .padding(12)
                if let error = connection.error {
                    Text(error)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 12)
                        .padding(.bottom, 8)
                }
                Divider()
                RemoteStoreTerminalView(terminal: terminal)
            } else {
                Form {
                    TextField(String(localized: "remote.host", defaultValue: "Host"), text: $connection.host)
                    TextField(String(localized: "remote.port", defaultValue: "Port"), text: $connection.port)
                    TextField(String(localized: "remote.user", defaultValue: "User"), text: $connection.user)
                    Picker(String(localized: "remote.authentication", defaultValue: "Authentication"), selection: $connection.authenticationMode) {
                        Text(String(localized: "remote.password", defaultValue: "Password")).tag(RemoteStoreConnection.AuthenticationMode.password)
                        Text(String(localized: "remote.sshKey", defaultValue: "SSH key")).tag(RemoteStoreConnection.AuthenticationMode.sshKey)
                    }
                    if connection.authenticationMode == .password {
                        SecureField(String(localized: "remote.password", defaultValue: "Password"), text: $connection.password)
                    } else {
                        Button(
                            connection.hasPrivateKey
                                ? String(localized: "remote.chooseAnotherKey", defaultValue: "Choose Another SSH Key…")
                                : String(localized: "remote.chooseKey", defaultValue: "Choose SSH Key…")
                        ) {
                            choosingKey = true
                        }
                        if connection.hasPrivateKey { Text(String(localized: "remote.keySelected", defaultValue: "SSH key selected")) }
                        Text(String(localized: "remote.keyHelp", defaultValue: "Uses an unencrypted OpenSSH Ed25519 private key."))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    TextField(String(localized: "remote.fingerprint", defaultValue: "Host key fingerprint"), text: $connection.fingerprint)
                    Text(String(localized: "remote.fingerprintHelp", defaultValue: "Use the server’s SHA256 fingerprint from a trusted source."))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    if let error = connection.error {
                        Text(error)
                            .foregroundStyle(.red)
                    }
                    if connection.isConnecting {
                        ProgressView(String(localized: "remote.connecting", defaultValue: "Connecting…"))
                        Button(String(localized: "remote.cancel", defaultValue: "Cancel"), action: connection.disconnect)
                    } else {
                        Button(String(localized: "remote.connect", defaultValue: "Connect"), action: connection.connect)
                            .keyboardShortcut(.defaultAction)
                            .disabled(!connection.canConnect)
                    }
                }
                .formStyle(.grouped)
                .fileImporter(isPresented: $choosingKey, allowedContentTypes: [.data]) {
                    connection.selectKey($0)
                }
            }
        }
        .frame(minWidth: 440, minHeight: 350)
        .onDisappear(perform: connection.disconnect)
    }
}

private struct RemoteStoreTerminalView: NSViewRepresentable {
    let terminal: RemoteTerminalSurface

    func makeNSView(context: Context) -> RemoteTerminalSurface { terminal }
    func updateNSView(_ nsView: RemoteTerminalSurface, context: Context) {}
}

@MainActor
@Observable
private final class RemoteStoreConnection {
    var host = ""
    var port = "22"
    var user = ""
    enum AuthenticationMode: Hashable { case password, sshKey }

    var authenticationMode = AuthenticationMode.password {
        didSet {
            guard authenticationMode != oldValue else { return }
            clearCredentials()
            error = nil
        }
    }
    var password = ""
    var fingerprint = ""
    private var privateKey: RemoteSSHPrivateKey?
    var hasPrivateKey: Bool { privateKey != nil }

    private(set) var isConnecting = false
    private(set) var isConnected = false
    private(set) var connectedHost = ""
    private(set) var error: String?
    private(set) var terminal: RemoteTerminalSurface?

    @ObservationIgnored private var attempt = UUID()
    @ObservationIgnored private var session: RemoteSSHSession?
    @ObservationIgnored private var connector: Task<Void, Never>?
    @ObservationIgnored private var reader: Task<Void, Never>?
    @ObservationIgnored private var writer: Task<Void, Never>?
    @ObservationIgnored private var input: AsyncStream<Input>.Continuation?

    private enum Input {
        case bytes(Data)
        case size(RemoteTerminalSize)
    }

    var canConnect: Bool {
        !host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && UInt16(port).map { $0 > 0 } == true
            && !user.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && (authenticationMode == .password ? !password.isEmpty : hasPrivateKey)
            && fingerprint.hasPrefix("SHA256:")
    }

    func selectKey(_ selection: Result<URL, Error>) {
        guard authenticationMode == .sshKey, !isConnecting, !isConnected else { return }
        privateKey = nil
        error = nil
        guard case .success(let url) = selection else {
            error = RemoteSSHPrivateKeyError.unreadable.localizedDescription
            return
        }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            privateKey = try RemoteSSHPrivateKey(selectedFile: url)
        } catch let failure as RemoteSSHPrivateKeyError {
            error = failure.localizedDescription
        } catch {
            self.error = RemoteSSHPrivateKeyError.unreadable.localizedDescription
        }
    }

    private func clearCredentials() {
        password = ""
        privateKey = nil
    }

    func connect() {
        guard canConnect, !isConnecting, !isConnected, let portNumber = UInt16(port) else { return }
        let remoteHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let remoteUser = user.trimmingCharacters(in: .whitespacesAndNewlines)
        let hostKey = fingerprint.trimmingCharacters(in: .whitespacesAndNewlines)
        let authentication: RemoteSSHAuthentication
        switch authenticationMode {
        case .password:
            authentication = .password(password)
        case .sshKey:
            guard let privateKey else { return }
            authentication = .privateKey(privateKey)
        }
        clearCredentials()
        error = nil

        let surface = RemoteTerminalSurface(frame: .zero)
        guard surface.isReady else {
            error = String(localized: "remote.displayFailed", defaultValue: "The terminal display could not start.")
            return
        }
        surface.onInput = { [weak self] bytes in self?.enqueue(.bytes(bytes)) }
        surface.onResize = { [weak self] columns, rows in
            guard let columns = UInt16(exactly: columns), let rows = UInt16(exactly: rows),
                  columns > 0, rows > 0 else { return }
            self?.enqueue(.size(RemoteTerminalSize(columns: columns, rows: rows)))
        }
        terminal = surface
        isConnecting = true
        let id = attempt
        connector = Task { [weak self] in
            do {
                let opened = try await RemoteSSHSession.connect(
                    host: remoteHost, port: Int(portNumber), username: remoteUser,
                    authentication: authentication, hostKeyFingerprint: hostKey,
                    size: RemoteTerminalSize(columns: 80, rows: 24, pixelWidth: 0, pixelHeight: 0)
                )
                guard let self, self.attempt == id else {
                    await opened.close()
                    return
                }
                self.session = opened
                self.startWriting(to: opened, attempt: id)
                surface.allowsPaste = true
                self.connectedHost = remoteHost
                self.isConnecting = false
                self.isConnected = true
                self.startReading(from: opened, surface: surface, attempt: id)
                self.connector = nil
            } catch {
                self?.finish(attempt: id, message: error.localizedDescription)
            }
        }
    }

    private func startReading(from session: RemoteSSHSession, surface: RemoteTerminalSurface, attempt id: UUID) {
        reader = Task { [weak self] in
            do {
                for try await output in session.output {
                    guard let self, self.attempt == id else { return }
                    guard surface.processOutput(output) else {
                        self.finish(attempt: id, message: String(localized: "remote.displayStopped", defaultValue: "The terminal display stopped."))
                        return
                    }
                }
                self?.finish(attempt: id, message: String(localized: "remote.sessionEnded", defaultValue: "The remote session ended."))
            } catch {
                self?.finish(attempt: id, message: error.localizedDescription)
            }
        }
    }

    private func startWriting(to session: RemoteSSHSession, attempt id: UUID) {
        let (stream, continuation) = AsyncStream.makeStream(of: Input.self, bufferingPolicy: .bufferingOldest(128))
        input = continuation
        writer = Task { [weak self] in
            do {
                for await event in stream {
                    switch event {
                    case .bytes(let bytes): try await session.write(bytes)
                    case .size(let size): try await session.resize(size)
                    }
                }
            } catch {
                self?.finish(attempt: id, message: error.localizedDescription)
            }
        }
    }

    private func enqueue(_ event: Input) {
        if case .dropped? = input?.yield(event) {
            finish(attempt: attempt, message: String(localized: "remote.inputOverflow", defaultValue: "The remote session could not keep up with terminal input."))
        }
    }

    private func finish(attempt id: UUID, message: String) {
        guard attempt == id else { return }
        closeSession(keepOutput: isConnected && terminal?.isReady == true)
        error = message
    }

    func disconnect() {
        clearCredentials()
        closeSession(keepOutput: false)
        error = nil
    }

    private func closeSession(keepOutput: Bool) {
        attempt = UUID()
        terminal?.allowsPaste = false
        connector?.cancel()
        connector = nil
        reader?.cancel()
        reader = nil
        writer?.cancel()
        writer = nil
        input?.finish()
        input = nil
        if let session {
            Task { await session.close() }
        }
        session = nil
        if !keepOutput {
            terminal?.close()
            terminal = nil
            connectedHost = ""
        }
        isConnecting = false
        isConnected = false
    }
}
