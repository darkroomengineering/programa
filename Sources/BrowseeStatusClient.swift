import Darwin
import Foundation
import Security

/// A read-only subscription. The only request that can focus a chat names an
/// exact waiting episode and is never retried on a new connection.
@MainActor
final class BrowseeStatusClient {
    nonisolated struct Chat: Decodable, Equatable, Sendable {
        let chatId: UUID
        let phase: String
        let kind: String?
        let requestId: UUID?

        fileprivate var valid: Bool {
            switch phase {
            case "idle", "working", "done", "error": kind == nil && requestId == nil
            case "blocked": requestId != nil && ["permission", "question", "auth"].contains(kind)
            default: false
            }
        }
    }

    nonisolated enum Event: Equatable, Sendable {
        case snapshot(sourceSessionId: UUID, sequence: UInt64, chats: [Chat])
        case update(sourceSessionId: UUID, sequence: UInt64, chat: Chat)
        case disconnected
    }

    nonisolated enum FocusResult: String, Decodable, Sendable {
        case focused, stale, denied, unavailable
    }

    private enum State {
        case stopped
        case waiting(Task<Void, Never>)
        case connecting(Link, Task<Void, Never>)
        case connected(Link, UUID)
    }

    private struct Pending {
        let reply: CheckedContinuation<FocusResult, Never>
        let timeout: Task<Void, Never>
    }

    private let connect: @Sendable () -> Int32?
    private var state = State.stopped
    private var receive: (@MainActor (Event) -> Void)?
    private var retrySeconds = 1
    private var pending: [UUID: Pending] = [:]

    convenience init() {
        self.init(connect: { Link.connect() })
    }

    init(connect: @escaping @Sendable () -> Int32?) {
        self.connect = connect
    }

    func start(receive: @escaping @MainActor (Event) -> Void) {
        guard case .stopped = state else { return }
        self.receive = receive
        retrySeconds = 1
        attempt()
    }

    func stop() {
        let callback = receive
        receive = nil
        if close() { callback?(.disconnected) }
    }

    func refresh() {
        guard case let .connected(link, _) = state else { return }
        link.send(Data(#"{"v":1,"type":"refresh"}"#.utf8))
    }

    func focus(sourceSessionId: UUID, chatId: UUID, requestId: UUID, kind: String) async -> FocusResult {
        guard case let .connected(link, session) = state, session == sourceSessionId,
              ["permission", "question", "auth"].contains(kind), pending.count < 8,
              !Task.isCancelled else { return .unavailable }
        let callId = UUID()
        let focus = Focus(sourceSessionId: session, chatId: chatId, requestId: requestId, kind: kind, callId: callId)
        guard let frame = try? JSONEncoder().encode(focus) else { return .unavailable }
        return await withCheckedContinuation { reply in
            let timeout = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
                self?.finish(callId, .unavailable)
            }
            pending[callId] = Pending(reply: reply, timeout: timeout)
            link.send(frame)
        }
    }

    private func finish(_ id: UUID, _ result: FocusResult) {
        guard let call = pending.removeValue(forKey: id) else { return }
        call.timeout.cancel()
        call.reply.resume(returning: result)
    }

    private func attempt() {
        let link = Link()
        let timeout = Task { [weak self, weak link] in
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            guard let self, let link, case let .connecting(active, _) = self.state, active === link else { return }
            self.retry()
        }
        state = .connecting(link, timeout)
        link.start(connect) { [weak self, weak link] frame in
            guard let self, let link else { return }
            switch self.state {
            case let .connecting(active, timeout) where active === link:
                guard case let .status(.snapshot(session, 1, _)) = frame else { self.retry(); return }
                timeout.cancel()
                self.state = .connected(link, session)
                self.retrySeconds = 1
            case let .connected(active, session) where active === link:
                guard frame?.session == nil || frame?.session == session else { self.retry(); return }
            default: return
            }
            switch frame {
            case let .status(event): self.receive?(event)
            case let .result(id, outcome):
                guard self.pending[id] != nil else { return }
                self.finish(id, outcome)
                if outcome == .denied { self.retry() }
            case nil: self.retry()
            }
        }
    }

    private func retry() {
        let notify = close()
        let delay = retrySeconds
        retrySeconds = min(delay * 2, 20)
        state = .waiting(Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            self?.attempt()
        })
        if notify { receive?(.disconnected) }
    }

    private func close() -> Bool {
        let previous = state
        state = .stopped
        switch previous {
        case .stopped: break
        case let .waiting(retry): retry.cancel()
        case let .connecting(link, timeout):
            timeout.cancel()
            link.stop()
        case let .connected(link, _):
            link.stop()
            for id in pending.keys { finish(id, .unavailable) }
            return true
        }
        return false
    }

    private nonisolated struct Focus: Encodable {
        let v = 1
        let type = "focus"
        let sourceSessionId: UUID
        let chatId: UUID
        let requestId: UUID
        let kind: String
        let callId: UUID
    }

    nonisolated enum Frame: Decodable, Sendable {
        case status(Event)
        case result(UUID, FocusResult)

        var session: UUID? {
            switch self {
            case .status(.snapshot(let id, _, _)), .status(.update(let id, _, _)): id
            default: nil
            }
        }

        private enum Key: CodingKey { case v, type, sourceSessionId, sequence, chats, chat, callId, result }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: Key.self)
            let invalid = DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Invalid chat status"))
            guard try values.decode(Int.self, forKey: .v) == 1 else { throw invalid }
            let type = try values.decode(String.self, forKey: .type)
            if type == "focusResult" {
                self = try .result(values.decode(UUID.self, forKey: .callId), values.decode(FocusResult.self, forKey: .result))
                return
            }
            let id = try values.decode(UUID.self, forKey: .sourceSessionId)
            let sequence = try values.decode(UInt64.self, forKey: .sequence)
            guard sequence > 0 else { throw invalid }
            switch type {
            case "snapshot":
                let chats = try values.decode([Chat].self, forKey: .chats)
                guard chats.allSatisfy(\.valid), Set(chats.map(\.chatId)).count == chats.count else { throw invalid }
                self = .status(.snapshot(sourceSessionId: id, sequence: sequence, chats: chats))
            case "update":
                let chat = try values.decode(Chat.self, forKey: .chat)
                guard chat.valid else { throw invalid }
                self = .status(.update(sourceSessionId: id, sequence: sequence, chat: chat))
            default: throw invalid
            }
        }
    }
}

private extension BrowseeStatusClient {
    /// One queue owns the descriptor, framing and all I/O for one connection.
    nonisolated final class Link: @unchecked Sendable {
        private let queue = DispatchQueue(label: "browsee.chat-status", qos: .utility)
        private var reader: DispatchSourceRead?
        private var buffer = Data()
        private var deliver: (@MainActor @Sendable (Frame?) -> Void)?

        func start(_ connect: @escaping @Sendable () -> Int32?,
                   deliver: @escaping @MainActor @Sendable (Frame?) -> Void) {
            queue.async { [self] in
                self.deliver = deliver
                guard let fd = connect() else { end(); return }
                let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
                reader = source
                source.setCancelHandler { Darwin.close(fd) }
                source.setEventHandler { [weak self] in self?.read(fd) }
                source.resume()
            }
        }

        private func read(_ fd: Int32) {
            guard reader != nil, let deliver else { return }
            var bytes = [UInt8](repeating: 0, count: 8192)
            let count = Darwin.read(fd, &bytes, bytes.count)
            if count < 0, errno == EAGAIN || errno == EINTR { return }
            guard count > 0 else { end(); return }
            buffer.append(contentsOf: bytes.prefix(count))
            while let newline = buffer.firstIndex(of: 10) {
                let line = buffer[..<newline]
                guard line.count <= 65_536,
                      let frame = try? JSONDecoder().decode(Frame.self, from: line) else { end(); return }
                buffer.removeSubrange(...newline)
                DispatchQueue.main.async { deliver(frame) }
            }
            if buffer.count > 65_536 { end() }
        }

        func send(_ frame: Data) {
            queue.async { [self] in
                guard let reader else { return }
                var bytes = frame
                bytes.append(10)
                // A partial write cannot be retried as a new focus request.
                let count = bytes.withUnsafeBytes { Darwin.write(Int32(reader.handle), $0.baseAddress, $0.count) }
                if count != bytes.count { end() }
            }
        }

        func stop() {
            queue.async { [self] in end() }
        }

        private func end() {
            reader?.cancel()
            reader = nil
            if let deliver { DispatchQueue.main.async { deliver(nil) } }
            deliver = nil
        }

        static func connect() -> Int32? {
            let uid = geteuid()
            let directory = "/tmp/browsee-chat-status-v1-\(uid)"
            let path = directory + "/status.sock"
            var entry = stat()
            guard lstat(directory, &entry) == 0, entry.st_uid == uid,
                  entry.st_mode == S_IFDIR | 0o700,
                  lstat(path, &entry) == 0, entry.st_uid == uid,
                  entry.st_mode == S_IFSOCK | 0o600 else { return nil }
            var address = sockaddr_un()
            address.sun_family = sa_family_t(AF_UNIX)
            address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
            let name = path.utf8CString
            guard name.count <= MemoryLayout.size(ofValue: address.sun_path) else { return nil }
            withUnsafeMutableBytes(of: &address.sun_path) { destination in
                name.withUnsafeBytes { destination.copyBytes(from: $0) }
            }
            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { return nil }
            var enabled: Int32 = 1
            let flags = fcntl(fd, F_GETFL)
            guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0,
                  fcntl(fd, F_SETFD, FD_CLOEXEC) == 0,
                  setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size)) == 0,
                  withUnsafePointer(to: &address, { ptr in
                      ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                          Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                      }
                  }) == 0, isBrowsee(fd, uid: uid) else {
                Darwin.close(fd)
                return nil
            }
            return fd
        }

        static func isBrowsee(_ fd: Int32, uid: uid_t) -> Bool {
            var user: uid_t = 0
            var group: gid_t = 0
            var token = audit_token_t()
            var length = socklen_t(MemoryLayout<audit_token_t>.size)
            guard getpeereid(fd, &user, &group) == 0, user == uid,
                  getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &length) == 0,
                  length == MemoryLayout<audit_token_t>.size else { return false }
            let audit = withUnsafeBytes(of: token) { Data($0) }
            let attributes = [kSecGuestAttributeAudit as String: audit] as CFDictionary
            let flags = SecCSFlags(rawValue: 0)
            let rule = #"anchor apple generic and certificate leaf[subject.OU] = "ZNHHMX2RP6" and identifier "com.darkroom.browsee" and info[CFBundleIdentifier] = "com.darkroom.browsee""#
            var code: SecCode?
            var requirement: SecRequirement?
            guard SecCodeCopyGuestWithAttributes(nil, attributes, flags, &code) == errSecSuccess,
                  SecRequirementCreateWithString(rule as CFString, flags, &requirement) == errSecSuccess,
                  let code, let requirement else { return false }
            return SecCodeCheckValidity(code, flags, requirement) == errSecSuccess
        }
    }
}

extension BrowseeStatusClient {
    /// Whether the process on the other end of a connected socket is Browsee, signed by Darkroom
    /// and running as `uid`.
    nonisolated static func peerIsBrowsee(_ fd: Int32, uid: uid_t) -> Bool { Link.isBrowsee(fd, uid: uid) }
}
