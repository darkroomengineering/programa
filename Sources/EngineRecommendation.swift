import Darwin
import Foundation

/// An unverified, point-in-time explanation. Only Engine may approve or run an audit.
struct EngineRecommendation: Decodable, Sendable, Equatable {
    static let maximumBytes = 64 * 1024
    static let noExpiry: Int64 = 9_007_199_254_740_991
    static let freshness: Int64 = 600_000

    enum Outcome: String, Codable, Sendable { case review, previewOnly = "preview-only", manual }
    enum Stage: String, Codable, Sendable { case director, performance }
    enum Status: String, Decodable, Sendable { case selected, eligible, exhausted, unavailable }
    enum Capacity: String, Decodable, Sendable { case unknown, fresh, stale, exhausted }

    // The v1 wire format fixes the stage and quota pool for each model.
    private static func destination(_ stage: Stage, _ model: String) -> (String, String)? {
        switch (stage, model) {
        case (.director, "gpt-6.3-astra"), (.performance, "gpt-6.2-sol"): ("codex", "codex")
        case (.director, "claude-opus-5-5"), (.performance, "claude-sonnet-5-5"): ("claude", "claude")
        case (.director, "gemini-4-hydrogen-medium"), (.performance, "gemini-4-neon-high"): ("agy", "agy-gemini")
        case (.director, "claude-opus-5-5-medium"), (.performance, "claude-sonnet-5-5-medium"): ("agy", "agy-claude")
        default: nil
        }
    }

    struct Seat: Decodable, Equatable {
        let stage: Stage
        let harness, model, account, pool: String
        let status: Status
        let capacity: Capacity
        let observedAt: Int64?
        let remaining: Double?

        func stale(at time: Int64) -> Bool {
            guard let observedAt else { return false }
            return time - observedAt > EngineRecommendation.freshness
        }

        func valid(at time: Int64) -> Bool {
            guard EngineRecommendation.identifier(account),
                  let destination = EngineRecommendation.destination(stage, model), destination == (harness, pool)
            else { return false }
            if capacity == .unknown {
                return observedAt == nil && remaining == nil && status != .exhausted
            }
            guard status != .unavailable, let observedAt, observedAt >= 0, observedAt <= time,
                  let remaining, (0...100).contains(remaining) else { return false }
            let expected: Capacity = stale(at: time) ? .stale : remaining == 0 ? .exhausted : .fresh
            return capacity == expected && (status == .exhausted) == (expected == .exhausted)
        }
    }

    struct Block: Decodable, Equatable {
        let stage: Stage
        let model, reason: String
    }

    let version: Int
    let project: String
    let revision, profile: String?
    let asOf: Int64
    let expiresAt: Int64?
    let performance: Bool
    let outcome: Outcome
    let options: [Seat]
    let blocked: [Block]

    enum Display: Equatable {
        case current(Outcome), future, expired, old, staleCapacity

        var outcome: Outcome {
            if case .current(let outcome) = self { return outcome }
            return .manual
        }

        var showsChoices: Bool {
            if case .current = self { return true }
            return false
        }

        func status(of seat: Seat, at now: Int64) -> Status? {
            showsChoices && !seat.stale(at: now) ? seat.status : nil
        }
    }

    func display(at now: Int64) -> Display {
        guard now >= asOf else { return .future }
        if let expiresAt, expiresAt != Self.noExpiry, now >= expiresAt { return .expired }
        if now - asOf > Self.freshness { return .old }
        if options.contains(where: { $0.status == .selected && $0.stale(at: now) }) { return .staleCapacity }
        // The synthetic routing policy can produce a review choice. Its reserved revision
        // survives export and reload, so keep both the display and the handoff copy-only.
        if revision == EngineRecommendationRunner.localPreviewRevision, outcome == .review {
            return .current(.previewOnly)
        }
        return .current(outcome)
    }

    func visibleBlocks(for stage: Stage, at now: Int64) -> [Block] {
        guard display(at: now).showsChoices else { return [] }
        return blocked.filter { block in
            guard block.stage == stage else { return false }
            // A model-wide limit requires fresh evidence for every exhausted account.
            return block.reason != "exhausted" || !options.contains {
                $0.stage == stage && $0.model == block.model && $0.status == .exhausted && $0.stale(at: now)
            }
        }
    }

    func nextChange(after now: Int64) -> Int64? {
        if now < asOf { return asOf }
        var next = expiresAt.flatMap { $0 != Self.noExpiry && $0 > now ? $0 : nil }
        // A reading is fresh through the last millisecond of its ten-minute window.
        for timestamp in [asOf] + options.compactMap(\.observedAt) {
            let (boundary, overflow) = timestamp.addingReportingOverflow(Self.freshness + 1)
            if !overflow, boundary > now, boundary < (next ?? .max) { next = boundary }
        }
        return next
    }

    struct SeatHandoff: Codable, Sendable, Equatable {
        let stage: Stage
        let model: String
        let harness: String
        let expectedAccount: String
        let pool: String
        let freshness: String
        let observedAt: Int64?
        let remaining: Double?
        let recommendationRevision: String
        let policyProfile: String
    }

    /// A verified, non-executing workspace launch handoff payload produced only after explicit user confirmation.
    /// Carries exact model, harness, expected account, and revision so no unconfirmed fallback can silently run.
    struct LaunchHandoff: Codable, Sendable, Equatable {
        let version: Int
        let project: String
        let policyProfile: String
        let recommendationRevision: String
        let outcome: Outcome
        let asOf: Int64
        let expiresAt: Int64?
        let confirmedAt: Int64
        let allowSilentFallback: Bool
        let seats: [SeatHandoff]

        func formattedJSON() -> String? {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            guard let data = try? encoder.encode(self) else { return nil }
            return String(data: data, encoding: .utf8)
        }
    }

    func canConfirm(at now: Int64) -> Bool {
        confirmSelection(at: now) != nil
    }

    /// Builds a verified, non-executing handoff payload when the report is fresh, non-expired,
    /// non-manual, and has an eligible selected seat for every required stage.
    func confirmSelection(at now: Int64) -> LaunchHandoff? {
        guard case .current(let activeOutcome) = display(at: now),
              activeOutcome != .manual,
              let profile, let revision
        else { return nil }
        let requiredStages: [Stage] = performance ? [.director, .performance] : [.director]
        var handoffs: [SeatHandoff] = []
        handoffs.reserveCapacity(requiredStages.count)
        for stage in requiredStages {
            guard let seat = options.first(where: { $0.stage == stage && $0.status == .selected }),
                  !seat.stale(at: now)
            else { return nil }
            let freshness: String
            if let observedAt = seat.observedAt, observedAt <= now {
                freshness = "fresh"
            } else {
                freshness = "unknown"
            }
            handoffs.append(SeatHandoff(
                stage: seat.stage,
                model: seat.model,
                harness: seat.harness,
                expectedAccount: seat.account,
                pool: seat.pool,
                freshness: freshness,
                observedAt: seat.observedAt,
                remaining: seat.remaining,
                recommendationRevision: revision,
                policyProfile: profile
            ))
        }
        return LaunchHandoff(
            version: version,
            project: project,
            policyProfile: profile,
            recommendationRevision: revision,
            outcome: activeOutcome,
            asOf: asOf,
            expiresAt: expiresAt,
            confirmedAt: now,
            allowSilentFallback: false,
            seats: handoffs
        )
    }

    func isHandoffValid(_ handoff: LaunchHandoff, at now: Int64) -> Bool {
        guard let current = confirmSelection(at: now) else { return false }
        return handoff.version == current.version
            && handoff.project == current.project
            && handoff.policyProfile == current.policyProfile
            && handoff.recommendationRevision == current.recommendationRevision
            && handoff.outcome == current.outcome
            && handoff.asOf == current.asOf
            && handoff.expiresAt == current.expiresAt
            && handoff.allowSilentFallback == false
            && handoff.seats == current.seats
    }

    struct Discovered: Sendable, Equatable {
        let url: URL
        let report: EngineRecommendation
    }

    static var defaultDirectory: URL {
        EngineCapacityExport.directoryURL()
    }

    private static let ignoredAutoDiscoveryFilenames: Set<String> = [
        "programa-capacity.json",
        "public-audit.json",
    ]
    private static let maxAutoDiscoveryCandidates = 64

    /// Finds the newest valid saved Engine recommendation inside a private local directory
    /// (default `~/.engine`), without following symlinks.
    static func discoverLatest(in directory: URL = defaultDirectory) -> Discovered? {
        guard directory.isFileURL, (directory.host ?? "").isEmpty else { return nil }
        let dir = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dir >= 0 else { return nil }
        defer { close(dir) }
        var info = stat()
        guard fstat(dir, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o077 == 0 else {
            return nil
        }

        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants]
        ) else {
            return nil
        }

        let candidates = entries
            .filter { url in
                url.pathExtension.lowercased() == "json"
                    && !ignoredAutoDiscoveryFilenames.contains(url.lastPathComponent.lowercased())
            }
            .sorted { lhs, rhs in
                let lhsDate = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let rhsDate = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                if lhsDate != rhsDate { return lhsDate > rhsDate }
                return lhs.lastPathComponent < rhs.lastPathComponent
            }
            .prefix(maxAutoDiscoveryCandidates)

        var best: (discovered: Discovered, modifiedAt: Date)?
        for url in candidates {
            guard let report = read(url) else { continue }
            let modifiedAt = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let current = (Discovered(url: url, report: report), modifiedAt)
            guard let existing = best else {
                best = current
                continue
            }
            if report.asOf > existing.discovered.report.asOf
                || (report.asOf == existing.discovered.report.asOf && modifiedAt > existing.modifiedAt) {
                best = current
            }
        }
        return best?.discovered
    }

    static func read(_ url: URL) -> Self? {
        var original = stat()
        guard url.isFileURL, (url.host ?? "").isEmpty, url.pathExtension.lowercased() == "json",
              fstatat(AT_FDCWD, url.path, &original, AT_SYMLINK_NOFOLLOW_ANY) == 0,
              original.st_mode & S_IFMT == S_IFREG, original.st_flags & UInt32(SF_DATALESS) == 0,
              original.st_size > 0, original.st_size <= maximumBytes,
              let info = try? url.resourceValues(forKeys: [.volumeIsLocalKey, .isUbiquitousItemKey]),
              info.volumeIsLocal == true, info.isUbiquitousItem != true else { return nil }
        let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var details = stat()
        var volume = statfs()
        guard fstat(fd, &details) == 0, (details.st_mode & S_IFMT) == S_IFREG,
              details.st_flags & UInt32(SF_DATALESS) == 0, details.st_size == original.st_size,
              details.st_dev == original.st_dev, details.st_ino == original.st_ino,
              fstatfs(fd, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0,
              let bytes = try? handle.read(upToCount: maximumBytes + 1), bytes.count == details.st_size
        else { return nil }
        return parse(bytes, now: Int64(Date.now.timeIntervalSince1970 * 1000))
    }

    static func parse(_ bytes: Data, now: Int64) -> Self? {
        guard bytes.count <= maximumBytes, !bytes.contains(0),
              let report = try? JSONDecoder().decode(Self.self, from: bytes),
              let json = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any],
              Set(json.keys) == ["version","project","revision","profile","asOf","expiresAt","performance","outcome","options","blocked"],
              let seats = json["options"] as? [[String: Any]],
              seats.allSatisfy({ Set($0.keys) == ["stage","harness","model","account","pool","status","capacity","observedAt","remaining"] }),
              let blocks = json["blocked"] as? [[String: Any]],
              blocks.allSatisfy({ Set($0.keys) == ["stage","model","reason"] }),
              memberCount(bytes) == 10 + seats.count * 9 + blocks.count * 3,
              report.valid(now: now) else { return nil }
        return report
    }

    // Foundation silently collapses duplicate keys, including escaped spellings.
    private static func memberCount(_ bytes: Data) -> Int {
        var quoted = false, escaped = false, count = 0
        for byte in bytes {
            if escaped { escaped = false }
            else if byte == 92 { escaped = true }
            else if byte == 34 { quoted.toggle() }
            else if !quoted && byte == 58 { count += 1 }
        }
        return count
    }

    private static func identifier(_ text: String) -> Bool {
        !text.isEmpty && text.utf16.count <= 256 && !text.unicodeScalars.contains {
            $0.properties.isWhitespace || GlobalChatController.hidesText($0)
        }
    }

    private func valid(now: Int64) -> Bool {
        guard version == 1, Self.identifier(project), asOf >= 0, asOf <= now,
              [nil, "approved-cloud", "restricted", "disabled", "local-only"].contains(profile),
              (profile == nil) == (revision == nil), (profile == nil) == (expiresAt == nil),
              revision.map(Self.identifier) ?? true,
              expiresAt.map({ $0 == Self.noExpiry || (0...253_402_300_799_999).contains($0) }) ?? true
        else { return false }
        var selected: [Stage: Seat] = [:]
        var seats = Set<[String]>()
        var readings: [[String]: Seat] = [:]
        for seat in options {
            guard performance || seat.stage == .director, seat.valid(at: asOf),
                  seats.insert([seat.stage.rawValue, seat.model, seat.account]).inserted else { return false }
            if seat.status == .selected {
                guard selected.updateValue(seat, forKey: seat.stage) == nil else { return false }
            }
            if seat.status != .unavailable,
               let other = readings.updateValue(seat, forKey: [seat.pool, seat.account]),
               (other.remaining, other.observedAt) != (seat.remaining, seat.observedAt) { return false }
        }
        var blocks: [[String]: String] = [:]
        for block in blocked {
            let unsupported = block.model == "unsupported"
            guard performance || block.stage == .director,
                  unsupported || Self.destination(block.stage, block.model) != nil,
                  unsupported || block.reason != "unsupported",
                  !unsupported || !["denied", "unavailable", "exhausted"].contains(block.reason),
                  blocks.updateValue(block.reason, forKey: [block.stage.rawValue, block.model]) == nil,
                  validReason(block.reason) else { return false }
            // An unsupported explicit request leaves no candidates, even when policy supplies the reason.
            if unsupported {
                guard !options.contains(where: { $0.stage == block.stage }),
                      blocked.lazy.filter({ $0.stage == block.stage }).count == 1 else { return false }
            }
        }
        // Blockers apply to a model only when none of its accounts is usable.
        for (key, group) in Dictionary(grouping: options, by: { [$0.stage.rawValue, $0.model] }) {
            let usable = group.contains { $0.status == .selected || $0.status == .eligible }
            guard !usable || group.contains(where: { selected[$0.stage] != nil }) else { return false }
            let expected = usable ? nil : group.contains { $0.status == .exhausted } ? "exhausted" : "unavailable"
            guard blocks.removeValue(forKey: key) == expected else { return false }
        }
        guard !blocks.values.contains(where: { $0 == "exhausted" || $0 == "unavailable" }) else { return false }
        guard profile == "approved-cloud" || profile == "restricted", let expiresAt, expiresAt > asOf
        else { return options.isEmpty && outcome == .manual }
        guard selected[.director] != nil, !performance || selected[.performance] != nil
        else { return outcome == .manual }
        let preview = profile == "restricted" || selected.values.contains { $0.account != "current" || $0.pool == "agy-claude" }
        return outcome == (preview ? .previewOnly : .review)
    }

    private func validReason(_ reason: String) -> Bool {
        switch reason {
        case "missing-policy", "project-mismatch": return profile == nil
        case "revision-changed", "policy-not-effective": return profile != nil && options.isEmpty
        case "expired-policy": return (expiresAt ?? Self.noExpiry) <= asOf
        case "ai-disabled": return profile == "disabled"
        case "no-local-planner": return profile == "local-only"
        case "unsupported", "denied", "unavailable", "exhausted":
            return (profile == "approved-cloud" || profile == "restricted") && (expiresAt ?? 0) > asOf
        default: return false
        }
    }
}
