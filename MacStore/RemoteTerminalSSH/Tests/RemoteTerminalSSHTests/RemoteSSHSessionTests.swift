import CryptoKit
import Darwin
import Foundation
import NIOCore
import NIOPosix
import NIOSSH
import Testing
import Synchronization
@testable import RemoteTerminalSSH

@Suite(.timeLimit(.minutes(1)))
struct RemoteSSHSessionTests {
    @Test func fingerprintMatchesOpenSSH() throws {
        let key = try NIOSSHPublicKey(openSSHPublicKey:
            "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAINdamAGCsQq31Uv+08lkBzoO4XLz2qYjJa8CGmj3B1Ea")
        #expect(PinnedHostKey.fingerprint(for: key) == "SHA256:bbXpuKG6zhzdmnxq256TlqzFBzRl2f6OOg722cYNbU8")
    }

    @Test func authenticatedTerminalExchangesBytesAndChangesRemotePTYSize() async throws {
        let fixture = try await TestServer.open()
        do {
            let initial = RemoteTerminalSize(columns: 80, rows: 24, pixelWidth: 800, pixelHeight: 480)
            let session = try await fixture.connect(fingerprint: fixture.fingerprint, size: initial)
            var output = session.output.makeAsyncIterator()
            #expect(try await output.next() == Data("pty:80x24:800x480".utf8))
            let input = Data([0x1b, 0x5b, 0x41, 0x03])
            try await session.write(input)
            #expect(try await output.next() == input)
            let resized = RemoteTerminalSize(columns: 120, rows: 38, pixelWidth: 1200, pixelHeight: 760)
            try await session.resize(resized)
            #expect(try await output.next() == Data("resize:120x38:1200x760".utf8))
            #expect(fixture.authenticator.passwordOffers == 1)
            await session.close()
        } catch {
            try? await fixture.channel.close()
            throw error
        }
        try? await fixture.channel.close()
    }

    @Test func incorrectHostKeyIsRejectedBeforeSendingThePassword() async throws {
        let fixture = try await TestServer.open()
        let wrongKey = NIOSSHPrivateKey(ed25519Key: Curve25519.Signing.PrivateKey())
        let mismatch = try #require(PinnedHostKey.fingerprint(for: wrongKey.publicKey))
        do {
            let session = try await fixture.connect(fingerprint: mismatch, size: .init(columns: 80, rows: 24))
            await session.close()
            Issue.record("Connected to an SSH server with a different host key.")
        } catch {
            #expect(error as? RemoteSSHError == .hostKeyMismatch)
        }
        #expect(fixture.authenticator.passwordOffers == 0)
        try? await fixture.channel.close()
    }

    @Test func rejectsPasswordThatTheAuthenticatedServerDoesNotAccept() async throws {
        let fixture = try await TestServer.open()
        do {
            let session = try await fixture.connect(fingerprint: fixture.fingerprint,
                                                    password: "wrong", size: .init(columns: 80, rows: 24))
            await session.close()
            Issue.record("Connected with credentials the remote server was configured to reject.")
        } catch {
            #expect(error as? RemoteSSHError == .passwordRejected)
            #expect(fixture.authenticator.passwordOffers == 1)
        }
        try? await fixture.channel.close()
    }
}

private struct TestServer {
    let channel: any Channel
    let clientDescriptor: Int32
    let fingerprint: String
    let authenticator: TestPassword

    // Connected POSIX peers keep the complete SSH wire handshake and both channel pipelines
    // testable with neither a local listener nor an external sshd process.
    static func open() async throws -> TestServer {
        var descriptors = [Int32](repeating: -1, count: 2)
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0 else { throw POSIXError(.EIO) }
        let key = NIOSSHPrivateKey(ed25519Key: Curve25519.Signing.PrivateKey())
        let pin = try #require(PinnedHostKey.fingerprint(for: key.publicKey))
        let authenticator = TestPassword()
        let channel = try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .channelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    let ssh = NIOSSHHandler(
                        role: .server(.init(hostKeys: [key], userAuthDelegate: authenticator)),
                        allocator: channel.allocator
                    ) { child, type in
                        guard type == .session else {
                            return child.eventLoop.makeFailedFuture(RemoteSSHError.terminalRefused)
                        }
                        return child.eventLoop.makeCompletedFuture {
                            try child.pipeline.syncOperations.addHandler(TestTerminal())
                        }
                    }
                    try channel.pipeline.syncOperations.addHandler(ssh)
                }
            }
            .withConnectedSocket(descriptors[0]).get()
        return TestServer(channel: channel, clientDescriptor: descriptors[1], fingerprint: pin, authenticator: authenticator)
    }

    func connect(fingerprint: String, password: String = "fixture", size: RemoteTerminalSize) async throws -> RemoteSSHSession {
        try await RemoteSSHSession.connect(username: "tester", password: password, hostKeyFingerprint: fingerprint,
                                           size: size) { $0.withConnectedSocket(clientDescriptor) }
    }
}

private final class TestPassword: NIOSSHServerUserAuthenticationDelegate, Sendable {
    private let offers = Mutex(0)
    var passwordOffers: Int { offers.withLock { $0 } }
    var supportedAuthenticationMethods: NIOSSHAvailableUserAuthenticationMethods { .password }

    func requestReceived(request: NIOSSHUserAuthenticationRequest,
                         responsePromise: EventLoopPromise<NIOSSHUserAuthenticationOutcome>) {
        guard case .password(let credentials) = request.request else {
            responsePromise.succeed(.failure)
            return
        }
        offers.withLock { $0 += 1 }
        responsePromise.succeed(request.username == "tester" && credentials.password == "fixture" ? .success : .failure)
    }
}

private final class TestTerminal: ChannelInboundHandler {
    typealias InboundIn = SSHChannelData
    private var pty: SSHChannelRequestEvent.PseudoTerminalRequest?
    private var started = false

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        switch event {
        case let settings as SSHChannelRequestEvent.PseudoTerminalRequest:
            guard settings.wantReply, settings.term == "xterm-256color" else {
                context.channel.triggerUserOutboundEvent(ChannelFailureEvent(), promise: nil)
                return
            }
            pty = settings
            context.channel.triggerUserOutboundEvent(ChannelSuccessEvent(), promise: nil)
        case let request as SSHChannelRequestEvent.ShellRequest:
            guard let pty, request.wantReply else {
                context.channel.triggerUserOutboundEvent(ChannelFailureEvent(), promise: nil)
                return
            }
            started = true
            context.channel.triggerUserOutboundEvent(ChannelSuccessEvent(), promise: nil)
            reply("pty:\(pty.terminalCharacterWidth)x\(pty.terminalRowHeight):\(pty.terminalPixelWidth)x\(pty.terminalPixelHeight)",
                  context: context)
        case let size as SSHChannelRequestEvent.WindowChangeRequest where started:
            reply("resize:\(size.terminalCharacterWidth)x\(size.terminalRowHeight):\(size.terminalPixelWidth)x\(size.terminalPixelHeight)",
                  context: context)
        default:
            break
        }
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        if started { context.channel.writeAndFlush(unwrapInboundIn(data), promise: nil) }
    }

    private func reply(_ text: String, context: ChannelHandlerContext) {
        let buffer = context.channel.allocator.buffer(string: text)
        context.channel.writeAndFlush(SSHChannelData(type: .channel, data: .byteBuffer(buffer)), promise: nil)
    }
}
