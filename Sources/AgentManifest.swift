// Screen-manifest agent detection (docs/plans/screen-manifest-detection.md), v2 tier of #164's
// agent activity state model. `AgentManifest` is the Codable schema for a single agent's
// declarative screen-pattern rules (bundled JSON in Resources/AgentDetection/*.json, optionally
// overlaid by a user override at ~/.config/programa/agent-detection/<agent>.json — see
// AgentManifestLoader.swift). Full schema spec + authoring guidance: docs/agent-detection-manifests.md.
//
// `classify(text:)` is a pure function (no threading/engine dependency) so it's directly
// unit-testable (programaTests/AgentManifestTests.swift) without touching AgentScreenDetectionEngine.
import Foundation

/// A single agent's screen-pattern manifest (schema v1). Decoded from bundled or user-override
/// JSON — see the file header for locations/precedence.
struct AgentManifest: Codable, Sendable, Equatable {
    let version: Int
    /// Stable identifier, e.g. "claude-code" — matches the bundled JSON filename (without
    /// extension) and is the key manifests are looked up by (`AgentManifestLoader.manifest(forAgent:)`).
    let agent: String
    let displayName: String
    let recognize: Recognizer
    /// State classification rules, checked in descending `priority` order — see `classify(text:)`.
    let states: [StateRule]

    enum CodingKeys: String, CodingKey {
        case version
        case agent
        case displayName = "display_name"
        case recognize
        case states
    }

    /// Phase A ("recognition") signals: what makes a surface a *candidate* for Phase B sampling
    /// in the first place. `processNames` is the ideal signal (an exact foreground-command match
    /// from shell-integration telemetry); `screenPatterns` is the always-available fallback used
    /// by `AgentScreenDetectionEngine`'s slow-cadence recognition scan when no foreground-command
    /// signal exists on the wire (see that file's header for why v1 uses the fallback exclusively).
    struct Recognizer: Codable, Sendable, Equatable {
        let processNames: [String]
        /// Command names another tool also uses (`agent`, AWS's `copilot`, pressly's `goose`).
        /// One of these never makes a terminal an agent terminal by itself: it only keeps a
        /// terminal that `screenPatterns` already recognized as this agent, the way `processNames`
        /// does. Optional in JSON.
        let ambiguousProcessNames: [String]
        let screenPatterns: [String]

        init(processNames: [String], ambiguousProcessNames: [String] = [], screenPatterns: [String]) {
            self.processNames = processNames
            self.ambiguousProcessNames = ambiguousProcessNames
            self.screenPatterns = screenPatterns
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            processNames = try container.decode([String].self, forKey: .processNames)
            ambiguousProcessNames = try container.decodeIfPresent([String].self, forKey: .ambiguousProcessNames) ?? []
            screenPatterns = try container.decode([String].self, forKey: .screenPatterns)
        }

        enum CodingKeys: String, CodingKey {
            case processNames = "process_names"
            case ambiguousProcessNames = "ambiguous_process_names"
            case screenPatterns = "screen_patterns"
        }
    }

    /// One classification bucket's rules. `bucket` is one of "working" | "blocked" | "idle" |
    /// "done" (manifest-internal vocabulary — "done" collapses to the wire's `.idle` at report
    /// time; see docs/plans/screen-manifest-detection.md §1.2 for why a 4th wire state was
    /// rejected). `confidence` / `sourceNotes` are documentation-only (never read by code) —
    /// greppable markers for which patterns are verified vs. best-effort guesses.
    struct StateRule: Codable, Sendable, Equatable {
        let bucket: String
        /// Higher priority is checked first within one sample; the first matching bucket wins.
        let priority: Int
        /// Only the last N lines of the sampled text are matched against this rule's patterns —
        /// keeps matching cheap and reduces false positives from scrollback-adjacent text.
        let anchorLastNLines: Int
        /// `NSRegularExpression` (ICU) syntax.
        let patterns: [String]
        let confidence: String
        let sourceNotes: String?

        enum CodingKeys: String, CodingKey {
            case bucket
            case priority
            case anchorLastNLines = "anchor_last_n_lines"
            case patterns
            case confidence
            case sourceNotes = "source_notes"
        }
    }
}

extension AgentManifest {
    /// Result of a single `classify(text:)` call.
    struct ClassificationResult: Equatable, Sendable {
        let bucket: String
        let matchedPattern: String
        /// Identifies which approval box a `blocked` match is: a hash of the lines ending at the
        /// bottom-most blocked match. Nil for every other bucket.
        var blockedFingerprint: Int? = nil
    }

    private static let blockedFingerprintLines = 5

    /// Classifies `text` (typically the last ~60 lines of a terminal surface's visible screen +
    /// scrollback, per `AgentScreenDetectionEngine`'s Phase B sample) against this manifest's
    /// `states`, checked in descending `priority` order — first matching bucket wins. Each rule
    /// is matched only against the last `anchorLastNLines` lines of `text`, not the whole sample.
    ///
    /// Pure function: no engine/threading dependency, safe to call from any thread (the engine
    /// always calls this off-main — see AgentScreenDetectionEngine.swift).
    func classify(text: String) -> ClassificationResult? {
        guard !text.isEmpty else { return nil }
        let cappedText = Self.cappedSample(text)
        let orderedStates = states.sorted { $0.priority > $1.priority }
        for stateRule in orderedStates {
            let anchoredText = Self.tailLines(cappedText, maxLines: stateRule.anchorLastNLines)
            guard !anchoredText.isEmpty else { continue }
            let range = NSRange(anchoredText.startIndex..<anchoredText.endIndex, in: anchoredText)
            if stateRule.bucket == "blocked" {
                if let result = Self.classifyBlocked(stateRule, anchoredText: anchoredText, range: range, sample: cappedText) {
                    return result
                }
                continue
            }
            for pattern in stateRule.patterns {
                guard let regex = Self.compiledRegex(pattern) else { continue }
                if regex.firstMatch(in: anchoredText, options: [], range: range) != nil {
                    return ClassificationResult(bucket: stateRule.bucket, matchedPattern: pattern)
                }
            }
        }
        return nil
    }

    /// A blocked rule's result, fingerprinted from its bottom-most match across all patterns: an
    /// answered box still on screen above a new one must not identify the new one. Text after the
    /// match end (typed answer, input field, selection cursor) stays out, so typing never changes
    /// it. The lines come from the whole sample rather than the anchored window, so a box drifting
    /// up toward the window's top edge keeps its context and its fingerprint.
    private static func classifyBlocked(_ rule: StateRule, anchoredText: String, range: NSRange, sample: String) -> ClassificationResult? {
        var firstMatchedPattern: String?
        var bottomMostEnd = -1
        for pattern in rule.patterns {
            guard let regex = compiledRegex(pattern),
                  let last = regex.matches(in: anchoredText, options: [], range: range).last else { continue }
            if firstMatchedPattern == nil { firstMatchedPattern = pattern }
            bottomMostEnd = max(bottomMostEnd, NSMaxRange(last.range))
        }
        guard let firstMatchedPattern else { return nil }
        // `anchoredText` is a suffix of `sample`, so its UTF-16 offsets shift by the length difference.
        let endOffset = sample.utf16.count - anchoredText.utf16.count + bottomMostEnd
        let end = String.Index(utf16Offset: endOffset, in: sample)
        let lines = sample[..<end].split(separator: "\n", omittingEmptySubsequences: false).suffix(blockedFingerprintLines)
        return ClassificationResult(
            bucket: rule.bucket,
            matchedPattern: firstMatchedPattern,
            blockedFingerprint: lines.joined(separator: "\n").hashValue
        )
    }

    /// True when any `recognize.screenPatterns` entry matches `text` (Phase A recognition).
    func recognizes(text: String) -> Bool {
        guard !text.isEmpty else { return false }
        let cappedText = Self.cappedSample(text)
        let range = NSRange(cappedText.startIndex..<cappedText.endIndex, in: cappedText)
        return recognize.screenPatterns.contains { pattern in
            Self.compiledRegex(pattern)?.firstMatch(in: cappedText, options: [], range: range) != nil
        }
    }

    /// Every pattern (recognition and state rules) that fails to compile. A manifest with any
    /// invalid pattern is rejected at load (`AgentManifestLoader`), so it never reaches sampling.
    func invalidPatterns() -> [String] {
        let all = recognize.screenPatterns + states.flatMap(\.patterns)
        return all.filter { Self.compiledRegex($0) == nil }
    }

    /// Upper bound on the text one rule matches against. Agent state lives at the bottom of the
    /// screen, so an oversized sample keeps its tail. Bounds regex cost per sample.
    static let maxSampleUTF8Bytes = 64 * 1024

    static func cappedSample(_ text: String) -> String {
        guard text.utf8.count > maxSampleUTF8Bytes else { return text }
        // A scalar split at the cut decodes to U+FFFD, which no pattern relies on.
        return String(decoding: text.utf8.suffix(maxSampleUTF8Bytes), as: UTF8.self)
    }

    /// Compiles each distinct pattern once per process; the sampling loop runs every tick.
    static func compiledRegex(_ pattern: String) -> NSRegularExpression? {
        AgentManifestRegexCache.shared.regex(for: pattern)
    }

    private static func tailLines(_ text: String, maxLines: Int) -> String {
        guard maxLines > 0 else { return text }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.count > maxLines else { return text }
        return lines.suffix(maxLines).joined(separator: "\n")
    }
}

/// Process-wide compiled-regex cache for manifest patterns. `NSRegularExpression` is immutable
/// and safe to share across threads once built. Invalid patterns cache as a miss.
final class AgentManifestRegexCache: @unchecked Sendable {
    static let shared = AgentManifestRegexCache()

    private let lock = NSLock()
    private var compiled: [String: NSRegularExpression?] = [:]

    func regex(for pattern: String) -> NSRegularExpression? {
        lock.lock()
        defer { lock.unlock() }
        if let cached = compiled[pattern] { return cached }
        let regex = try? NSRegularExpression(pattern: pattern)
        compiled[pattern] = .some(regex)
        return regex
    }
}

extension AgentActivityState {
    /// Maps a manifest's internal bucket name (`AgentManifest.StateRule.bucket`) to the 3-value
    /// wire state. "done" collapses to `.idle` — see docs/plans/screen-manifest-detection.md
    /// §1.2 for why a 4th wire state was rejected for v1 (hooks don't distinguish "just
    /// finished" from "idle" either, so this keeps both detection tiers reporting the same
    /// vocabulary). Returns `nil` for an unrecognized bucket string (e.g. a user-authored
    /// override manifest with a typo) so callers can skip the sample rather than crash/guess.
    init?(manifestBucket: String) {
        switch manifestBucket {
        case "working": self = .working
        case "blocked": self = .blocked
        case "idle", "done": self = .idle
        default: return nil
        }
    }
}
