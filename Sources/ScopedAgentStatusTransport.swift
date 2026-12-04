import Darwin
import Foundation
import Security

/// One-way, connection-scoped publisher. All descriptor ownership lives on the private queue.
final class ScopedAgentStatusTransport: @unchecked Sendable {
    private static let clientLimit = 2
    private typealias SocketIdentity = (device: dev_t, inode: ino_t)

    private let uid = geteuid()
    private let directory: String
    private var path: String { directory + "/status.sock" }
    private let queue = DispatchQueue(label: "programa.scoped-agent-status", qos: .utility)
    // Revocation must take effect even while the queue is verifying a new peer.
    private let authorization = NSLock()
    private var revoked = false
    private var authorizedDescriptors: Set<Int32> = []

    private let authenticate: @Sendable (Int32, uid_t) -> Bool
    private var listener: Int32 = -1
    private var lockFile: Int32 = -1
    private var socketIdentity: SocketIdentity?
    private var clients: [Int32: Client] = [:]

    private struct Client {
        var lastSnapshot: Data?
    }

    init(directory: String? = nil, authenticate: @escaping @Sendable (Int32, uid_t) -> Bool) {
        self.directory = directory ?? "/tmp/programa-agent-status-v1-\(geteuid())"
        self.authenticate = authenticate
    }

    /// Check for new peers and retire peers that disconnected or sent any bytes.
    func hasSubscribers() async -> Bool {
        await withCheckedContinuation { completion in
            queue.async {
                guard self.isAuthorized, self.ensureListening() else {
                    completion.resume(returning: false)
                    return
                }
                self.removeInactiveClients()
                self.acceptClients()
                completion.resume(returning: !self.clients.isEmpty)
            }
        }
    }

    func publish(_ snapshot: Data?) async {
        await withCheckedContinuation { (completion: CheckedContinuation<Void, Never>) in
            queue.async {
                defer { completion.resume() }
                guard let snapshot, self.isAuthorized else {
                    self.closeClients()
                    return
                }
                self.removeInactiveClients()
                for descriptor in Array(self.clients.keys) {
                    guard self.clients[descriptor]?.lastSnapshot != snapshot else { continue }
                    let sent = self.authorization.withLock {
                        guard !self.revoked else { return false }
                        return snapshot.withUnsafeBytes { bytes in
                            send(descriptor, bytes.baseAddress, bytes.count, 0) == bytes.count
                        }
                    }
                    // Partial or would-block writes cannot leave a usable stale snapshot stream.
                    if sent {
                        self.clients[descriptor]?.lastSnapshot = snapshot
                    } else {
                        self.closeClient(descriptor)
                    }
                }
            }
        }
    }

    func revoke() {
        authorization.withLock {
            revoked = true
            for descriptor in authorizedDescriptors { shutdown(descriptor, SHUT_RDWR) }
        }
        queue.async { self.stop() }
    }

    private var isAuthorized: Bool { authorization.withLock { !revoked } }

    private func ensureListening() -> Bool {
        if listener >= 0 { return true }
        guard mkdir(directory, mode_t(0o700)) == 0 || errno == EEXIST else { return false }
        let directoryFD = open(directory, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directoryFD >= 0 else { return false }
        defer { close(directoryFD) }
        var entry = stat()
        guard fstat(directoryFD, &entry) == 0, entry.st_uid == uid, Self.mode(entry) == 0o700 else {
            return false
        }

        // Keep this lock file between runs. Unlinking a locked file would permit another
        // Programa process to acquire a lock on a different inode at the same pathname.
        let lockFD = openat(directoryFD, "listener.lock", O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600)
        guard lockFD >= 0 else { return false }
        var retainLock = false
        defer { if !retainLock { close(lockFD) } }
        guard fstat(lockFD, &entry) == 0, Self.kind(entry) == S_IFREG,
              entry.st_uid == uid, Self.mode(entry) == 0o600, entry.st_nlink == 1,
              flock(lockFD, LOCK_EX | LOCK_NB) == 0 else { return false }

        // Only replace an owner-controlled socket under the process lock. Recover even
        // if the last process crashed after bind but before setting the socket mode.
        if fstatat(directoryFD, "status.sock", &entry, AT_SYMLINK_NOFOLLOW) == 0 {
            guard Self.kind(entry) == S_IFSOCK, entry.st_uid == uid,
                  unlinkat(directoryFD, "status.sock", 0) == 0 else { return false }
        } else if errno != ENOENT {
            return false
        }

        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return false }
        var retainListener = false
        defer { if !retainListener { close(descriptor) } }
        guard Self.prepare(descriptor), bindListener(descriptor) else { return false }
        guard fstatat(directoryFD, "status.sock", &entry, AT_SYMLINK_NOFOLLOW) == 0,
              Self.kind(entry) == S_IFSOCK, entry.st_uid == uid else { return false }
        let identity: SocketIdentity = (entry.st_dev, entry.st_ino)
        guard fchmodat(directoryFD, "status.sock", 0o600, AT_SYMLINK_NOFOLLOW) == 0,
              listen(descriptor, Int32(Self.clientLimit)) == 0 else {
            Self.unlinkSocket(path, identifiedBy: identity, ownedBy: uid)
            return false
        }
        socketIdentity = identity
        listener = descriptor
        lockFile = lockFD
        retainLock = true
        retainListener = true
        return true
    }

    private func bindListener(_ descriptor: Int32) -> Bool {
        var address = sockaddr_un()
        let bytes = Array(path.utf8CString)
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else { return false }
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { destination in
            bytes.withUnsafeBytes { destination.copyBytes(from: $0) }
        }
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) == 0
            }
        }
    }

    private func acceptClients() {
        // Bound work per pass even if untrusted local callers are flooding the backlog.
        for _ in 0..<Self.clientLimit {
            let descriptor = accept(listener, nil, nil)
            guard descriptor >= 0 else { return }
            guard clients.count < Self.clientLimit, Self.prepare(descriptor),
                  isAuthorized, authenticate(descriptor, uid), register(descriptor) else {
                close(descriptor)
                continue
            }
            clients[descriptor] = Client()
        }
    }

    private func register(_ descriptor: Int32) -> Bool {
        authorization.withLock {
            guard !revoked else { return false }
            authorizedDescriptors.insert(descriptor)
            return true
        }
    }

    private func removeInactiveClients() {
        for descriptor in Array(clients.keys) {
            var entry = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
            // POLLIN includes a half-close. Never read or interpret an inbound byte.
            if poll(&entry, 1, 0) > 0 { closeClient(descriptor) }
        }
    }

    private func closeClient(_ descriptor: Int32) {
        clients.removeValue(forKey: descriptor)
        authorization.withLock {
            authorizedDescriptors.remove(descriptor)
            shutdown(descriptor, SHUT_RDWR)
            close(descriptor)
        }
    }

    private func closeClients() {
        for descriptor in Array(clients.keys) { closeClient(descriptor) }
    }

    private func stop() {
        closeClients()
        guard listener >= 0 else { return }
        close(listener)
        if let socketIdentity { Self.unlinkSocket(path, identifiedBy: socketIdentity, ownedBy: uid) }
        close(lockFile)
        listener = -1
        lockFile = -1
        socketIdentity = nil
    }

    private static func unlinkSocket(_ path: String, identifiedBy identity: SocketIdentity, ownedBy uid: uid_t) {
        var entry = stat()
        if lstat(path, &entry) == 0, kind(entry) == S_IFSOCK,
           entry.st_uid == uid, entry.st_dev == identity.device, entry.st_ino == identity.inode {
            unlink(path)
        }
    }

    private static func mode(_ entry: stat) -> mode_t { entry.st_mode & 0o7777 }
    private static func kind(_ entry: stat) -> mode_t { entry.st_mode & S_IFMT }

    private static func prepare(_ descriptor: Int32) -> Bool {
        let flags = fcntl(descriptor, F_GETFL)
        var enabled: Int32 = 1
        return flags >= 0 && fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) == 0
            && fcntl(descriptor, F_SETFD, FD_CLOEXEC) == 0
            && setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size)) == 0
    }

    static let authenticateMesinyer: @Sendable (Int32, uid_t) -> Bool = { descriptor, expectedUID in
        var uid: uid_t = 0
        var gid: gid_t = 0
        guard getpeereid(descriptor, &uid, &gid) == 0, uid == expectedUID else { return false }
        let tokenSize = MemoryLayout<audit_token_t>.size
        var token = audit_token_t()
        var length = socklen_t(tokenSize)
        guard getsockopt(descriptor, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &length) == 0,
              length == socklen_t(tokenSize) else { return false }
        let audit = withUnsafeBytes(of: token) { Data($0) }
        let attributes = [kSecGuestAttributeAudit as String: audit] as CFDictionary
        let flags = SecCSFlags(rawValue: 0)
        var code: SecCode?
        var requirement: SecRequirement?
        let rule = #"anchor apple generic and certificate leaf[subject.OU] = "ZNHHMX2RP6" and identifier "engineering.darkroom.mesinyer" and info[CFBundleIdentifier] = "engineering.darkroom.mesinyer""#
        guard SecCodeCopyGuestWithAttributes(nil, attributes, flags, &code) == errSecSuccess,
              SecRequirementCreateWithString(rule as CFString, flags, &requirement) == errSecSuccess,
              let code, let requirement else { return false }
        return SecCodeCheckValidity(code, flags, requirement) == errSecSuccess
    }
}
