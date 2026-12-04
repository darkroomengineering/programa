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

    @Test func keyOnlyAuthenticationOpensTheTerminal() async throws {
        let key = try RemoteSSHPrivateKey(openSSH: TestKey.armored())
        let fixture = try await TestServer.open(authorizedKey: TestKey.publicKey())
        defer { fixture.channel.close(promise: nil) }
        let session = try await fixture.connect(fingerprint: fixture.fingerprint, authentication: .privateKey(key),
                                                size: .init(columns: 80, rows: 24))
        var output = session.output.makeAsyncIterator()
        #expect(try await output.next() == Data("pty:80x24:0x0".utf8))
        #expect(fixture.authenticator.keyOffers == 1)
        #expect(fixture.authenticator.passwordOffers == 0)
        await session.close()
    }

    @Test func keyIsNeverOfferedBeforeHostVerification() async throws {
        let key = try RemoteSSHPrivateKey(openSSH: TestKey.armored())
        let fixture = try await TestServer.open(authorizedKey: TestKey.publicKey())
        defer { fixture.channel.close(promise: nil) }
        let differentHost = NIOSSHPrivateKey(ed25519Key: Curve25519.Signing.PrivateKey())
        let wrongPin = try #require(PinnedHostKey.fingerprint(for: differentHost.publicKey))
        do {
            let session = try await fixture.connect(fingerprint: wrongPin, authentication: .privateKey(key),
                                                    size: .init(columns: 80, rows: 24))
            await session.close()
            Issue.record("Connected to an SSH server with an incorrect host key.")
        } catch {
            #expect(error as? RemoteSSHError == .hostKeyMismatch)
        }
        #expect(fixture.authenticator.keyOffers == 0)
    }

    @Test func rejectsMalformedInconsistentAndEncryptedKeyFiles() throws {
        let valid = TestKey.armored()
        let imported = try RemoteSSHPrivateKey(openSSH: valid)
        #expect(try imported.key.publicKey == TestKey.publicKey())
        #expect(throws: RemoteSSHPrivateKeyError.malformed) { try RemoteSSHPrivateKey(openSSH: valid.dropLast(7)) }
        #expect(throws: RemoteSSHPrivateKeyError.malformed) {
            try RemoteSSHPrivateKey(openSSH: TestKey.armored(innerCheck: 2))
        }
        #expect(throws: RemoteSSHPrivateKeyError.malformed) {
            try RemoteSSHPrivateKey(openSSH: TestKey.armored(seed: Data(repeating: 0, count: 32)))
        }
        #expect(throws: RemoteSSHPrivateKeyError.encrypted) {
            try RemoteSSHPrivateKey(openSSH: TestKey.armored(cipher: "aes256-ctr", kdf: "bcrypt"))
        }
        #expect(throws: RemoteSSHPrivateKeyError.unsupported) {
            try RemoteSSHPrivateKey(openSSH: TestKey.armored(publicType: "ssh-rsa"))
        }
    }

    @Test func selectedFileReaderRequiresOneBoundedRegularFile() throws {
        let files = FileManager.default
        let directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: directory) }

        let key = directory.appendingPathComponent("id_ed25519")
        try TestKey.armored().write(to: key)
        let imported = try RemoteSSHPrivateKey(selectedFile: key)
        #expect(try imported.key.publicKey == TestKey.publicKey())

        let link = directory.appendingPathComponent("symlink")
        try files.createSymbolicLink(at: link, withDestinationURL: key)
        #expect(throws: RemoteSSHPrivateKeyError.unreadable) { try RemoteSSHPrivateKey(selectedFile: link) }
        #expect(throws: RemoteSSHPrivateKeyError.unreadable) { try RemoteSSHPrivateKey(selectedFile: directory) }

        try Data(repeating: 0, count: RemoteSSHPrivateKey.maximumFileBytes + 1).write(to: key)
        #expect(throws: RemoteSSHPrivateKeyError.unreadable) { try RemoteSSHPrivateKey(selectedFile: key) }
    }

    @Test func importsAnEd25519FileWrittenByOpenSSH() throws {
        let files = FileManager.default
        let directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: directory) }

        let file = directory.appendingPathComponent("id_ed25519")
        let generator = Process()
        generator.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
        generator.arguments = ["-q", "-t", "ed25519", "-N", "", "-C", "programa-test-fixture", "-f", file.path]
        generator.standardOutput = FileHandle.nullDevice
        generator.standardError = FileHandle.nullDevice
        try generator.run()
        generator.waitUntilExit()
        try #require(generator.terminationStatus == 0)

        let imported = try RemoteSSHPrivateKey(selectedFile: file)
        let publicText = try String(contentsOf: file.appendingPathExtension("pub"), encoding: .utf8)
        #expect(try imported.key.publicKey == NIOSSHPublicKey(openSSHPublicKey: publicText))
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
    let authenticator: TestAuthentication

    // Connected POSIX peers keep the complete SSH wire handshake and both channel pipelines
    // testable with neither a local listener nor an external sshd process.
    static func open(authorizedKey: NIOSSHPublicKey? = nil) async throws -> TestServer {
        var descriptors = [Int32](repeating: -1, count: 2)
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0 else { throw POSIXError(.EIO) }
        let key = NIOSSHPrivateKey(ed25519Key: Curve25519.Signing.PrivateKey())
        let pin = try #require(PinnedHostKey.fingerprint(for: key.publicKey))
        let authenticator = TestAuthentication(authorizedKey: authorizedKey)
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
        try await connect(fingerprint: fingerprint, authentication: .password(password), size: size)
    }

    func connect(fingerprint: String, authentication: RemoteSSHAuthentication, size: RemoteTerminalSize) async throws -> RemoteSSHSession {
        try await RemoteSSHSession.connect(username: "tester", authentication: authentication, hostKeyFingerprint: fingerprint,
                                           size: size) { $0.withConnectedSocket(clientDescriptor) }
    }
}

private final class TestAuthentication: NIOSSHServerUserAuthenticationDelegate, Sendable {
    private let authorizedKey: NIOSSHPublicKey?
    private let passwordAttempts = Mutex(0)
    private let keyAttempts = Mutex(0)

    init(authorizedKey: NIOSSHPublicKey?) {
        self.authorizedKey = authorizedKey
    }

    var passwordOffers: Int { passwordAttempts.withLock { $0 } }
    var keyOffers: Int { keyAttempts.withLock { $0 } }
    var supportedAuthenticationMethods: NIOSSHAvailableUserAuthenticationMethods {
        authorizedKey == nil ? .password : .publicKey
    }

    func requestReceived(request: NIOSSHUserAuthenticationRequest,
                         responsePromise: EventLoopPromise<NIOSSHUserAuthenticationOutcome>) {
        let accepted: Bool
        switch request.request {
        case .password(let credentials):
            passwordAttempts.withLock { $0 += 1 }
            accepted = authorizedKey == nil && credentials.password == "fixture"
        case .publicKey(let credentials):
            keyAttempts.withLock { $0 += 1 }
            accepted = credentials.publicKey == authorizedKey
        default:
            accepted = false
        }
        responsePromise.succeed(request.username == "tester" && accepted ? .success : .failure)
    }
}

private enum TestKey {
    // RFC 8032 public test vector, with no connection to any deployed identity.
    private static let seed = Data([
        0x9d, 0x61, 0xb1, 0x9d, 0xef, 0xfd, 0x5a, 0x60, 0xba, 0x84, 0x4a, 0xf4, 0x92, 0xec, 0x2c, 0xc4,
        0x44, 0x49, 0xc5, 0x69, 0x7b, 0x32, 0x69, 0x19, 0x70, 0x3b, 0xac, 0x03, 0x1c, 0xae, 0x7f, 0x60,
    ])
    static func publicKey() throws -> NIOSSHPublicKey {
        // The public SSH blob contains an independently specified RFC public value.
        try NIOSSHPublicKey(openSSHPublicKey:
            "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAINdamAGCsQq31Uv+08lkBzoO4XLz2qYjJa8CGmj3B1Ea")
    }

    static func armored(cipher: String = "none", kdf: String = "none", innerCheck: UInt32 = 1,
                        seed: Data = seed, publicType: String = "ssh-ed25519") -> Data {
        let publicBytes = Data([
            0xd7, 0x5a, 0x98, 0x01, 0x82, 0xb1, 0x0a, 0xb7, 0xd5, 0x4b, 0xfe, 0xd3, 0xc9, 0x64, 0x07, 0x3a,
            0x0e, 0xe1, 0x72, 0xf3, 0xda, 0xa6, 0x23, 0x25, 0xaf, 0x02, 0x1a, 0x68, 0xf7, 0x07, 0x51, 0x1a,
        ])
        let keyType = Data("ssh-ed25519".utf8)
        let publicBlob = field(Data(publicType.utf8)) + field(publicBytes)
        var payload = integer(1) + integer(innerCheck) + field(keyType) + field(publicBytes)
        payload += field(seed + publicBytes) + field(Data("fixture".utf8))
        var padding: UInt8 = 1
        while !payload.count.isMultiple(of: 8) {
            payload.append(padding)
            padding += 1
        }
        var binary = Data("openssh-key-v1\0".utf8)
        binary += field(Data(cipher.utf8)) + field(Data(kdf.utf8)) + field(Data())
        binary += integer(1) + field(publicBlob) + field(payload)
        return Data("""
            -----BEGIN OPENSSH PRIVATE KEY-----
            \(binary.base64EncodedString())
            -----END OPENSSH PRIVATE KEY-----
            """.utf8)
    }

    private static func field(_ value: Data) -> Data { integer(UInt32(value.count)) + value }

    private static func integer(_ value: UInt32) -> Data {
        var bigEndian = value.bigEndian
        return withUnsafeBytes(of: &bigEndian) { Data($0) }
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
