import CryptoKit
import Foundation

/// An explicitly pasted, offline Engine v1 export. Never retain the source or merge runs.
struct RunSnapshot {
    struct Attempt {
        let order: Int
        let retry: Int
        let harness: String
        let model: String?
        let outcome: String
        let evidence: String
        let reason: String
        let duration: Int?
        let counts: [String: Int]
        var metrics: [Int?] {
            [duration] + RunSnapshot.keys.map { counts[$0] }
        }
        var status: String {
            reason == "running" && retry > 0 ? "retrying" : reason
        }
    }

    let updated: Date
    let attempts: [Attempt]
    let truncated: Int
    let selectionKey: String
    static let keys = ["inputTokens", "outputTokens", "cacheReadTokens", "cacheWriteTokens", "reasoningTokens", "totalTokens"]
    private static let models: Set<String> = [
        "claude-opus-5-5",
        "claude-sonnet-5-5",
        "claude-fable-5-2",
        "claude-haiku-5-5",
        "gpt-6.3-astra",
        "gpt-6.2-sol",
        "gemini-4-hydrogen-medium",
        "gemini-4-neon-high",
        "claude-opus-5-5-medium",
        "claude-sonnet-5-5-medium",
    ]
    private static let outcomes = [
        "completed": "succeeded",
        "running": "in_progress",
        "cancelled": "cancelled",
        "approval": "escalated",
        "policy": "escalated",
        "quota": "escalated",
        "timeout": "failed",
        "error": "failed",
        "interrupted": "failed",
        "unknown": "in_progress",
    ]
    private typealias Object = [String: Any]

    private static func count(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber,
              ["i", "q", "Q"].contains(String(cString: number.objCType)),
              let count = value as? Int, (0...9_007_199_254_740_991).contains(count) else { return nil }
        return count
    }

    private static func usage(_ value: Any?) -> [String: Int]? {
        guard let data = value as? Object, Set(data.keys) == Set(keys) else { return nil }
        var result: [String: Int] = [:]
        for key in keys where !(data[key] is NSNull) {
            guard let n = count(data[key]) else { return nil }
            result[key] = n
        }
        return result
    }

    private static func timestamp(_ text: String) -> Date? {
        let parser = ISO8601DateFormatter()
        parser.formatOptions = [.withInternetDateTime]
        if text.contains(".") { parser.formatOptions.insert(.withFractionalSeconds) }
        return parser.date(from: text)
    }

    init?(_ text: String, scope: String) {
        guard !scope.isEmpty, text.utf8.count <= 65536,
              let source = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? Object,
              Set(source.keys) == ["schemaVersion", "updatedAt", "attempts", "truncated", "totals"],
              Self.count(source["schemaVersion"]) == 1,
              let timestamp = source["updatedAt"] as? String,
              let updated = Self.timestamp(timestamp),
              let truncated = Self.count(source["truncated"]),
              Self.usage(source["totals"]) != nil,
              let rows = source["attempts"] as? [Object], (1...50).contains(rows.count)
        else { return nil }

        var attempts: [Attempt] = []
        for row in rows {
            guard Set(row.keys) == ["order", "retry", "harness", "model", "durationMs", "outcome", "evidence", "stopReason", "usage"],
                  let order = Self.count(row["order"]), order > (attempts.last?.order ?? 0),
                  let retry = Self.count(row["retry"]),
                  let harness = row["harness"] as? String, ["claude", "codex", "agy"].contains(harness),
                  row["model"] is NSNull || Self.models.contains(row["model"] as? String ?? ""),
                  row["durationMs"] is NSNull || Self.count(row["durationMs"]) != nil,
                  let outcome = row["outcome"] as? String,
                  let reason = row["stopReason"] as? String, Self.outcomes[reason] == outcome,
                  let evidence = row["evidence"] as? String, ["pass", "fail", "cannot_tell", "missing"].contains(evidence),
                  let counts = Self.usage(row["usage"]) else { return nil }
            if let input = counts["inputTokens"], (counts["cacheReadTokens"] ?? 0) + (counts["cacheWriteTokens"] ?? 0) > input { return nil }
            if let output = counts["outputTokens"], (counts["reasoningTokens"] ?? 0) > output { return nil }
            let total = counts["inputTokens"].flatMap { input in counts["outputTokens"].map { input + $0 } }
            guard total == counts["totalTokens"], reason != "completed" || (total != nil && evidence == "pass") else { return nil }
            attempts.append(Attempt(order: order, retry: retry, harness: harness, model: row["model"] as? String,
                                    outcome: outcome, evidence: evidence, reason: reason,
                                    duration: Self.count(row["durationMs"]), counts: counts))
        }
        self.attempts = attempts
        self.updated = updated
        self.truncated = truncated
        self.selectionKey = Data(SHA256.hash(data: Data((scope + "\0" + text).utf8))).base64EncodedString()
    }

    func isStale(at now: Date) -> Bool {
        !(0..<300).contains(now.timeIntervalSince(updated))
    }

    func diagnostics(index: Int, at now: Date) -> String {
        let row = attempts[index]
        let timestamp = ISO8601DateFormatter()
        timestamp.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        // Project identifiers, model names and the original clipboard text never leave the inspector.
        var fields = [
            "capturedAt=\(timestamp.string(from: updated))", "stale=\(isStale(at: now))",
            "statusAtCapture=\(row.outcome)", "reason=\(row.reason)",
            "evidence=\(row.evidence)", "retries=\(row.retry)",
        ]
        for (key, count) in zip(["durationMs"] + Self.keys, row.metrics) {
            if let count { fields.append("\(key)=\(count)") }
        }
        return fields.joined(separator: "\n")
    }
}
