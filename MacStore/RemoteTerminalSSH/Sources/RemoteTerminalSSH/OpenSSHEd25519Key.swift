import CryptoKit
import Darwin
import Foundation
import NIOSSH

public enum RemoteSSHPrivateKeyError: LocalizedError, Equatable {
    case malformed, encrypted, unsupported, unreadable

    public var errorDescription: String? {
        switch self {
        case .unreadable:
            String(localized: "remote.key.unreadable", defaultValue: "The selected SSH key file could not be read.")
        case .malformed:
            String(localized: "remote.key.malformed", defaultValue: "The selected file is not a valid OpenSSH private key.")
        case .encrypted:
            String(localized: "remote.key.encrypted", defaultValue: "Encrypted SSH keys are unsupported. Use password sign-in if the server allows it.")
        case .unsupported:
            String(localized: "remote.key.unsupported", defaultValue: "Choose a file containing one unencrypted OpenSSH Ed25519 private key.")
        }
    }
}

/// The parsed credential contains no file URL or passphrase. It can only be used for SSH authentication.
public struct RemoteSSHPrivateKey: Sendable {
    public static let maximumFileBytes = 16 * 1024
    let key: NIOSSHPrivateKey

    /// Read only the user-selected file. The caller owns any security-scoped access.
    public init(selectedFile url: URL) throws {
        guard url.isFileURL else { throw RemoteSSHPrivateKeyError.unreadable }
        let descriptor = url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return Int32(-1) }
            return open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        }
        guard descriptor >= 0 else { throw RemoteSSHPrivateKeyError.unreadable }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              (1...Int64(Self.maximumFileBytes)).contains(info.st_size)
        else { throw RemoteSSHPrivateKeyError.unreadable }
        var data = Data()
        do {
            while let chunk = try handle.read(upToCount: Self.maximumFileBytes + 1 - data.count), !chunk.isEmpty {
                data.append(chunk)
                guard data.count <= Self.maximumFileBytes else { throw RemoteSSHPrivateKeyError.unreadable }
            }
        } catch {
            // File I/O errors can include sensitive filesystem paths.
            throw RemoteSSHPrivateKeyError.unreadable
        }
        try self.init(openSSH: data)
    }

    public init(openSSH data: Data) throws {
        guard data.count <= Self.maximumFileBytes, let text = String(data: data, encoding: .ascii) else {
            throw RemoteSSHPrivateKeyError.malformed
        }
        let lines = text.split(whereSeparator: \.isNewline)
        guard lines.count >= 3, lines.first == "-----BEGIN OPENSSH PRIVATE KEY-----",
              lines.last == "-----END OPENSSH PRIVATE KEY-----"
        else { throw RemoteSSHPrivateKeyError.malformed }
        let encoded = lines.dropFirst().dropLast().joined()
        guard let container = Data(base64Encoded: encoded), container.base64EncodedString() == encoded else {
            throw RemoteSSHPrivateKeyError.malformed
        }

        // PROTOCOL.key identifies each string by a four-byte big-endian length.
        var envelope = KeyReader(container[...])
        guard try envelope.take(15).elementsEqual("openssh-key-v1\0".utf8) else {
            throw RemoteSSHPrivateKeyError.malformed
        }
        let cipher = try envelope.field()
        let kdf = try envelope.field()
        guard cipher.elementsEqual("none".utf8), kdf.elementsEqual("none".utf8) else {
            throw RemoteSSHPrivateKeyError.encrypted
        }
        guard try envelope.field().isEmpty else { throw RemoteSSHPrivateKeyError.malformed }
        guard try envelope.integer() == 1 else { throw RemoteSSHPrivateKeyError.unsupported }

        var publicKey = KeyReader(try envelope.field())
        guard try publicKey.field().elementsEqual("ssh-ed25519".utf8) else {
            throw RemoteSSHPrivateKeyError.unsupported
        }
        let outerPublic = try publicKey.field()
        let privateBlock = try envelope.field()
        guard outerPublic.count == 32, publicKey.remaining.isEmpty, envelope.remaining.isEmpty,
              !privateBlock.isEmpty, privateBlock.count.isMultiple(of: 8)
        else { throw RemoteSSHPrivateKeyError.malformed }

        var privateKey = KeyReader(privateBlock)
        let check = try privateKey.integer()
        guard try privateKey.integer() == check else { throw RemoteSSHPrivateKeyError.malformed }
        guard try privateKey.field().elementsEqual("ssh-ed25519".utf8) else {
            throw RemoteSSHPrivateKeyError.malformed
        }
        let innerPublic = try privateKey.field()
        let secret = try privateKey.field()
        _ = try privateKey.field() // Comment; this client does not retain or display it.
        let padding = privateKey.remaining
        guard innerPublic.elementsEqual(outerPublic), secret.count == 64,
              secret.suffix(32).elementsEqual(outerPublic), padding.count < 8,
              padding.enumerated().allSatisfy({ Int($0.element) == $0.offset + 1 }),
              let signingKey = try? Curve25519.Signing.PrivateKey(rawRepresentation: secret.prefix(32)),
              signingKey.publicKey.rawRepresentation.elementsEqual(outerPublic)
        else { throw RemoteSSHPrivateKeyError.malformed }
        key = NIOSSHPrivateKey(ed25519Key: signingKey)
    }
}

private struct KeyReader {
    private(set) var remaining: Data.SubSequence

    init(_ remaining: Data.SubSequence) {
        self.remaining = remaining
    }

    mutating func take(_ count: Int) throws -> Data.SubSequence {
        guard count <= remaining.count else { throw RemoteSSHPrivateKeyError.malformed }
        let bytes = remaining.prefix(count)
        remaining = remaining.dropFirst(count)
        return bytes
    }

    mutating func integer() throws -> UInt32 {
        try take(4).reduce(0) { ($0 << 8) | UInt32($1) }
    }

    mutating func field() throws -> Data.SubSequence {
        let count = try integer()
        return try take(Int(count))
    }
}
