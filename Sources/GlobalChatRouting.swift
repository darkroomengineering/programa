import Foundation

/// Deterministic leading `@workspace` / `@workspace/seat` parser for direct Ultron routing without an LLM turn.
nonisolated enum GlobalChatMentionParser {
    struct Target: Hashable, Sendable {
        let workspaceID: UUID
        let surfaceID: UUID
        let workspaceTitle: String
        let surfaceTitle: String
        let seatName: String?

        var forwardTarget: GlobalChatForward.Target {
            GlobalChatForward.Target(workspaceID: workspaceID, surfaceID: surfaceID)
        }

        var displayLabel: String {
            "\(workspaceTitle) › \(seatName ?? surfaceTitle)"
        }
    }

    enum ParseResult: Equatable, Sendable {
        case none
        case resolved(target: Target, body: String)
        case ambiguous(token: String, candidates: [String])
        case notFound(token: String)
    }

    private struct ExtractedMention {
        let rawToken: String
        let workspaceToken: String
        let surfaceToken: String?
        let body: String
        let invalid: Bool
    }

    static func parse(_ text: String, catalog: [GlobalChatWorkspace]) -> ParseResult {
        guard let extracted = extractLeadingMention(from: text) else { return .none }
        if extracted.invalid || extracted.workspaceToken.isEmpty {
            return .notFound(token: extracted.rawToken)
        }
        return resolve(
            workspaceToken: extracted.workspaceToken,
            surfaceToken: extracted.surfaceToken,
            rawToken: extracted.rawToken,
            body: extracted.body,
            catalog: catalog
        )
    }

    /// Removes a leading `@mention` or `/reroute <target>` prefix so `/reroute` can reuse the prior message body.
    static func stripLeadingRoutingPrefix(from text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let afterReroute = stripRerouteCommand(from: trimmed) {
            if afterReroute.isEmpty { return "" }
            let mentionInput = afterReroute.hasPrefix("@") ? afterReroute : "@\(afterReroute)"
            if let extracted = extractLeadingMention(from: mentionInput) {
                return extracted.body
            }
            return ""
        }
        if let extracted = extractLeadingMention(from: trimmed) {
            return extracted.body
        }
        return trimmed
    }

    static func slugify(_ raw: String) -> String {
        raw.lowercased()
            .split(whereSeparator: { !($0.isLetter || $0.isNumber) })
            .joined(separator: "-")
    }

    static func stripRerouteCommand(from trimmed: String) -> String? {
        let lower = trimmed.lowercased()
        guard lower.hasPrefix("/reroute") else { return nil }
        let after = trimmed.dropFirst("/reroute".count)
        if after.isEmpty { return "" }
        guard let first = after.first, first.isWhitespace else { return nil }
        return after.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func extractLeadingMention(from text: String) -> ExtractedMention? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("@") else { return nil }
        let afterAt = trimmed.dropFirst()
        guard let first = afterAt.first, !first.isWhitespace else { return nil }

        var index = afterAt.startIndex
        let workspaceToken: String
        let wasQuoted: Bool

        if first == "\"" {
            wasQuoted = true
            index = afterAt.index(after: index)
            guard let closingQuote = afterAt[index...].firstIndex(of: "\"") else {
                let raw = String(afterAt.prefix(while: { !$0.isWhitespace }))
                return ExtractedMention(rawToken: raw, workspaceToken: "", surfaceToken: nil, body: "", invalid: true)
            }
            workspaceToken = String(afterAt[index..<closingQuote]).trimmingCharacters(in: .whitespacesAndNewlines)
            index = afterAt.index(after: closingQuote)
        } else {
            wasQuoted = false
            let end = afterAt.firstIndex(where: { $0.isWhitespace || $0 == "/" }) ?? afterAt.endIndex
            workspaceToken = stripTrailingDelimiter(String(afterAt[index..<end]))
            index = end
        }

        var surfaceToken: String?
        if index < afterAt.endIndex, afterAt[index] == "/" {
            index = afterAt.index(after: index)
            guard index < afterAt.endIndex, !afterAt[index].isWhitespace else {
                let raw = String(afterAt[..<index])
                return ExtractedMention(rawToken: raw, workspaceToken: workspaceToken, surfaceToken: "", body: "", invalid: true)
            }
            if afterAt[index] == "\"" {
                index = afterAt.index(after: index)
                guard let closingQuote = afterAt[index...].firstIndex(of: "\"") else {
                    let raw = String(afterAt.prefix(while: { !$0.isWhitespace }))
                    return ExtractedMention(rawToken: raw, workspaceToken: workspaceToken, surfaceToken: nil, body: "", invalid: true)
                }
                surfaceToken = String(afterAt[index..<closingQuote]).trimmingCharacters(in: .whitespacesAndNewlines)
                index = afterAt.index(after: closingQuote)
            } else {
                let end = afterAt[index...].firstIndex(where: \.isWhitespace) ?? afterAt.endIndex
                surfaceToken = stripTrailingDelimiter(String(afterAt[index..<end]))
                index = end
            }
        }

        // Allow optional punctuation like `@payments: fix tests` or `@"My App", fix tests`.
        if index < afterAt.endIndex, ":;,".contains(afterAt[index]) {
            let next = afterAt.index(after: index)
            if next == afterAt.endIndex || afterAt[next].isWhitespace {
                index = next
            }
        }

        if index < afterAt.endIndex, !afterAt[index].isWhitespace {
            // Trailing non-whitespace right after a quoted mention (e.g. `@"foo"bar`).
            if wasQuoted {
                let end = afterAt[index...].firstIndex(where: \.isWhitespace) ?? afterAt.endIndex
                let raw = String(afterAt[..<end])
                return ExtractedMention(rawToken: raw, workspaceToken: "", surfaceToken: nil, body: "", invalid: true)
            }
        }

        let rawToken = surfaceToken.map { "\(workspaceToken)/\($0)" } ?? workspaceToken
        let body = String(afterAt[index...]).trimmingCharacters(in: .whitespacesAndNewlines)
        return ExtractedMention(
            rawToken: rawToken,
            workspaceToken: workspaceToken,
            surfaceToken: surfaceToken,
            body: body,
            invalid: surfaceToken?.isEmpty == true
        )
    }

    private static func stripTrailingDelimiter(_ token: String) -> String {
        var result = Substring(token)
        while let last = result.last, ":;,".contains(last) {
            result = result.dropLast()
        }
        return String(result)
    }

    private static func resolve(
        workspaceToken: String,
        surfaceToken: String?,
        rawToken: String,
        body: String,
        catalog: [GlobalChatWorkspace]
    ) -> ParseResult {
        let trimmedToken = workspaceToken.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowerToken = trimmedToken.lowercased()
        let slugToken = slugify(trimmedToken)

        let exactWorkspaces = catalog.filter {
            $0.title.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare(trimmedToken) == .orderedSame
        }
        if !exactWorkspaces.isEmpty {
            return resolveWorkspaceMatches(
                exactWorkspaces,
                workspaceToken: trimmedToken,
                surfaceToken: surfaceToken,
                rawToken: rawToken,
                body: body
            )
        }

        let slugWorkspaces = slugToken.isEmpty ? [] : catalog.filter { slugify($0.title) == slugToken }
        if !slugWorkspaces.isEmpty {
            return resolveWorkspaceMatches(
                slugWorkspaces,
                workspaceToken: trimmedToken,
                surfaceToken: surfaceToken,
                rawToken: rawToken,
                body: body
            )
        }

        if surfaceToken == nil {
            let exactSeats = matchingSeats(in: catalog) { seatName in
                seatName.caseInsensitiveCompare(trimmedToken) == .orderedSame
                    || (!slugToken.isEmpty && slugify(seatName) == slugToken)
            }
            if exactSeats.count == 1 {
                return .resolved(target: exactSeats[0], body: body)
            }
            if exactSeats.count > 1 {
                return .ambiguous(token: rawToken, candidates: exactSeats.map(candidateLabel))
            }
        }

        let canPrefix = lowerToken.count >= 2 || slugToken.count >= 2
        if canPrefix {
            let prefixWorkspaces = catalog.filter { workspace in
                let titleLower = workspace.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let titleSlug = slugify(workspace.title)
                return (lowerToken.count >= 2 && titleLower.hasPrefix(lowerToken))
                    || (slugToken.count >= 2 && titleSlug.hasPrefix(slugToken))
            }

            if surfaceToken != nil {
                if !prefixWorkspaces.isEmpty {
                    return resolveWorkspaceMatches(
                        prefixWorkspaces,
                        workspaceToken: trimmedToken,
                        surfaceToken: surfaceToken,
                        rawToken: rawToken,
                        body: body
                    )
                }
                return .notFound(token: rawToken)
            }

            let prefixSeats = matchingSeats(in: catalog) { seatName in
                let seatLower = seatName.lowercased()
                let seatSlug = slugify(seatName)
                return (lowerToken.count >= 2 && seatLower.hasPrefix(lowerToken))
                    || (slugToken.count >= 2 && seatSlug.hasPrefix(slugToken))
            }

            if prefixWorkspaces.count == 1 && prefixSeats.isEmpty {
                return resolveSurface(
                    in: prefixWorkspaces[0],
                    workspaceToken: trimmedToken,
                    surfaceToken: nil,
                    rawToken: rawToken,
                    body: body
                )
            }
            if prefixWorkspaces.isEmpty && prefixSeats.count == 1 {
                return .resolved(target: prefixSeats[0], body: body)
            }
            if !prefixWorkspaces.isEmpty || !prefixSeats.isEmpty {
                // If workspace prefix and seat prefix both resolve to the exact same single target, accept it.
                if prefixWorkspaces.count == 1,
                   case let .resolved(workspaceTarget, _) = resolveSurface(
                       in: prefixWorkspaces[0],
                       workspaceToken: trimmedToken,
                       surfaceToken: nil,
                       rawToken: rawToken,
                       body: body
                   ),
                   prefixSeats.allSatisfy({ $0 == workspaceTarget }) {
                    return .resolved(target: workspaceTarget, body: body)
                }
                var candidates: [String] = []
                for workspace in prefixWorkspaces {
                    if !candidates.contains(workspace.title) { candidates.append(workspace.title) }
                }
                for seat in prefixSeats {
                    let label = candidateLabel(seat)
                    if !candidates.contains(label) { candidates.append(label) }
                }
                return .ambiguous(token: rawToken, candidates: candidates)
            }
        }

        return .notFound(token: rawToken)
    }

    private static func resolveWorkspaceMatches(
        _ matches: [GlobalChatWorkspace],
        workspaceToken: String,
        surfaceToken: String?,
        rawToken: String,
        body: String
    ) -> ParseResult {
        if matches.count > 1 {
            return .ambiguous(token: rawToken, candidates: matches.map(\.title))
        }
        return resolveSurface(
            in: matches[0],
            workspaceToken: workspaceToken,
            surfaceToken: surfaceToken,
            rawToken: rawToken,
            body: body
        )
    }

    private static func resolveSurface(
        in workspace: GlobalChatWorkspace,
        workspaceToken: String,
        surfaceToken: String?,
        rawToken: String,
        body: String
    ) -> ParseResult {
        let agents = workspace.surfaces.filter { $0.provider != nil }

        if let surfaceToken {
            let trimmed = surfaceToken.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return .notFound(token: rawToken) }
            let pool = agents.isEmpty ? workspace.surfaces : agents
            let matched = matchSurfaces(trimmed, in: pool)
            if matched.count == 1 {
                return .resolved(target: makeTarget(workspace: workspace, surface: matched[0]), body: body)
            }
            if matched.count > 1 {
                return .ambiguous(token: rawToken, candidates: matched.map { surfaceCandidateLabel(workspace: workspace, surface: $0) })
            }
            return .notFound(token: rawToken)
        }

        if agents.count == 1 {
            return .resolved(target: makeTarget(workspace: workspace, surface: agents[0]), body: body)
        }
        if agents.count > 1 {
            let exactNamed = matchSurfaces(workspaceToken, in: agents, allowPrefix: false)
            if exactNamed.count == 1 {
                return .resolved(target: makeTarget(workspace: workspace, surface: exactNamed[0]), body: body)
            }
            return .ambiguous(token: rawToken, candidates: agents.map { surfaceCandidateLabel(workspace: workspace, surface: $0) })
        }

        if workspace.surfaces.count == 1 {
            return .resolved(target: makeTarget(workspace: workspace, surface: workspace.surfaces[0]), body: body)
        }
        if workspace.surfaces.count > 1 {
            return .ambiguous(token: rawToken, candidates: workspace.surfaces.map { surfaceCandidateLabel(workspace: workspace, surface: $0) })
        }
        return .notFound(token: rawToken)
    }

    private static func matchSurfaces(
        _ token: String,
        in surfaces: [GlobalChatSurface],
        allowPrefix: Bool = true
    ) -> [GlobalChatSurface] {
        let lower = token.lowercased()
        let slug = slugify(token)

        let exact = surfaces.filter { surface in
            if let seat = surface.seatName?.trimmingCharacters(in: .whitespacesAndNewlines),
               seat.caseInsensitiveCompare(token) == .orderedSame {
                return true
            }
            if surface.title.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare(token) == .orderedSame {
                return true
            }
            if let provider = surface.provider?.rawValue, provider.caseInsensitiveCompare(token) == .orderedSame {
                return true
            }
            return false
        }
        if !exact.isEmpty { return exact }

        if !slug.isEmpty {
            let slugMatches = surfaces.filter { surface in
                if let seat = surface.seatName, slugify(seat) == slug { return true }
                return slugify(surface.title) == slug
            }
            if !slugMatches.isEmpty { return slugMatches }
        }

        guard allowPrefix, lower.count >= 2 || slug.count >= 2 else { return [] }
        return surfaces.filter { surface in
            let fields = [surface.seatName, surface.title, surface.provider?.rawValue].compactMap {
                $0?.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            return fields.contains { field in
                (lower.count >= 2 && field.lowercased().hasPrefix(lower))
                    || (slug.count >= 2 && slugify(field).hasPrefix(slug))
            }
        }
    }

    private static func matchingSeats(
        in catalog: [GlobalChatWorkspace],
        where predicate: (String) -> Bool
    ) -> [Target] {
        var agentMatches: [Target] = []
        var fallbackMatches: [Target] = []
        for workspace in catalog {
            for surface in workspace.surfaces {
                guard let seat = surface.seatName?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !seat.isEmpty,
                      predicate(seat) else { continue }
                let target = makeTarget(workspace: workspace, surface: surface)
                if surface.provider != nil {
                    agentMatches.append(target)
                } else {
                    fallbackMatches.append(target)
                }
            }
        }
        return agentMatches.isEmpty ? fallbackMatches : agentMatches
    }

    private static func makeTarget(workspace: GlobalChatWorkspace, surface: GlobalChatSurface) -> Target {
        Target(
            workspaceID: workspace.id,
            surfaceID: surface.id,
            workspaceTitle: workspace.title,
            surfaceTitle: surface.title,
            seatName: surface.seatName
        )
    }

    private static func candidateLabel(_ target: Target) -> String {
        "\(target.workspaceTitle)/\(target.seatName ?? target.surfaceTitle)"
    }

    private static func surfaceCandidateLabel(workspace: GlobalChatWorkspace, surface: GlobalChatSurface) -> String {
        "\(workspace.title)/\(surface.seatName ?? surface.title)"
    }
}

/// Parses `/reroute @<target> [optional replacement message]` and `/reroute <target> [optional replacement message]`.
nonisolated enum GlobalChatRerouteParser {
    typealias Target = GlobalChatMentionParser.Target

    enum ParseResult: Equatable, Sendable {
        case none
        case resolved(target: Target, body: String, previousWorkspaceID: UUID?)
        case error(message: String)
    }

    static func parse(
        _ text: String,
        catalog: [GlobalChatWorkspace],
        history: [GlobalChatMessage]
    ) -> ParseResult {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let afterCommand = GlobalChatMentionParser.stripRerouteCommand(from: trimmed) else {
            return .none
        }
        guard !afterCommand.isEmpty else {
            return .error(message: String(
                localized: "global.routing.rerouteUsage",
                defaultValue: "Specify a target workspace, for example: /reroute @workspace"
            ))
        }

        let mentionInput = afterCommand.hasPrefix("@") ? afterCommand : "@\(afterCommand)"
        switch GlobalChatMentionParser.parse(mentionInput, catalog: catalog) {
        case .none:
            return .error(message: String(
                localized: "global.routing.rerouteUsage",
                defaultValue: "Specify a target workspace, for example: /reroute @workspace"
            ))
        case let .ambiguous(token, candidates):
            let list = candidates.joined(separator: ", ")
            return .error(message: String(
                localized: "global.routing.mentionAmbiguous",
                defaultValue: "“@\(token)” matches multiple targets: \(list). Be more specific."
            ))
        case let .notFound(token):
            return .error(message: GlobalChatRoutingClassifier.notFoundMessage(token: token, catalog: catalog))
        case let .resolved(target, explicitBody):
            let prior = previousUserBody(in: history)
            let body = explicitBody.isEmpty ? (prior?.body ?? "") : explicitBody
            guard !body.isEmpty else {
                return .error(message: String(
                    localized: "global.routing.rerouteNoPrevious",
                    defaultValue: "There is no earlier message to reroute. Include a message after the workspace name, for example: /reroute @workspace fix tests"
                ))
            }
            return .resolved(target: target, body: body, previousWorkspaceID: prior?.workspaceID)
        }
    }

    private static func previousUserBody(in history: [GlobalChatMessage]) -> (body: String, workspaceID: UUID?)? {
        for message in history.reversed() where message.role == .user && message.hasAttachedOutput != true {
            let stripped = GlobalChatMentionParser.stripLeadingRoutingPrefix(from: message.text)
            if !stripped.isEmpty {
                return (stripped, message.workspaceID)
            }
        }
        return nil
    }
}

/// Fast zero-LLM local router that classifies status queries, `/reroute`, explicit `@workspace` mentions, and normal chat.
nonisolated enum GlobalChatRoutingClassifier {
    typealias Target = GlobalChatMentionParser.Target

    enum RouteDecision: Equatable, Sendable {
        case digestQuery
        case reroute(target: Target, body: String, previousWorkspaceID: UUID?)
        case rerouteError(message: String)
        case directMention(target: Target, body: String)
        case mentionError(message: String)
        case llmTurn(hintedTarget: Target?)
    }

    private static let digestQueries: Set<String> = [
        "/digest",
        "/status",
        "digest",
        "status",
        "live digest",
        "summary",
        "overview",
        "what needs me",
        "what needs my attention",
        "who needs me",
        "anything need me",
        "anything waiting",
        "what's running",
        "whats running",
        "what is running",
        "what's active",
        "whats active",
        "what is active",
        "what's going on",
        "whats going on",
        "what is going on",
    ]

    static func classify(
        text: String,
        selectedWorkspace: UUID?,
        catalog: [GlobalChatWorkspace],
        history: [GlobalChatMessage]
    ) -> RouteDecision {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if isDigestQuery(trimmed) {
            return .digestQuery
        }

        switch GlobalChatRerouteParser.parse(trimmed, catalog: catalog, history: history) {
        case .none:
            break
        case let .resolved(target, body, previousWorkspaceID):
            return .reroute(target: target, body: body, previousWorkspaceID: previousWorkspaceID)
        case let .error(message):
            return .rerouteError(message: message)
        }

        switch GlobalChatMentionParser.parse(trimmed, catalog: catalog) {
        case .none:
            break
        case let .resolved(target, body):
            guard !body.isEmpty else {
                return .mentionError(message: String(
                    localized: "global.routing.mentionEmptyBody",
                    defaultValue: "Add a message after @\(target.workspaceTitle) to send to that workspace."
                ))
            }
            return .directMention(target: target, body: body)
        case let .ambiguous(token, candidates):
            let list = candidates.joined(separator: ", ")
            return .mentionError(message: String(
                localized: "global.routing.mentionAmbiguous",
                defaultValue: "“@\(token)” matches multiple targets: \(list). Be more specific."
            ))
        case let .notFound(token):
            return .mentionError(message: notFoundMessage(token: token, catalog: catalog))
        }

        let hinted = resolveHintedTarget(text: trimmed, selectedWorkspace: selectedWorkspace, catalog: catalog)
        return .llmTurn(hintedTarget: hinted)
    }

    static func notFoundMessage(token: String, catalog: [GlobalChatWorkspace]) -> String {
        let names = catalog.map(\.title).filter { !$0.isEmpty }
        if names.isEmpty {
            return String(
                localized: "global.routing.mentionNotFound",
                defaultValue: "I couldn’t find a workspace or seat matching “@\(token)”."
            )
        }
        let available = names.prefix(8).joined(separator: ", ")
        return String(
            localized: "global.routing.mentionNotFoundWithList",
            defaultValue: "I couldn’t find a workspace or seat matching “@\(token)”. Available workspaces: \(available)."
        )
    }

    private static func isDigestQuery(_ trimmed: String) -> Bool {
        let normalized = trimmed
            .replacingOccurrences(of: "’", with: "'")
            .lowercased()
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: "?!."))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return digestQueries.contains(normalized)
    }

    private static func resolveHintedTarget(
        text: String,
        selectedWorkspace: UUID?,
        catalog: [GlobalChatWorkspace]
    ) -> Target? {
        guard let pinned = GlobalChatForward.pinnedTarget(
            ownerText: text,
            selectedWorkspace: selectedWorkspace,
            catalog: catalog
        ) else { return nil }
        guard let workspace = catalog.first(where: { $0.id == pinned.workspaceID }),
              let surface = workspace.surfaces.first(where: { $0.id == pinned.surfaceID }) else { return nil }
        return Target(
            workspaceID: workspace.id,
            surfaceID: surface.id,
            workspaceTitle: workspace.title,
            surfaceTitle: surface.title,
            seatName: surface.seatName
        )
    }
}
