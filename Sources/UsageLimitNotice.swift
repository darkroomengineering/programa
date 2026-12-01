import Foundation

/// The notice an agent prints when it stops at its usage limit, read from its terminal text.
///
/// Claude Code: "You've hit your limit · resets 3pm (Europe/Lisbon)",
/// "You've hit your weekly limit · resets Dec 3, 4pm (Europe/Lisbon)",
/// "5-hour limit reached ∙ resets 4am", "Claude usage limit reached. Your limit will reset at 3pm (America/Chicago).",
/// "Claude AI usage limit reached|1764601200".
/// Codex: "You’ve hit your usage limit. … try again at 4:12 PM.", "… Try again at Dec 2nd, 2026 4:12 PM.",
/// "… Try again in 2 hours 13 minutes."
struct UsageLimitNotice: Equatable {
    /// The notice line with its leading decoration stripped; the same line seen again is the same notice.
    let line: String
    /// Nil when the notice gives no reset time this parser can read.
    let resetsAt: Date?

    /// The furthest ahead a reset may be. Claude Code's weekly limit is the longest window.
    static let maximumWait: TimeInterval = 8 * 86_400

    /// The last limit notice among the final `lines` non-empty lines of a terminal's text. Only a
    /// line that starts with a notice, after the glyphs the agents print before one, counts, so
    /// an agent's reply that mentions or quotes one does not.
    static func find(in text: String, now: Date, timeZone: TimeZone, lines limit: Int = 12) -> UsageLimitNotice? {
        let tail = tail(of: text, lines: limit)
        for index in tail.indices.reversed() {
            let line = stripped(tail[index])
            guard matches(noticeStart, line) else { continue }
            // A narrow terminal wraps the notice, so its time can sit on the next line.
            let notice = ([line] + tail[(index + 1)...].prefix(2)).joined(separator: " ")
            return UsageLimitNotice(line: line, resetsAt: parse(notice, now: now, timeZone: timeZone))
        }
        return nil
    }

    /// When the limit in `text` resets. A time without a date is its next occurrence after `now`;
    /// a time zone in parentheses overrides `timeZone`. Any wording this does not recognise
    /// between the keyword and the time, such as a weekday, gives nil rather than a guess.
    static func parse(_ text: String, now: Date, timeZone: TimeZone) -> Date? {
        guard let date = unboundedParse(text, now: now, timeZone: timeZone), date.timeIntervalSince1970.isFinite,
              date.timeIntervalSince(now) <= maximumWait else { return nil }
        return date
    }

    /// Whether Enter in this terminal could do something other than send a typed message. At a
    /// limit Claude Code opens its /rate-limit-options menu by itself ("Stop and wait for limit to
    /// reset", usage credits, "Upgrade your plan"), where Enter picks the highlighted option, and
    /// its own automatic continue prefills "continue" into the prompt.
    static func blocksTyping(_ text: String, lines limit: Int = 12) -> Bool {
        let tail = tail(of: text, lines: limit).map(stripped)
        if tail.contains(where: { line in menuMarkers.contains { line.localizedCaseInsensitiveContains($0) } }) { return true }
        if tail.contains(where: { matches(cursorOption, $0) }) { return true }
        // Numbered lines under the notice are menu options; above it they are the agent's reply.
        guard let notice = tail.lastIndex(where: { matches(noticeStart, $0) }) else { return false }
        return tail[(notice + 1)...].contains { matches(numberedOption, $0) }
    }

    private static func tail(of text: String, lines limit: Int) -> [String] {
        Array(text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .suffix(limit))
    }

    /// Drops only the glyphs Claude Code (⎿ ⏺ ● ⚠ │) and Codex (■ ⚠ │) print before a message.
    private static func stripped(_ line: String) -> String {
        String(String.UnicodeScalarView(line.unicodeScalars.drop { leadingGlyphs.contains($0) || $0.properties.isWhitespace }))
    }

    private static let leadingGlyphs: Set<Unicode.Scalar> = ["\u{23BF}", "\u{23FA}", "\u{25CF}", "\u{25A0}", "\u{26A0}", "\u{FE0F}", "\u{2502}"]

    private static let menuMarkers = [
        "What do you want to do?", "Stop and wait for limit to reset", "Wait for limit to reset",
        "continue automatically", "Upgrade your plan", "Ask your admin for more usage", "Add funds to continue",
        "Continuing shortly", "Continuing automatically", "· limit resets", "Press enter to continue", "continuing now",
        "is continuing your task",
    ]

    private static func unboundedParse(_ text: String, now: Date, timeZone: TimeZone) -> Date? {
        if let epoch = capture(epochNotice, in: text, group: 1).flatMap(TimeInterval.init) {
            return Date(timeIntervalSince1970: epoch)
        }
        guard let keyword = keyword.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let restRange = Range(keyword.range(at: 2), in: text) else { return nil }
        let rest = String(text[restRange])
        let relative = keyword.range(at: 1).location != NSNotFound
        return relative ? parseDuration(rest).map(now.addingTimeInterval) : parseTime(rest, now: now, timeZone: timeZone)
    }

    private static func parseDuration(_ text: String) -> TimeInterval? {
        guard let match = duration.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range, in: text) else { return nil }
        var seconds: TimeInterval = 0
        let parts = durationPart.matches(in: text, range: NSRange(range, in: text))
        for part in parts {
            guard let amount = Range(part.range(at: 1), in: text).flatMap({ Double(text[$0]) }),
                  let unit = Range(part.range(at: 2), in: text).map({ text[$0].lowercased() }) else { return nil }
            let scale: TimeInterval = switch unit.first {
            case "d": 86_400
            case "h": 3_600
            case "m": 60
            default: 1
            }
            seconds += amount * scale
        }
        return parts.isEmpty || seconds <= 0 ? nil : seconds
    }

    private static func parseTime(_ text: String, now: Date, timeZone: TimeZone) -> Date? {
        let range = NSRange(text.startIndex..., in: text)
        guard let match = clock.firstMatch(in: text, range: range) else { return nil }
        func group(_ index: Int) -> String? {
            Range(match.range(at: index), in: text).map { String(text[$0]) }
        }
        guard var hour = group(4).flatMap(Int.init) else { return nil }
        let minute = group(5).flatMap(Int.init) ?? 0
        guard minute < 60 else { return nil }
        if let meridiem = group(6)?.lowercased() {
            guard (1...12).contains(hour) else { return nil }
            hour = hour % 12 + (meridiem == "p" ? 12 : 0)
        } else {
            // "resets 3" with neither a minute nor am/pm is not a time.
            guard group(5) != nil, hour < 24 else { return nil }
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = Locale(identifier: "en_US_POSIX")
        calendar.timeZone = group(7).flatMap { TimeZone(identifier: $0) ?? TimeZone(abbreviation: $0) } ?? timeZone
        var components = DateComponents(hour: hour, minute: minute, second: 0)
        guard let month = group(1) else {
            return calendar.nextDate(after: now, matching: components, matchingPolicy: .nextTime)
        }
        guard let monthIndex = months.firstIndex(where: { month.lowercased().hasPrefix($0) }),
              let day = group(2).flatMap(Int.init), (1...31).contains(day) else { return nil }
        components.month = monthIndex + 1
        components.day = day
        if let year = group(3).flatMap(Int.init) {
            components.year = year
            return calendar.date(from: components)
        }
        // A reset that passed moments ago stays in the past instead of moving to next year.
        return calendar.nextDate(after: now.addingTimeInterval(-86_400), matching: components, matchingPolicy: .nextTime)
    }

    private static func matches(_ expression: NSRegularExpression, _ text: String) -> Bool {
        expression.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    private static func capture(_ expression: NSRegularExpression, in text: String, group: Int) -> String? {
        expression.firstMatch(in: text, range: NSRange(text.startIndex..., in: text))
            .flatMap { Range($0.range(at: group), in: text) }
            .map { String(text[$0]) }
    }

    private static let months = ["jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"]

    private static func expression(_ pattern: String) -> NSRegularExpression {
        // The patterns are constants; a typo fails every parser test.
        try! NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
    }

    private static let noticeStart = expression(
        #"^(?:you['’]ve (?:hit|reached) your\b[^.·∙]*\blimit|claude(?: ai)? usage limit reached|(?:\d{1,3}[- ]hours?|weekly|daily|session|usage|opus|sonnet) limit reached\b)"#
    )
    private static let epochNotice = expression(#"usage limit reached\|(\d{10})\b"#)
    /// Group 1 is set for a relative reset ("in 2 hours"); group 2 is the text after the keyword.
    private static let keyword = expression(
        #"\b(?:(?:resets?|try again|available again)\s+(in)\b|(?:resets?|will reset|try again|available again)(?:\s+(?:at|on))?\b)\s*(.*)$"#
    )
    private static let duration = expression(
        #"^(?:\d{1,4}\s*(?:days?|d|hours?|hrs?|h|minutes?|mins?|m|seconds?|secs?|s)\b[\s,]*(?:and\s+)?)+"#
    )
    private static let cursorOption = expression(#"^[❯›>▶]\s*\d{1,2}[.)]\s"#)
    private static let numberedOption = expression(#"^\d{1,2}[.)]\s+\S"#)
    private static let durationPart = expression(#"(\d{1,4})\s*(days?|d|hours?|hrs?|h|minutes?|mins?|m|seconds?|secs?|s)\b"#)
    /// Groups: 1 month, 2 day, 3 year, 4 hour, 5 minute, 6 am/pm, 7 time zone.
    private static let clock = expression(
        #"^(?:(jan|feb|mar|apr|may|jun|jul|aug|sep|sept|oct|nov|dec)[a-z]*\.?\s+(\d{1,2})(?:st|nd|rd|th)?,?\s+(?:(\d{4}),?\s+)?(?:at\s+)?)?(\d{1,2})(?::(\d{2}))?\s*(?:([ap])\.?\s?m\b\.?)?(?=$|[\s.,·∙)(])(?:\s*\(([^)\s]+)\))?"#
    )
}
