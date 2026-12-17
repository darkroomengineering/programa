import CryptoKit
import Foundation
import NIOCore
import NIOPosix
import NIOSSH
import Synchronization

public struct RemoteTerminalSize: Sendable, Equatable {
    public let columns: UInt16
    public let rows: UInt16
    public let pixelWidth: UInt32
    public let pixelHeight: UInt32

    public init(columns: UInt16, rows: UInt16, pixelWidth: UInt32 = 0, pixelHeight: UInt32 = 0) {
        self.columns = columns
        self.rows = rows
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
    }

    fileprivate var ptyRequest: SSHChannelRequestEvent.PseudoTerminalRequest {
        .init(wantReply: true, term: "xterm-256color",
              terminalCharacterWidth: Int(columns), terminalRowHeight: Int(rows),
              terminalPixelWidth: Int(pixelWidth), terminalPixelHeight: Int(pixelHeight),
              terminalModes: .init([:]))
    }

    fileprivate var windowChange: SSHChannelRequestEvent.WindowChangeRequest {
        .init(terminalCharacterWidth: Int(columns), terminalRowHeight: Int(rows),
              terminalPixelWidth: Int(pixelWidth), terminalPixelHeight: Int(pixelHeight))
    }
}

public enum RemoteSSHAuthentication: Sendable {
    case password(String)
    case privateKey(RemoteSSHPrivateKey)
}

public enum RemoteSSHError: LocalizedError, Equatable {
    case invalidEndpoint, invalidCredentials, invalidFingerprint, hostKeyMismatch, invalidSize, passwordRejected, keyRejected
    case handshakeTimeout, terminalRefused, disconnected, inputTooLarge, inputBackpressure, outputBackpressure

    public var errorDescription: String? {
        switch self {
        case .invalidEndpoint:
            String(localized: "remote.ssh.invalidEndpoint", defaultValue: "Enter a host and a port from 1 through 65535.")
        case .invalidCredentials:
            String(localized: "remote.ssh.invalidCredentials", defaultValue: "Enter a username and the selected credential for the remote host.")
        case .invalidFingerprint:
            String(localized: "remote.ssh.invalidFingerprint", defaultValue: "Enter the server’s OpenSSH SHA256 host key fingerprint.")
        case .hostKeyMismatch:
            String(localized: "remote.ssh.hostKeyMismatch", defaultValue: "The server’s SSH host key does not match the fingerprint you entered.")
        case .invalidSize:
            String(localized: "remote.ssh.invalidSize", defaultValue: "The remote terminal needs at least one row and one column.")
        case .passwordRejected:
            String(localized: "remote.ssh.passwordRejected", defaultValue: "The SSH server rejected or does not support password authentication.")
        case .keyRejected:
            String(localized: "remote.ssh.keyRejected", defaultValue: "The SSH server rejected or does not support authentication with this key.")
        case .handshakeTimeout:
            String(localized: "remote.ssh.handshakeTimeout", defaultValue: "The SSH server did not open the terminal in time.")
        case .terminalRefused:
            String(localized: "remote.ssh.terminalRefused", defaultValue: "The SSH server refused the terminal or shell request.")
        case .disconnected:
            String(localized: "remote.ssh.disconnected", defaultValue: "The SSH connection closed.")
        case .inputTooLarge:
            String(localized: "remote.ssh.inputTooLarge", defaultValue: "The input is too large for one terminal write.")
        case .inputBackpressure:
            String(localized: "remote.ssh.inputBackpressure", defaultValue: "The remote terminal cannot receive more input yet.")
        case .outputBackpressure:
            String(localized: "remote.ssh.outputBackpressure", defaultValue: "The terminal could not keep up with the remote output.")
        }
    }
}

/// One in-process SSH session. Consume `output` from one task and serialize writes in input order.
public final class RemoteSSHSession: Sendable {
    public let output: AsyncThrowingStream<Data, Error>
    private let connection: any Channel
    private let terminal: any Channel
    private static let frameLimit = 64 * 1024

    private init(connection: any Channel, terminal: any Channel, output: AsyncThrowingStream<Data, Error>) {
        self.connection = connection
        self.terminal = terminal
        self.output = output
    }

    public static func connect(
        host: String,
        port: Int = 22,
        username: String,
        password: String,
        hostKeyFingerprint: String,
        size: RemoteTerminalSize
    ) async throws -> RemoteSSHSession {
        try await connect(host: host, port: port, username: username, authentication: .password(password),
                          hostKeyFingerprint: hostKeyFingerprint, size: size)
    }

    public static func connect(
        host: String,
        port: Int = 22,
        username: String,
        authentication: RemoteSSHAuthentication,
        hostKeyFingerprint: String,
        size: RemoteTerminalSize
    ) async throws -> RemoteSSHSession {
        guard !host.isEmpty, host.utf8.count <= 253, (1...65535).contains(port),
              host.unicodeScalars.allSatisfy({ !CharacterSet.whitespacesAndNewlines.contains($0)
                  && !CharacterSet.controlCharacters.contains($0) && !"/@?#".unicodeScalars.contains($0) })
        else { throw RemoteSSHError.invalidEndpoint }
        return try await connect(username: username, authentication: authentication, hostKeyFingerprint: hostKeyFingerprint,
                                 size: size) { $0.connect(host: host, port: port) }
    }

    static func connect(
        username: String,
        authentication: RemoteSSHAuthentication,
        hostKeyFingerprint: String,
        size: RemoteTerminalSize,
        opening: (ClientBootstrap) -> EventLoopFuture<any Channel>
    ) async throws -> RemoteSSHSession {
        guard !username.isEmpty, username.utf8.count <= 256,
              username.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) })
        else { throw RemoteSSHError.invalidCredentials }
        guard size.columns > 0, size.rows > 0 else { throw RemoteSSHError.invalidSize }
        if case .password(let password) = authentication, password.isEmpty || password.utf8.count > 4096 {
            throw RemoteSSHError.invalidCredentials
        }
        let identity = try PinnedHostKey(hostKeyFingerprint)
        let failure = ConnectionFailure()
        let bootstrap = ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .connectTimeout(.seconds(5))
            .channelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    let pipeline = channel.pipeline.syncOperations
                    try pipeline.addHandler(NIOSSHHandler(
                        role: .client(.init(
                            userAuthDelegate: EnteredCredential(username: username, authentication: authentication),
                            serverAuthDelegate: identity
                        )),
                        allocator: channel.allocator,
                        inboundChildChannelInitializer: nil
                    ))
                    try pipeline.addHandler(failure)
                }
            }
        let connection = try await opening(bootstrap).get()
        let stream = AsyncThrowingStream<Data, Error>.makeStream(bufferingPolicy: .bufferingOldest(64))
        stream.continuation.onTermination = { _ in connection.close(promise: nil) }
        let deadline = connection.eventLoop.scheduleTask(in: .seconds(12)) {
            failure.record(RemoteSSHError.handshakeTimeout)
            connection.close(promise: nil)
        }
        defer { deadline.cancel() }

        do {
            return try await withTaskCancellationHandler {
                try Task.checkCancellation()
                let ready = connection.eventLoop.makePromise(of: Void.self)
                connection.closeFuture.whenComplete { _ in
                    ready.fail(failure.error ?? RemoteSSHError.disconnected)
                }
                let terminal = try await connection.eventLoop.flatSubmit {
                    let channel = connection.eventLoop.makePromise(of: Channel.self)
                    do {
                        let ssh = try connection.pipeline.syncOperations.handler(type: NIOSSHHandler.self)
                        ssh.createChannel(channel, channelType: .session) { child, _ in
                            child.eventLoop.makeCompletedFuture {
                                try child.pipeline.syncOperations.addHandler(TerminalChannel(
                                    size: size, ready: ready, output: stream.continuation
                                ))
                            }
                        }
                    } catch {
                        channel.fail(error)
                    }
                    return channel.futureResult
                }.get()
                try await ready.futureResult.get()
                try Task.checkCancellation()
                return RemoteSSHSession(connection: connection, terminal: terminal, output: stream.stream)
            } onCancel: {
                connection.close(promise: nil)
            }
        } catch {
            let reason = Task.isCancelled ? CancellationError() : (failure.error ?? error)
            stream.continuation.finish(throwing: reason)
            try? await connection.close()
            throw reason
        }
    }

    public func write(_ bytes: Data) async throws {
        guard bytes.count <= Self.frameLimit else { throw RemoteSSHError.inputTooLarge }
        guard !bytes.isEmpty else { return }
        let terminal = self.terminal
        try await terminal.eventLoop.flatSubmit { () -> EventLoopFuture<Void> in
            guard terminal.isActive else { return terminal.eventLoop.makeFailedFuture(RemoteSSHError.disconnected) }
            guard terminal.isWritable else { return terminal.eventLoop.makeFailedFuture(RemoteSSHError.inputBackpressure) }
            let buffer = terminal.allocator.buffer(bytes: bytes)
            return terminal.writeAndFlush(SSHChannelData(type: .channel, data: .byteBuffer(buffer)))
        }.get()
    }

    public func resize(_ size: RemoteTerminalSize) async throws {
        guard size.columns > 0, size.rows > 0 else { throw RemoteSSHError.invalidSize }
        try await terminal.triggerUserOutboundEvent(size.windowChange)
    }

    public func close() async {
        try? await connection.close()
    }

    deinit {
        connection.close(promise: nil)
    }
}

/// The fingerprint covers the standard SSH public-key blob, as printed by OpenSSH ssh-keygen.
struct PinnedHostKey: NIOSSHClientServerAuthenticationDelegate, Sendable {
    private let expected: String

    init(_ expected: String) throws {
        guard expected.hasPrefix("SHA256:") else { throw RemoteSSHError.invalidFingerprint }
        let base64 = String(expected.dropFirst("SHA256:".count))
        guard base64.utf8.count == 43,
              let digest = Data(base64Encoded: base64 + "="), digest.count == 32,
              digest.base64EncodedString() == base64 + "="
        else { throw RemoteSSHError.invalidFingerprint }
        self.expected = expected
    }

    static func fingerprint(for key: NIOSSHPublicKey) -> String? {
        let fields = String(openSSHPublicKey: key).split(separator: " ", maxSplits: 2)
        guard fields.count >= 2, let blob = Data(base64Encoded: String(fields[1])) else { return nil }
        let digest = Data(SHA256.hash(data: blob)).base64EncodedString()
        return "SHA256:" + digest.dropLast()
    }

    func validateHostKey(hostKey: NIOSSHPublicKey, validationCompletePromise: EventLoopPromise<Void>) {
        if Self.fingerprint(for: hostKey) == expected {
            validationCompletePromise.succeed(())
        } else {
            validationCompletePromise.fail(RemoteSSHError.hostKeyMismatch)
        }
    }
}

/// Event-loop confined. Clear the offer on its first use and finish promptly if the server refuses it.
private final class EnteredCredential: NIOSSHClientUserAuthenticationDelegate {
    private var offer: NIOSSHUserAuthenticationOffer?
    private let method: NIOSSHAvailableUserAuthenticationMethods
    private let rejection: RemoteSSHError

    init(username: String, authentication: RemoteSSHAuthentication) {
        switch authentication {
        case .password(let password):
            offer = .init(username: username, serviceName: "", offer: .password(.init(password: password)))
            method = .password
            rejection = .passwordRejected
        case .privateKey(let key):
            offer = .init(username: username, serviceName: "", offer: .privateKey(.init(privateKey: key.key)))
            method = .publicKey
            rejection = .keyRejected
        }
    }

    func nextAuthenticationType(
        availableMethods: NIOSSHAvailableUserAuthenticationMethods,
        nextChallengePromise: EventLoopPromise<NIOSSHUserAuthenticationOffer?>
    ) {
        let entered = offer
        offer = nil
        guard availableMethods.contains(method), let entered else {
            nextChallengePromise.fail(rejection)
            return
        }
        nextChallengePromise.succeed(entered)
    }
}

private final class ConnectionFailure: ChannelInboundHandler, Sendable {
    typealias InboundIn = ByteBuffer
    private let first = Mutex<(any Error)?>(nil)

    var error: (any Error)? { first.withLock { $0 } }

    func record(_ error: any Error) {
        first.withLock { if $0 == nil { $0 = error } }
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        record(error)
        context.close(promise: nil)
    }
}

private final class TerminalChannel: ChannelInboundHandler {
    typealias InboundIn = SSHChannelData
    private enum Phase { case requestingPTY, requestingShell, connected, finished }
    private var phase = Phase.requestingPTY
    private let size: RemoteTerminalSize
    private let ready: EventLoopPromise<Void>
    private let output: AsyncThrowingStream<Data, Error>.Continuation

    init(size: RemoteTerminalSize, ready: EventLoopPromise<Void>, output: AsyncThrowingStream<Data, Error>.Continuation) {
        self.size = size
        self.ready = ready
        self.output = output
    }

    func channelActive(context: ChannelHandlerContext) {
        context.triggerUserOutboundEvent(size.ptyRequest, promise: nil)
        context.fireChannelActive()
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        switch event {
        case is ChannelSuccessEvent:
            switch phase {
            case .requestingPTY:
                phase = .requestingShell
                context.triggerUserOutboundEvent(SSHChannelRequestEvent.ShellRequest(wantReply: true), promise: nil)
            case .requestingShell:
                phase = .connected
                ready.succeed(())
            case .connected, .finished:
                break
            }
        case is ChannelFailureEvent:
            finish(error: RemoteSSHError.terminalRefused)
            context.close(promise: nil)
        default:
            context.fireUserInboundEventTriggered(event)
        }
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard phase == .connected, case .byteBuffer(let bytes) = unwrapInboundIn(data).data else { return }
        guard bytes.readableBytes <= 64 * 1024 else {
            finish(error: RemoteSSHError.outputBackpressure)
            context.close(promise: nil)
            return
        }
        switch output.yield(Data(bytes.readableBytesView)) {
        case .enqueued: break
        case .dropped:
            finish(error: RemoteSSHError.outputBackpressure)
            context.close(promise: nil)
        case .terminated:
            context.close(promise: nil)
        @unknown default:
            context.close(promise: nil)
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        finish(error: phase == .connected ? nil : RemoteSSHError.disconnected)
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        finish(error: error)
        context.close(promise: nil)
    }

    private func finish(error: (any Error)?) {
        guard phase != .finished else { return }
        let wasConnected = phase == .connected
        phase = .finished
        if !wasConnected { ready.fail(error ?? RemoteSSHError.disconnected) }
        output.finish(throwing: error)
    }
}
