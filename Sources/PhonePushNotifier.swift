import Foundation

/// Which alerts may go to the phone now. A prompt alerts once, a terminal alerts at most once per interval for each
/// kind of event, and the whole Mac stays under a cap, so repeated hook reports cannot flood the phone.
nonisolated struct PhonePushLimiter: Sendable {
    enum Kind: String, Sendable { case prompt, completed }

    static let promptInterval: TimeInterval = 20
    static let completedInterval: TimeInterval = 60
    static let windowLimit = 8
    static let window: TimeInterval = 60

    private var lastSent: [String: Date] = [:]
    private var recent: [Date] = []
    private var promptIDs: [UUID] = []

    mutating func admit(kind: Kind, workspaceID: UUID, surfaceID: UUID, promptID: UUID?, now: Date) -> Bool {
        if let promptID, promptIDs.contains(promptID) { return false }
        let key = "\(kind.rawValue)/\(workspaceID.uuidString)/\(surfaceID.uuidString)"
        let interval = kind == .prompt ? Self.promptInterval : Self.completedInterval
        if let last = lastSent[key], now.timeIntervalSince(last) < interval { return false }
        recent.removeAll { now.timeIntervalSince($0) >= Self.window }
        guard recent.count < Self.windowLimit else { return false }
        recent.append(now)
        lastSent[key] = now
        if lastSent.count > 256 { lastSent = lastSent.filter { now.timeIntervalSince($0.value) < Self.completedInterval } }
        if let promptID {
            promptIDs.append(promptID)
            if promptIDs.count > 64 { promptIDs.removeFirst(promptIDs.count - 64) }
        }
        return true
    }

    /// The prompts of `prompts` that may alert now, which go out as one alert and so use one slot of the Mac-wide cap.
    mutating func admit(prompts: [(workspaceID: UUID, surfaceID: UUID, promptID: UUID)], now: Date) -> [UUID] {
        recent.removeAll { now.timeIntervalSince($0) >= Self.window }
        guard recent.count < Self.windowLimit else { return [] }
        let passed = prompts.filter { item in
            if promptIDs.contains(item.promptID) { return false }
            guard let last = lastSent["prompt/\(item.workspaceID.uuidString)/\(item.surfaceID.uuidString)"] else { return true }
            return now.timeIntervalSince(last) >= Self.promptInterval
        }
        guard !passed.isEmpty else { return [] }
        recent.append(now)
        for item in passed {
            lastSent["prompt/\(item.workspaceID.uuidString)/\(item.surfaceID.uuidString)"] = now
            promptIDs.append(item.promptID)
        }
        if promptIDs.count > 64 { promptIDs.removeFirst(promptIDs.count - 64) }
        if lastSent.count > 256 { lastSent = lastSent.filter { now.timeIntervalSince($0.value) < Self.completedInterval } }
        return passed.map(\.promptID)
    }
}

/// What a phone alert says. Agent text can hold paths, URLs and keys, so only a short, scrubbed summary leaves the Mac.
nonisolated enum PhonePushText {
    static let summaryLimit = 120

    /// `text` as one line without path-like, URL-like or token-like words, cut to `limit` characters.
    static func summary(_ text: String, limit: Int = summaryLimit) -> String {
        var words: [String] = []
        for word in text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }) {
            let shown = isSensitive(word) ? "…" : String(word)
            if shown == "…", words.last == "…" { continue }
            words.append(shown)
        }
        let line = words.joined(separator: " ")
        guard line.count > limit else { return line }
        return String(line.prefix(limit - 1)).trimmingCharacters(in: .whitespaces) + "…"
    }

    private static func isSensitive(_ word: Substring) -> Bool {
        if word.contains("://") || word.hasPrefix("~") || word.hasPrefix("/") || word.hasPrefix(".") && word.contains("/") {
            return true
        }
        if word.filter({ $0 == "/" }).count >= 2 { return true }
        if word.count >= 24, word.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "-_+=.".contains($0)) }) { return true }
        return false
    }

    static func title(workspace: String, agent: String?) -> String {
        let name = summary(workspace, limit: 60)
        let base = name.isEmpty ? String(localized: "phonePush.title.fallback", defaultValue: "Programa") : name
        guard let agent else { return base }
        return "\(base) · \(agent)"
    }

    static func body(for prompt: GlobalChatPrompt) -> String {
        switch prompt.kind {
        case .question:
            let question = summary(prompt.text)
            return question.isEmpty
                ? String(localized: "phonePush.body.question", defaultValue: "Has a question for you.")
                : question
        case .permission:
            if let tool = prompt.request?.tool, !tool.isEmpty, tool.count <= 32,
               tool.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "_-".contains($0)) }) {
                return String(localized: "phonePush.body.permissionTool", defaultValue: "Asks permission to use \(tool).")
            }
            return String(localized: "phonePush.body.permission", defaultValue: "Asks for your approval.")
        }
    }

    static func waitingBody(count: Int) -> String {
        String(localized: "phonePush.body.waiting", defaultValue: "\(count) agents are waiting for you.")
    }

    static var completedBody: String {
        String(localized: "phonePush.body.completed", defaultValue: "Finished and is ready for you.")
    }
}

/// Sends the paired phone the APNs alerts `GlobalChatOutbox` admits, unless the phone is already looking at the app. With no push key configured it does nothing and says so once.
@MainActor
final class PhonePushNotifier {
    static let shared = PhonePushNotifier()

    static let keyPathKey = "phonePush.keyPath"
    static let keyIDKey = "phonePush.keyID"
    static let teamIDKey = "phonePush.teamID"

    private var host: MobileChatHost?
    /// Bind queued alerts to the enrollment that was allowing workspace viewing when the event occurred.
    var sharingPairingID: @MainActor () -> String? = { nil }
    private let client = APNsClient()
    private var loggedMissingKey = false
    private var lastFailure: String?

    private init() {}

    func attach(_ host: MobileChatHost) {
        self.host = host
    }

    func detach(_ host: MobileChatHost) {
        if self.host === host { self.host = nil }
    }

    static func credentials(defaults: UserDefaults = .standard) -> APNsCredentials? {
        func value(_ key: String) -> String? {
            let text = defaults.string(forKey: key)?.trimmingCharacters(in: .whitespacesAndNewlines)
            return text?.isEmpty == false ? text : nil
        }
        guard let path = value(keyPathKey), let keyID = value(keyIDKey), let teamID = value(teamIDKey) else { return nil }
        return APNsCredentials(keyPath: path, keyID: keyID, teamID: teamID)
    }

    /// Sends the alert `admit` returns, once the phone is paired, not looking at the app, and the owner allows viewing
    /// workspaces. `admit` runs last, so an alert the phone never needed does not use up the limits.
    func deliver(admit: @escaping @MainActor () -> APNsAlert?) {
        guard let host, let pairingID = sharingPairingID() else { return }
        guard let credentials = Self.credentials() else {
            if !loggedMissingKey {
                loggedMissingKey = true
                NSLog("[PhonePush] no push key configured (phonePush.keyPath, keyID, teamID); iPhone alerts are off")
            }
            return
        }
        Task { [weak self] in
            guard let target = await host.pushTarget(for: pairingID) else { return }
            let foreground = await host.phoneIsForeground
            guard !foreground else { return }
            guard let self, self.host === host, self.sharingPairingID() == pairingID, let alert = admit() else { return }
            let outcome = await self.client.send(alert, to: target.token, sandbox: target.sandbox, credentials: credentials)
            switch outcome {
            case .sent:
                self.lastFailure = nil
            case .tokenRejected:
                await host.dropPushToken(target.token, for: pairingID)
                NSLog("[PhonePush] APNs rejected the phone's token; waiting for it to register again")
            case let .failed(detail):
                if self.lastFailure != detail {
                    self.lastFailure = detail
                    NSLog("[PhonePush] APNs send failed: %@", detail)
                }
            }
        }
    }
}
