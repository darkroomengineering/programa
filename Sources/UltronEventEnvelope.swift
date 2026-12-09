import Foundation

public enum UltronWorkState: String, Codable, CaseIterable, Sendable {
    case working = "working"
    case waitingForHuman = "waiting_for_human"
    case blocked = "blocked"
    case done = "done"
    case failed = "failed"

    public var isTerminal: Bool {
        switch self {
        case .done, .failed:
            return true
        case .working, .waitingForHuman, .blocked:
            return false
        }
    }

    public static func canTransition(from: UltronWorkState, to: UltronWorkState) -> Bool {
        guard from != to else {
            return false
        }
        if from.isTerminal {
            return to == .working
        }
        return true
    }
}

public enum UltronEventKind: String, Codable, CaseIterable, Sendable {
    case seatState = "seat.state"
    case taskUpdate = "task.update"
    case needsInput = "needs_input"
    case artifactReady = "artifact.ready"
    case healthChange = "health.change"
}

public struct UltronEventEnvelope: Codable, Sendable, Equatable {
    public let id: String
    public let source: String
    public let kind: UltronEventKind
    public let ts: String
    public let taskId: String?
    public let status: String?
    public let title: String
    public let body: String?
    public let links: [String: String]

    public init(
        id: String = UUID().uuidString,
        source: String,
        kind: UltronEventKind,
        ts: String = Self.isoTimestamp(),
        taskId: String? = nil,
        status: String? = nil,
        title: String,
        body: String? = nil,
        links: [String: String] = [:]
    ) {
        self.id = id
        self.source = source
        self.kind = kind
        self.ts = ts
        self.taskId = taskId
        self.status = status
        self.title = title
        self.body = Self.sanitizeMetadataBody(body)
        self.links = links
    }

    public static func isoTimestamp(_ date: Date = Date()) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    public static func sanitizeMetadataBody(_ raw: String?, maxBytes: Int = 512) -> String? {
        guard let raw, !raw.isEmpty, maxBytes > 0 else {
            return nil
        }

        let stripped = stripANSIEscapes(raw)

        var collapsed = String()
        collapsed.reserveCapacity(min(stripped.count, maxBytes))
        var previousWasSpace = true

        for scalar in stripped.unicodeScalars {
            let value = scalar.value
            let isControl = value < 0x20 || value == 0x7F || (value >= 0x80 && value <= 0x9F)
            if isControl || CharacterSet.whitespacesAndNewlines.contains(scalar) {
                if !previousWasSpace {
                    collapsed.append(" ")
                    previousWasSpace = true
                }
            } else {
                collapsed.unicodeScalars.append(scalar)
                previousWasSpace = false
            }
        }

        while collapsed.last == " " {
            collapsed.removeLast()
        }

        guard !collapsed.isEmpty else {
            return nil
        }

        if collapsed.utf8.count <= maxBytes {
            return collapsed
        }

        var truncated = String()
        truncated.reserveCapacity(maxBytes)
        var byteCount = 0

        for character in collapsed {
            let charBytes = String(character).utf8.count
            if byteCount + charBytes > maxBytes {
                break
            }
            truncated.append(character)
            byteCount += charBytes
        }

        let trimmed = truncated.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? nil : trimmed
    }

    private enum CodingKeys: String, CodingKey {
        case id, source, kind, ts, taskId, status, title, body, links
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(source, forKey: .source)
        try container.encode(kind, forKey: .kind)
        try container.encode(ts, forKey: .ts)
        if let taskId { try container.encode(taskId, forKey: .taskId) } else { try container.encodeNil(forKey: .taskId) }
        if let status { try container.encode(status, forKey: .status) } else { try container.encodeNil(forKey: .status) }
        try container.encode(title, forKey: .title)
        if let body { try container.encode(body, forKey: .body) } else { try container.encodeNil(forKey: .body) }
        try container.encode(links, forKey: .links)
    }

    public func toJSONObject() -> [String: Any] {
        return [
            "id": id,
            "source": source,
            "kind": kind.rawValue,
            "ts": ts,
            "taskId": taskId ?? NSNull(),
            "status": status ?? NSNull(),
            "title": title,
            "body": body ?? NSNull(),
            "links": links,
        ]
    }

    public func toJSONLine() -> String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(self) else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    public func toSSEFrame() -> String {
        let safeId = id
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: "")
        let payload = toJSONLine() ?? "{}"
        return "id: \(safeId)\nevent: \(kind.rawValue)\ndata: \(payload)\n\n"
    }

    private static func stripANSIEscapes(_ input: String) -> String {
        guard input.contains("\u{1B}") else {
            return input
        }

        let scalars = Array(input.unicodeScalars)
        var result = String()
        result.reserveCapacity(input.count)

        var i = 0
        while i < scalars.count {
            if scalars[i].value == 0x1B {
                i += 1
                guard i < scalars.count else { break }
                let next = scalars[i].value
                if next == 0x5B { // CSI: ESC [
                    i += 1
                    while i < scalars.count {
                        let v = scalars[i].value
                        i += 1
                        if v >= 0x40 && v <= 0x7E {
                            break
                        }
                    }
                } else if next == 0x5D { // OSC: ESC ]
                    i += 1
                    while i < scalars.count {
                        let v = scalars[i].value
                        if v == 0x07 { // BEL
                            i += 1
                            break
                        }
                        if v == 0x1B && i + 1 < scalars.count && scalars[i + 1].value == 0x5C { // ST: ESC \
                            i += 2
                            break
                        }
                        i += 1
                    }
                } else {
                    i += 1
                }
            } else {
                result.unicodeScalars.append(scalars[i])
                i += 1
            }
        }
        return result
    }
}
