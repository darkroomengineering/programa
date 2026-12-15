import Darwin
import Foundation

/// Persisted representation of a `GlobalChatCard` and the terminal/session metadata needed to
/// reconcile it cleanly across app restarts.
nonisolated struct GlobalChatPersistedCard: Codable, Sendable {
    var card: GlobalChatCard
    var boundSession: AgentSessionKey?
    var repoSlug: String?

    init(card: GlobalChatCard, boundSession: AgentSessionKey? = nil, repoSlug: String? = nil) {
        self.card = card
        self.boundSession = boundSession
        self.repoSlug = repoSlug
    }
}

/// Persisted representation of a scheduled `GlobalChatUsageLimit` resume so future resumes can be
/// re-armed after a restart and expired or missing-target resumes can be pruned cleanly.
nonisolated struct GlobalChatPersistedUsageLimitResume: Codable, Identifiable, Sendable {
    var id: UUID { action.id }
    let workspaceID: UUID
    let surfaceID: UUID
    let action: GlobalChatAction
    let resumeAt: Date
    let provider: GlobalChatProvider
    let notice: String
    var boundSession: AgentSessionKey?

    init(
        workspaceID: UUID,
        surfaceID: UUID,
        action: GlobalChatAction,
        resumeAt: Date,
        provider: GlobalChatProvider,
        notice: String,
        boundSession: AgentSessionKey? = nil
    ) {
        self.workspaceID = workspaceID
        self.surfaceID = surfaceID
        self.action = action
        self.resumeAt = resumeAt
        self.provider = provider
        self.notice = notice
        self.boundSession = boundSession
    }
}

/// Top-level durable payload stored in `ultron-pending-state.json`.
nonisolated struct GlobalChatPendingState: Codable, Sendable {
    static let currentVersion = 1

    var version: Int
    var updatedAt: Date
    var cards: [GlobalChatPersistedCard]
    var usageLimits: [GlobalChatPersistedUsageLimitResume]

    init(
        version: Int = currentVersion,
        updatedAt: Date = Date(),
        cards: [GlobalChatPersistedCard] = [],
        usageLimits: [GlobalChatPersistedUsageLimitResume] = []
    ) {
        self.version = version
        self.updatedAt = updatedAt
        self.cards = cards
        self.usageLimits = usageLimits
    }
}

/// Durable, thread-safe store of Ultron's pending/recent cards and scheduled usage-limit resumes,
/// persisted atomically with `0600` permissions (write-temp + rename) to
/// `Application Support/programa[-<bundleID>]/ultron-pending-state.json`.
final class GlobalChatPendingStateStore: @unchecked Sendable {
    static let shared = GlobalChatPendingStateStore()

    static let defaultMaxCards = 128
    static let defaultMaxUsageLimits = 32
    static let maximumFileBytes = 512 * 1024

    private struct Payload: Codable {
        let version: Int
        let cards: [GlobalChatPersistedCard]
        let usageLimits: [GlobalChatPersistedUsageLimitResume]
    }

    private let lock = NSLock()
    let fileURL: URL
    private let maxCards: Int
    private let maxUsageLimits: Int
    private var state = GlobalChatPendingState()
    private var lastPersistedPayload: Data?

    init(
        fileURL: URL? = nil,
        maxCards: Int = defaultMaxCards,
        maxUsageLimits: Int = defaultMaxUsageLimits
    ) {
        self.maxCards = max(1, maxCards)
        self.maxUsageLimits = max(1, maxUsageLimits)
        if let fileURL {
            self.fileURL = fileURL
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
            self.fileURL = appSupport
                .appendingPathComponent(Self.bundleScopedDirectoryName(), isDirectory: true)
                .appendingPathComponent("ultron-pending-state.json")
        }
        lock.lock()
        loadLocked()
        lock.unlock()
    }

    private static func bundleScopedDirectoryName() -> String {
        guard let bundleID = Bundle.main.bundleIdentifier,
              !bundleID.isEmpty,
              bundleID != "com.darkroom.programa" else {
            return "programa"
        }
        return "programa-\(bundleID)"
    }

    func snapshot() -> GlobalChatPendingState {
        lock.lock()
        defer { lock.unlock() }
        return state
    }

    func loadCards() -> [GlobalChatPersistedCard] {
        lock.lock()
        defer { lock.unlock() }
        return state.cards
    }

    func loadUsageLimits() -> [GlobalChatPersistedUsageLimitResume] {
        lock.lock()
        defer { lock.unlock() }
        return state.usageLimits
    }

    func saveCards(
        _ cards: [GlobalChatPersistedCard],
        excludingPrivateWorkspace isPrivate: ((UUID) -> Bool)? = nil
    ) {
        lock.lock()
        defer { lock.unlock() }
        let filtered = cards.filter { entry in
            guard let workspaceID = entry.card.target?.workspaceID else { return true }
            return isPrivate?(workspaceID) != true
        }
        let sanitized = normalizeCards(filtered.map(Self.scrubbed))
        state.cards = sanitized
        persistIfChangedLocked()
    }

    func saveUsageLimits(
        _ usageLimits: [GlobalChatPersistedUsageLimitResume],
        excludingPrivateWorkspace isPrivate: ((UUID) -> Bool)? = nil
    ) {
        lock.lock()
        defer { lock.unlock() }
        let filtered = usageLimits.filter { resume in
            isPrivate?(resume.workspaceID) != true
        }
        let sanitized = normalizeUsageLimits(filtered.map(Self.scrubbed))
        state.usageLimits = sanitized
        persistIfChangedLocked()
    }

    func purgeWorkspace(_ workspaceID: UUID) {
        lock.lock()
        defer { lock.unlock() }
        let cardsBefore = state.cards.count
        let limitsBefore = state.usageLimits.count
        state.cards.removeAll { $0.card.target?.workspaceID == workspaceID }
        state.usageLimits.removeAll { $0.workspaceID == workspaceID }
        if state.cards.count != cardsBefore || state.usageLimits.count != limitsBefore {
            persistIfChangedLocked()
        }
    }

    // MARK: - Persistence

    private func loadLocked() {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
              (attributes[.type] as? FileAttributeType) == .typeRegular,
              let size = attributes[.size] as? NSNumber,
              size.intValue > 0, size.intValue <= Self.maximumFileBytes,
              let data = try? Data(contentsOf: fileURL) else {
            return
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let decoded = try? decoder.decode(GlobalChatPendingState.self, from: data) else {
            return
        }
        state = GlobalChatPendingState(
            version: GlobalChatPendingState.currentVersion,
            updatedAt: decoded.updatedAt,
            cards: normalizeCards(decoded.cards.map(Self.scrubbed)),
            usageLimits: normalizeUsageLimits(decoded.usageLimits.map(Self.scrubbed))
        )
        lastPersistedPayload = encodePayload(state)
    }

    private func persistIfChangedLocked() {
        guard let payloadData = encodePayload(state) else { return }
        if lastPersistedPayload == payloadData { return }
        state.updatedAt = Date()
        do {
            let encoder = Self.makeEncoder()
            let data = try encoder.encode(state)
            guard data.count <= Self.maximumFileBytes else { return }
            try Self.writeAtomically(data, to: fileURL)
            lastPersistedPayload = payloadData
        } catch {
            // Non-fatal: durable attention persistence must never disrupt interactive handling.
        }
    }

    private func encodePayload(_ state: GlobalChatPendingState) -> Data? {
        let payload = Payload(
            version: GlobalChatPendingState.currentVersion,
            cards: state.cards,
            usageLimits: state.usageLimits
        )
        return try? Self.makeEncoder().encode(payload)
    }

    private static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    private static func writeAtomically(_ data: Data, to destination: URL) throws {
        let dir = destination.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let staged = dir.appendingPathComponent(".\(destination.lastPathComponent).\(UUID().uuidString).tmp")
        var moved = false
        defer {
            if !moved {
                try? FileManager.default.removeItem(at: staged)
            }
        }
        let fd = Darwin.open(staged.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        var writeErr: Int32 = 0
        data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var remaining = rawBuffer.count
            var offset = 0
            while remaining > 0 {
                let written = Darwin.write(fd, base.advanced(by: offset), remaining)
                if written < 0 {
                    if errno == EINTR { continue }
                    writeErr = errno
                    break
                }
                offset += written
                remaining -= written
            }
        }
        _ = Darwin.fchmod(fd, 0o600)
        let closeResult = Darwin.close(fd)
        if writeErr != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: writeErr) ?? .EIO)
        }
        if closeResult != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        if Darwin.rename(staged.path, destination.path) != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        moved = true
    }

    // MARK: - Normalization & Scrubbing

    private func normalizeCards(_ input: [GlobalChatPersistedCard]) -> [GlobalChatPersistedCard] {
        // Deduplicate by card id, keeping the latest entry's position/state.
        var seen = Set<UUID>()
        var dedupedReversed: [GlobalChatPersistedCard] = []
        for entry in input.reversed() where seen.insert(entry.card.id).inserted {
            dedupedReversed.append(entry)
        }
        var normalized = Array(dedupedReversed.reversed())
        // Evict oldest settled cards first when over the cap so pending cards survive.
        while normalized.count > maxCards,
              let settledIndex = normalized.firstIndex(where: { !$0.card.state.isPending }) {
            normalized.remove(at: settledIndex)
        }
        if normalized.count > maxCards {
            normalized = Array(normalized.suffix(maxCards))
        }
        return normalized
    }

    private func normalizeUsageLimits(_ input: [GlobalChatPersistedUsageLimitResume]) -> [GlobalChatPersistedUsageLimitResume] {
        var seen = Set<UUID>()
        var dedupedReversed: [GlobalChatPersistedUsageLimitResume] = []
        for entry in input.reversed() where seen.insert(entry.action.id).inserted {
            dedupedReversed.append(entry)
        }
        var normalized = Array(dedupedReversed.reversed())
        if normalized.count > maxUsageLimits {
            normalized = Array(normalized.suffix(maxUsageLimits))
        }
        return normalized
    }

    private static func scrubbed(_ entry: GlobalChatPersistedCard) -> GlobalChatPersistedCard {
        let scrubbedContent: GlobalChatCard.Content
        switch entry.card.content {
        case let .followUp(action):
            scrubbedContent = .followUp(scrubbed(action, maxTextBytes: 4096))
        case let .task(task):
            scrubbedContent = .task(GlobalChatTaskProposal(
                id: task.id,
                source: task.source,
                repositoryName: scrubSensitiveText(task.repositoryName, maxBytes: 256),
                title: scrubSensitiveText(task.title, maxBytes: 256),
                prompt: scrubSensitiveText(task.prompt, maxBytes: 4096)
            ))
        case let .ship(ship):
            scrubbedContent = .ship(GlobalChatShip(
                workspaceID: ship.workspaceID,
                surfaceID: ship.surfaceID,
                workspaceTitle: scrubSensitiveText(ship.workspaceTitle, maxBytes: 256),
                number: ship.number,
                label: scrubSensitiveText(ship.label, maxBytes: 128),
                headSHA: ship.headSHA
            ))
        case let .ask(ask):
            scrubbedContent = .ask(GlobalChatAsk(
                workspaceID: ask.workspaceID,
                surfaceID: ask.surfaceID,
                workspaceTitle: scrubSensitiveText(ask.workspaceTitle, maxBytes: 256),
                surfaceTitle: scrubSensitiveText(ask.surfaceTitle, maxBytes: 256),
                provider: ask.provider,
                question: scrubSensitiveText(ask.question, maxBytes: 1024),
                options: ask.options.map { scrubSensitiveText($0, maxBytes: 200) }
            ))
        case .unsupported:
            scrubbedContent = .unsupported
        }
        let scrubbedCard = GlobalChatCard(
            id: entry.card.id,
            date: entry.card.date,
            state: entry.card.state,
            content: scrubbedContent
        )
        return GlobalChatPersistedCard(
            card: scrubbedCard,
            boundSession: entry.boundSession,
            repoSlug: entry.repoSlug
        )
    }

    private static func scrubbed(_ resume: GlobalChatPersistedUsageLimitResume) -> GlobalChatPersistedUsageLimitResume {
        let notice = scrubSensitiveText(resume.notice, maxBytes: 512)
        var action = scrubbed(resume.action, maxTextBytes: 256)
        action.usageLimit = GlobalChatUsageLimit(
            resetsAt: action.usageLimit?.resetsAt,
            provider: resume.provider,
            notice: scrubSensitiveText(action.usageLimit?.notice ?? notice, maxBytes: 300),
            resumeAt: resume.resumeAt
        )
        return GlobalChatPersistedUsageLimitResume(
            workspaceID: resume.workspaceID,
            surfaceID: resume.surfaceID,
            action: action,
            resumeAt: resume.resumeAt,
            provider: resume.provider,
            notice: notice,
            boundSession: resume.boundSession
        )
    }

    private static func scrubbed(_ action: GlobalChatAction, maxTextBytes: Int) -> GlobalChatAction {
        let usageLimit = action.usageLimit.map { limit in
            GlobalChatUsageLimit(
                resetsAt: limit.resetsAt,
                provider: limit.provider,
                notice: scrubSensitiveText(limit.notice, maxBytes: 300),
                resumeAt: limit.resumeAt
            )
        }
        return GlobalChatAction(
            id: action.id,
            workspaceID: action.workspaceID,
            surfaceID: action.surfaceID,
            workspaceTitle: scrubSensitiveText(action.workspaceTitle, maxBytes: 256),
            surfaceTitle: scrubSensitiveText(action.surfaceTitle, maxBytes: 256),
            text: scrubSensitiveText(action.text, maxBytes: maxTextBytes),
            usageLimit: usageLimit
        )
    }

    private static let redactionRules: [(regex: NSRegularExpression, template: String)] = {
        let specs: [(String, String)] = [
            // PEM private keys
            (#"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----[\s\S]*?-----END [A-Z0-9 ]*PRIVATE KEY-----"#, "[REDACTED_PRIVATE_KEY]"),
            // Bearer / Basic authorization tokens
            (#"(?i)\b(Bearer|Basic)\s+[A-Za-z0-9._~+/=-]{16,}"#, "$1 [REDACTED]"),
            // Provider & platform API keys/tokens
            (#"\bsk-(?:ant-|proj-)?[A-Za-z0-9_-]{16,}\b"#, "[REDACTED]"),
            (#"\b(?:gh[pousr]_[A-Za-z0-9_]{20,}|github_pat_[A-Za-z0-9_]{20,})\b"#, "[REDACTED]"),
            (#"\bxox[baprs]-[A-Za-z0-9-]{10,}\b"#, "[REDACTED]"),
            (#"\bAKIA[0-9A-Z]{16}\b"#, "[REDACTED]"),
            // Inline credentials in URLs (scheme://user:pass@host)
            (#"\b([a-zA-Z][a-zA-Z0-9+.-]*://[^/\s:@]+:)[^/\s@]+@"#, "$1[REDACTED]@"),
            // Environment / config secret assignments (API_KEY=..., TOKEN: ..., PASSWORD=...)
            (#"(?i)\b([A-Z0-9_]*(?:API_KEY|SECRET_KEY|ACCESS_TOKEN|AUTH_TOKEN|REFRESH_TOKEN|PRIVATE_KEY|SECRET|PASSWORD|PASSWD))\s*([=:])\s*['"]?([^\s'"`]{8,})['"]?"#, "$1$2[REDACTED]"),
        ]
        return specs.compactMap { pattern, template in
            guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else { return nil }
            return (regex, template)
        }
    }()

    /// Strips ANSI escape sequences and control characters, scrubs credential/secret patterns from
    /// terminal excerpts, and caps UTF-8 byte length so persisted state stays bounded.
    nonisolated static func scrubSensitiveText(_ raw: String, maxBytes: Int) -> String {
        guard !raw.isEmpty, maxBytes > 0 else { return "" }
        let stripped = stripANSI(raw)
        var cleanedScalars = String.UnicodeScalarView()
        cleanedScalars.reserveCapacity(stripped.unicodeScalars.count)
        for scalar in stripped.unicodeScalars {
            let value = scalar.value
            let isAllowedControl = scalar == "\n" || scalar == "\t"
            let isDisallowedControl = (value < 0x20 && !isAllowedControl) || value == 0x7F || (value >= 0x80 && value <= 0x9F)
            if !isDisallowedControl {
                cleanedScalars.append(scalar)
            }
        }
        var result = String(cleanedScalars)
        for rule in redactionRules {
            let range = NSRange(result.startIndex..<result.endIndex, in: result)
            result = rule.regex.stringByReplacingMatches(in: result, options: [], range: range, withTemplate: rule.template)
        }
        if result.utf8.count <= maxBytes {
            return result
        }
        var truncated = String()
        truncated.reserveCapacity(maxBytes)
        var byteCount = 0
        let ellipsisBytes = "…".utf8.count
        let limit = max(0, maxBytes - ellipsisBytes)
        for character in result {
            let charBytes = String(character).utf8.count
            if byteCount + charBytes > limit {
                break
            }
            truncated.append(character)
            byteCount += charBytes
        }
        return limit > 0 ? truncated + "…" : truncated
    }

    private nonisolated static func stripANSI(_ text: String) -> String {
        guard text.contains("\u{1B}") else { return text }
        var output = String()
        output.reserveCapacity(text.count)
        let scalars = Array(text.unicodeScalars)
        var i = 0
        while i < scalars.count {
            if scalars[i] == "\u{1B}" {
                i += 1
                guard i < scalars.count else { break }
                let next = scalars[i]
                if next == "[" {
                    // CSI sequence: ESC [ ... final byte 0x40..0x7E
                    i += 1
                    while i < scalars.count {
                        let v = scalars[i].value
                        i += 1
                        if v >= 0x40 && v <= 0x7E { break }
                    }
                } else if next == "]" {
                    // OSC sequence: ESC ] ... BEL or ST (ESC \)
                    i += 1
                    while i < scalars.count {
                        if scalars[i] == "\u{07}" {
                            i += 1
                            break
                        }
                        if scalars[i] == "\u{1B}", i + 1 < scalars.count, scalars[i + 1] == "\\" {
                            i += 2
                            break
                        }
                        i += 1
                    }
                } else {
                    i += 1
                }
                continue
            }
            output.unicodeScalars.append(scalars[i])
            i += 1
        }
        return output
    }
}
