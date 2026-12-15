import Foundation

/// A structured interactive choice parsed either from an agent hook (`GlobalChatPrompt`) or from
/// the visible tail of the terminal screen (e.g. Claude Code / Codex `❯ 1. / 2. / 3.` menus,
/// arrow-key pickers, or `[Y/n]` confirmations).
nonisolated struct DetectedTerminalPrompt: Equatable, Sendable {
    enum Source: Equatable, Sendable {
        case hook(promptID: UUID)
        case screenMenu
        case screenConfirmation
    }

    enum Action: Equatable, Sendable {
        /// Answer a hook-reported question prompt via `pickPrompt`.
        case hookPick(promptID: UUID, number: Int)
        /// Move a TUI cursor up (negative) or down (positive) and press Enter.
        case cursorDelta(Int)
        /// Send literal text (including `\r` when Enter is expected).
        case text(String)
        /// Focus the reply composer for a "Type something" / "Other" choice, optionally moving the cursor first.
        case focusReply(cursorDelta: Int?)
    }

    struct Option: Identifiable, Equatable, Sendable {
        let id: String
        /// Optional visible badge such as "1", "2", "Y", "N".
        let badge: String?
        let title: String
        let detail: String?
        let isHighlighted: Bool
        let isCustomReply: Bool
        let action: Action
    }

    let source: Source
    let question: String?
    let options: [Option]
    let supportsEscapeCancel: Bool
}

nonisolated enum TerminalPromptParser {
    /// Parses interactive choices for the mobile dock.
    ///
    /// - When `explicitPrompt` is a `.question`, enriches bare `optionCount` menus with labels read
    ///   from `screenText` so iOS/Android never show cryptic `1 / 2 / 3` chips when labels are on screen.
    /// - When `explicitPrompt` is `nil`, inspects the bottom of `screenText` for active TUI choice
    ///   menus (`❯ 1. …`, arrow-selected lists, numbered CLI prompts, or `[Y/n]` confirmations).
    /// - Returns `nil` for `.permission` prompts (handled by the dedicated Allow/Deny gate).
    static func parse(screenText: String?, explicitPrompt: GlobalChatPrompt?) -> DetectedTerminalPrompt? {
        if let explicitPrompt {
            switch explicitPrompt.kind {
            case .permission:
                return nil
            case .question:
                return parseHookQuestion(explicitPrompt, screenText: screenText)
            }
        }
        guard let screenText, !screenText.isEmpty else { return nil }
        return parseScreenTail(screenText)
    }

    private static func parseHookQuestion(_ prompt: GlobalChatPrompt, screenText: String?) -> DetectedTerminalPrompt? {
        let parsedScreen = screenText.flatMap { parseNumberedBlock(from: cleanedTailLines($0)) }
        let matchedScreen: ParsedNumberedBlock? = parsedScreen.flatMap { block in
            let isVerifiedMenu = block.hasCursorMarker || block.hasFooterHint || block.hasExplicitPromptLine
            guard isVerifiedMenu else { return nil }
            if let expectedCount = prompt.optionCount, block.options.count != expectedCount {
                return nil
            }
            if !questionMatches(hookText: prompt.text, screenQuestion: block.question) {
                return nil
            }
            return block
        }

        let labels: [String]
        if let hookLabels = prompt.optionLabels, !hookLabels.isEmpty {
            labels = hookLabels
        } else if let count = prompt.optionCount, count > 0 {
            if let matched = matchedScreen, matched.options.count == count {
                labels = matched.options.map(\.title)
            } else {
                labels = (1...min(count, 9)).map { "Option \($0)" }
            }
        } else if let matched = matchedScreen {
            labels = matched.options.map(\.title)
        } else {
            return nil
        }

        let options = labels.enumerated().map { index, label in
            let number = index + 1
            let detail = matchedScreen.flatMap { index < $0.options.count ? $0.options[index].detail : nil }
            let highlighted = matchedScreen?.selectedIndex == index
            return DetectedTerminalPrompt.Option(
                id: "hook-\(prompt.id.uuidString)-\(number)",
                badge: "\(number)",
                title: label,
                detail: detail,
                isHighlighted: highlighted,
                isCustomReply: looksLikeCustomReply(label),
                action: .hookPick(promptID: prompt.id, number: number)
            )
        }
        guard !options.isEmpty else { return nil }
        let trimmedQuestion = prompt.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return DetectedTerminalPrompt(
            source: .hook(promptID: prompt.id),
            question: trimmedQuestion.isEmpty ? matchedScreen?.question : trimmedQuestion,
            options: options,
            supportsEscapeCancel: true
        )
    }

    private static func questionMatches(hookText: String, screenQuestion: String?) -> Bool {
        let hookNorm = normalizePromptText(hookText)
        guard !hookNorm.isEmpty, let screenQuestion else { return true }
        let screenNorm = normalizePromptText(screenQuestion)
        guard !screenNorm.isEmpty else { return true }
        if hookNorm.contains(screenNorm) || screenNorm.contains(hookNorm) {
            return true
        }
        let hookTokens = Set(hookNorm.split(separator: " ").filter { $0.count >= 3 })
        let screenTokens = Set(screenNorm.split(separator: " ").filter { $0.count >= 3 })
        guard !hookTokens.isEmpty && !screenTokens.isEmpty else { return true }
        return !hookTokens.isDisjoint(with: screenTokens)
    }

    private static func normalizePromptText(_ text: String) -> String {
        text.lowercased()
            .unicodeScalars
            .map { CharacterSet.alphanumerics.contains($0) ? Character($0) : " " }
            .reduce(into: "") { acc, ch in
                if ch == " " {
                    if acc.last != " " { acc.append(ch) }
                } else {
                    acc.append(ch)
                }
            }
            .trimmingCharacters(in: .whitespaces)
    }

    private struct RawNumberedOption {
        let number: Int
        let title: String
        var detail: String?
        let hasCursor: Bool
        let lineIndex: Int
        let indent: Int
    }

    private struct ParsedNumberedBlock {
        let question: String?
        let options: [RawNumberedOption]
        let selectedIndex: Int?
        let hasCursorMarker: Bool
        let hasFooterHint: Bool
        let hasExplicitPromptLine: Bool
    }

    private static func cleanedTailLines(_ text: String) -> [String] {
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false).map { raw -> String in
            var line = String(raw)
            while let last = line.last, last == " " || last == "\t" || last == "\r" {
                line.removeLast()
            }
            return stripOuterBoxBorders(line)
        }
        while let last = lines.last, last.trimmingCharacters(in: .whitespaces).isEmpty {
            lines.removeLast()
        }
        if lines.count > 45 {
            lines = Array(lines.suffix(45))
        }
        return lines
    }

    private static func stripOuterBoxBorders(_ line: String) -> String {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.count >= 2 else { return line }
        let verticalBorders: Set<Character> = ["│", "┃", "║"]
        if let first = trimmed.first, let last = trimmed.last,
           verticalBorders.contains(first), verticalBorders.contains(last) {
            return String(trimmed.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
        }
        if let first = trimmed.first, verticalBorders.contains(first) {
            return String(trimmed.dropFirst())
        }
        return line
    }

    private static func parseScreenTail(_ text: String) -> DetectedTerminalPrompt? {
        let lines = cleanedTailLines(text)
        guard !lines.isEmpty else { return nil }

        // 1. Numbered options (1. / 2. / 3., 1) / 2), [1] / [2]), with or without `❯` cursor marker.
        if let block = parseNumberedBlock(from: lines) {
            let hasStrongSignal = block.hasCursorMarker
                || block.hasFooterHint
                || block.hasExplicitPromptLine
                || (block.question?.hasSuffix("?") == true)
            if hasStrongSignal {
                let activeIdx = block.selectedIndex ?? 0
                let options = block.options.enumerated().map { index, raw -> DetectedTerminalPrompt.Option in
                    let isCustom = looksLikeCustomReply(raw.title)
                    let action: DetectedTerminalPrompt.Action
                    if block.hasCursorMarker {
                        let delta = index - activeIdx
                        action = isCustom ? .focusReply(cursorDelta: delta) : .cursorDelta(delta)
                    } else if isCustom {
                        action = .focusReply(cursorDelta: nil)
                    } else {
                        action = .text("\(raw.number)\r")
                    }
                    return DetectedTerminalPrompt.Option(
                        id: "screen-num-\(raw.number)-\(raw.title.prefix(24))",
                        badge: "\(raw.number)",
                        title: raw.title,
                        detail: raw.detail,
                        isHighlighted: block.selectedIndex == index,
                        isCustomReply: isCustom,
                        action: action
                    )
                }
                return DetectedTerminalPrompt(
                    source: .screenMenu,
                    question: block.question,
                    options: options,
                    supportsEscapeCancel: block.hasCursorMarker || block.hasFooterHint
                )
            }
        }

        // 2. Unnumbered arrow-selected TUI menu (`❯ Option A` / `  Option B`) with a navigation hint footer.
        if let arrowMenu = parseArrowOnlyMenu(from: lines) {
            return arrowMenu
        }

        // 3. Classic `[Y/n]` / `[y/N]` / `(y/n)` / `(yes/no)` confirmation prompt on the active last line.
        if let confirmation = parseYesNoPrompt(from: lines) {
            return confirmation
        }

        return nil
    }

    private static func parseNumberedBlock(from lines: [String]) -> ParsedNumberedBlock? {
        // Walk backwards past footer hints, horizontal dividers, and an optional input prompt line.
        var scanEnd = lines.count - 1
        var footerCount = 0
        var hasFooterHint = false
        var hasExplicitPromptLine = false

        while scanEnd >= 0 && footerCount < 7 {
            let trimmed = lines[scanEnd].trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || isDecorativeRule(trimmed) {
                scanEnd -= 1
                continue
            }
            if isFooterHint(trimmed) {
                hasFooterHint = true
                footerCount += 1
                scanEnd -= 1
                continue
            }
            if isSelectionInputPrompt(trimmed) {
                hasExplicitPromptLine = true
                footerCount += 1
                scanEnd -= 1
                continue
            }
            break
        }

        guard scanEnd >= 1 else { return nil }

        // Find numbered lines near the tail (within 20 lines above scanEnd).
        let searchStart = max(0, scanEnd - 22)
        struct Match {
            let lineIndex: Int
            let number: Int
            let title: String
            let hasCursor: Bool
            let indent: Int
        }

        var matches: [Match] = []
        for idx in searchStart...scanEnd {
            if let m = matchNumberedOption(lines[idx]) {
                matches.append(Match(
                    lineIndex: idx,
                    number: m.number,
                    title: m.title,
                    hasCursor: m.hasCursor,
                    indent: m.indent
                ))
            }
        }

        guard matches.count >= 2 else { return nil }

        // Take the latest contiguous sequence 1, 2, ..., k ending near scanEnd.
        guard let lastMatch = matches.last, scanEnd - lastMatch.lineIndex <= 4 else { return nil }
        var chain: [Match] = [lastMatch]
        var expected = lastMatch.number - 1
        for candidate in matches.dropLast().reversed() {
            if candidate.number == expected {
                chain.append(candidate)
                expected -= 1
                if expected == 0 { break }
            } else if candidate.number < expected {
                break
            }
        }
        chain.reverse()

        guard chain.count >= 2, chain.first?.number == 1, chain.count <= 9 else { return nil }

        // Ensure lines between consecutive numbered items (and after the last item up to scanEnd)
        // are only blank, decorative rules, footer hints, or indented descriptions.
        var options: [RawNumberedOption] = []
        for (i, item) in chain.enumerated() {
            let nextStart = i + 1 < chain.count ? chain[i + 1].lineIndex : (scanEnd + 1)
            var detailParts: [String] = []
            if nextStart > item.lineIndex + 1 {
                for subIdx in (item.lineIndex + 1)..<nextStart {
                    let rawSub = lines[subIdx]
                    let subTrimmed = rawSub.trimmingCharacters(in: .whitespaces)
                    if subTrimmed.isEmpty || isDecorativeRule(subTrimmed) || isFooterHint(subTrimmed) || isSelectionInputPrompt(subTrimmed) {
                        continue
                    }
                    let subIndent = leadingSpaces(rawSub)
                    if subIndent > item.indent && detailParts.count < 2 {
                        detailParts.append(subTrimmed)
                    } else {
                        // Unexpected unindented text (e.g. prose or a shell prompt) broke or followed the option block.
                        return nil
                    }
                }
            }
            options.append(RawNumberedOption(
                number: item.number,
                title: item.title,
                detail: detailParts.isEmpty ? nil : detailParts.joined(separator: " "),
                hasCursor: item.hasCursor,
                lineIndex: item.lineIndex,
                indent: item.indent
            ))
        }

        let selectedIndex = options.firstIndex(where: \.hasCursor)
        let question = extractQuestionAbove(lineIndex: chain[0].lineIndex, in: lines)

        return ParsedNumberedBlock(
            question: question,
            options: options,
            selectedIndex: selectedIndex,
            hasCursorMarker: selectedIndex != nil,
            hasFooterHint: hasFooterHint,
            hasExplicitPromptLine: hasExplicitPromptLine
        )
    }

    private static func parseArrowOnlyMenu(from lines: [String]) -> DetectedTerminalPrompt? {
        var scanEnd = lines.count - 1
        var hasFooterHint = false
        var footerCount = 0
        while scanEnd >= 0 && footerCount < 6 {
            let trimmed = lines[scanEnd].trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || isDecorativeRule(trimmed) {
                scanEnd -= 1
                continue
            }
            if isFooterHint(trimmed) {
                hasFooterHint = true
                footerCount += 1
                scanEnd -= 1
                continue
            }
            break
        }
        guard hasFooterHint, scanEnd >= 1 else { return nil }

        let windowStart = max(0, scanEnd - 10)
        var cursorLineIndex: Int?
        for idx in stride(from: scanEnd, through: windowStart, by: -1) {
            if stripLeadingCursorMarker(lines[idx]) != nil {
                cursorLineIndex = idx
                break
            }
        }
        guard let cursorIdx = cursorLineIndex else { return nil }

        // Expand up and down around cursorIdx for contiguous short option lines.
        var startIdx = cursorIdx
        while startIdx > windowStart {
            let prev = lines[startIdx - 1].trimmingCharacters(in: .whitespaces)
            if prev.isEmpty || isDecorativeRule(prev) || prev.hasSuffix("?") || prev.hasSuffix(":") {
                break
            }
            if prev.count > 90 { break }
            startIdx -= 1
        }
        var endIdx = cursorIdx
        while endIdx < scanEnd {
            let next = lines[endIdx + 1].trimmingCharacters(in: .whitespaces)
            if next.isEmpty || isDecorativeRule(next) || isFooterHint(next) || next.count > 90 {
                break
            }
            endIdx += 1
        }

        let count = endIdx - startIdx + 1
        guard count >= 2 && count <= 8 else { return nil }

        let selectedOffset = cursorIdx - startIdx
        var options: [DetectedTerminalPrompt.Option] = []
        for idx in startIdx...endIdx {
            let raw = lines[idx]
            let title: String
            if let stripped = stripLeadingCursorMarker(raw) {
                title = stripped
            } else {
                title = raw.trimmingCharacters(in: .whitespaces)
            }
            guard !title.isEmpty else { return nil }
            let optionIndex = idx - startIdx
            let delta = optionIndex - selectedOffset
            let isCustom = looksLikeCustomReply(title)
            options.append(DetectedTerminalPrompt.Option(
                id: "screen-arrow-\(optionIndex)-\(title.prefix(24))",
                badge: nil,
                title: title,
                detail: nil,
                isHighlighted: optionIndex == selectedOffset,
                isCustomReply: isCustom,
                action: isCustom ? .focusReply(cursorDelta: delta) : .cursorDelta(delta)
            ))
        }

        let question = extractQuestionAbove(lineIndex: startIdx, in: lines)
        return DetectedTerminalPrompt(
            source: .screenMenu,
            question: question,
            options: options,
            supportsEscapeCancel: true
        )
    }

    private static func parseYesNoPrompt(from lines: [String]) -> DetectedTerminalPrompt? {
        guard let lastLine = lines.last?.trimmingCharacters(in: .whitespaces), !lastLine.isEmpty else {
            return nil
        }
        let patterns: [(suffix: String, defaultYes: Bool?, yesReply: String, noReply: String)] = [
            ("[Y/n]", true, "y\r", "n\r"),
            ("[y/N]", false, "y\r", "n\r"),
            ("[y/n]", nil, "y\r", "n\r"),
            ("(Y/n)", true, "y\r", "n\r"),
            ("(y/N)", false, "y\r", "n\r"),
            ("(y/n)", nil, "y\r", "n\r"),
            ("(yes/no)", nil, "yes\r", "no\r"),
            ("[yes/no]", nil, "yes\r", "no\r"),
            ("[Yes/No]", nil, "yes\r", "no\r"),
            ("(yes/no/[fingerprint])", nil, "yes\r", "no\r"),
        ]
        var cleaned = lastLine
        while let last = cleaned.last, last == ":" || last == " " || last == "?" {
            cleaned.removeLast()
        }
        guard let match = patterns.first(where: { cleaned.hasSuffix($0.suffix) }) else {
            return nil
        }
        let questionText = String(cleaned.dropLast(match.suffix.count)).trimmingCharacters(in: .whitespaces)
        return DetectedTerminalPrompt(
            source: .screenConfirmation,
            question: questionText.isEmpty ? lastLine : questionText,
            options: [
                DetectedTerminalPrompt.Option(
                    id: "confirm-yes",
                    badge: match.defaultYes == true ? "Y" : "y",
                    title: "Yes",
                    detail: match.defaultYes == true ? "Default" : nil,
                    isHighlighted: match.defaultYes == true,
                    isCustomReply: false,
                    action: .text(match.yesReply)
                ),
                DetectedTerminalPrompt.Option(
                    id: "confirm-no",
                    badge: match.defaultYes == false ? "N" : "n",
                    title: "No",
                    detail: match.defaultYes == false ? "Default" : nil,
                    isHighlighted: match.defaultYes == false,
                    isCustomReply: false,
                    action: .text(match.noReply)
                ),
            ],
            supportsEscapeCancel: false
        )
    }

    private static func extractQuestionAbove(lineIndex: Int, in lines: [String]) -> String? {
        guard lineIndex > 0 else { return nil }
        var idx = lineIndex - 1
        var skipped = 0
        while idx >= 0 && skipped < 4 {
            let trimmed = lines[idx].trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || isDecorativeRule(trimmed) {
                idx -= 1
                skipped += 1
                continue
            }
            if trimmed.count <= 140 {
                return trimmed
            }
            return String(trimmed.prefix(137)) + "…"
        }
        return nil
    }

    private static func matchNumberedOption(_ line: String) -> (number: Int, title: String, hasCursor: Bool, indent: Int)? {
        let indent = leadingSpaces(line)
        var rest = line.dropFirst(indent)
        guard !rest.isEmpty else { return nil }

        let cursorMarkers: Set<Character> = ["❯", "›", ">", "▸", "▶", "→", "●"]
        var hasCursor = false
        if let first = rest.first, cursorMarkers.contains(first) {
            let afterMarker = rest.dropFirst()
            if afterMarker.first == " " || afterMarker.first == "\t" {
                hasCursor = true
                rest = afterMarker.drop(while: { $0 == " " || $0 == "\t" })
            }
        }

        // Match `1. Title`, `1) Title`, or `[1] Title` for digits 1...9.
        let number: Int
        var remainder: Substring
        if rest.first == "[", let digitChar = rest.dropFirst().first,
           let value = digitChar.wholeNumberValue, (1...9).contains(value),
           rest.dropFirst(2).first == "]" {
            number = value
            remainder = rest.dropFirst(3)
        } else if let digitChar = rest.first,
                  let value = digitChar.wholeNumberValue, (1...9).contains(value),
                  let sep = rest.dropFirst().first, (sep == "." || sep == ")") {
            number = value
            remainder = rest.dropFirst(2)
        } else {
            return nil
        }

        guard remainder.first == " " || remainder.first == "\t" else { return nil }
        let title = remainder.trimmingCharacters(in: .whitespaces)
        guard !title.isEmpty, title.count <= 160 else { return nil }
        return (number: number, title: title, hasCursor: hasCursor, indent: indent)
    }

    private static func stripLeadingCursorMarker(_ line: String) -> String? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        let markers: Set<Character> = ["❯", "›", "▸", "▶", "●"]
        guard let first = trimmed.first, markers.contains(first) else { return nil }
        let after = trimmed.dropFirst()
        guard after.first == " " || after.first == "\t" else { return nil }
        let body = after.trimmingCharacters(in: .whitespaces)
        return body.isEmpty ? nil : body
    }

    private static func leadingSpaces(_ line: String) -> Int {
        line.prefix(while: { $0 == " " || $0 == "\t" }).count
    }

    private static func isDecorativeRule(_ trimmed: String) -> Bool {
        guard !trimmed.isEmpty else { return false }
        let ruleChars: Set<Character> = ["─", "━", "═", "╌", "╍", "┄", "┅", "╭", "╮", "╰", "╯", "┌", "┐", "└", "┘", "├", "┤", "┬", "┴", "┼", "-", "=", "·", " "]
        return trimmed.allSatisfy { ruleChars.contains($0) }
    }

    private static func isFooterHint(_ trimmed: String) -> Bool {
        let lower = trimmed.lowercased()
        let signals = [
            "esc to cancel", "escape to cancel", "enter to select", "enter to confirm",
            "press enter", "to navigate", "↑/↓", "tab to amend", "tab to switch",
            "space to select", "space to toggle", "ctrl+c to cancel", "? for shortcuts",
            "shift+tab", "accept edits", "bypass permissions"
        ]
        return signals.contains { lower.contains($0) }
    }

    private static func isSelectionInputPrompt(_ trimmed: String) -> Bool {
        let lower = trimmed.lowercased()
        if lower == ">" || lower == "?" || lower == "❯" { return true }
        let cues = ["enter choice", "select option", "choose", "your choice", "enter number", "pick one", "option ["]
        return cues.contains { lower.contains($0) }
    }

    private static func looksLikeCustomReply(_ label: String) -> Bool {
        let lower = label.lowercased()
        return lower.hasPrefix("type something")
            || lower.hasPrefix("other")
            || lower.contains("tell claude what to do")
            || lower.contains("tell codex what to do")
            || lower.contains("custom response")
            || lower.contains("something else")
    }
}

/// Cleans desktop TUI padding and outer box frames for mobile Reader mode without losing code or diff indentation.
nonisolated enum TerminalReaderFormatter {
    static func formatLines(from text: String) -> [String] {
        let recent = GlobalChatTerminal.recent(text)
        let rawLines = recent.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var output: [String] = []
        output.reserveCapacity(rawLines.count)
        var consecutiveBlanks = 0

        for line in rawLines {
            let trimmedRight = line.replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression)
            let stripped = stripTUIFrame(trimmedRight)
            if stripped == nil {
                continue
            }
            let value = stripped!
            if value.trimmingCharacters(in: .whitespaces).isEmpty {
                consecutiveBlanks += 1
                if consecutiveBlanks <= 1 && !output.isEmpty {
                    output.append("")
                }
            } else {
                consecutiveBlanks = 0
                output.append(value)
            }
        }
        while output.last == "" { output.removeLast() }
        return output
    }

    /// Removes outer TUI box borders (`│ text │`) and pure box-cap rows (`╭────╮`, `╰────╯`),
    /// returning `nil` for empty structural box-cap lines that add clutter on small screens.
    static func stripTUIFrame(_ line: String) -> String? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return "" }
        let boxCaps: Set<Character> = ["╭", "╮", "╰", "╯", "┌", "┐", "└", "┘", "├", "┤", "─", "━", "═", " "]
        if trimmed.count >= 4 && trimmed.allSatisfy({ boxCaps.contains($0) }) {
            // Keep a single subtle divider for horizontal separators, drop pure top/bottom corners.
            let isCornerCap = trimmed.contains("╭") || trimmed.contains("╰") || trimmed.contains("┌") || trimmed.contains("└")
            return isCornerCap ? nil : "────────"
        }
        let vertical: Set<Character> = ["│", "┃", "║"]
        if trimmed.count >= 2, let first = trimmed.first, let last = trimmed.last,
           vertical.contains(first), vertical.contains(last) {
            let inner = String(trimmed.dropFirst().dropLast())
            return inner.trimmingCharacters(in: .whitespaces).isEmpty ? "" : inner.trimmingCharacters(in: .whitespaces)
        }
        return line
    }
}
