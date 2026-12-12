// Agent logos on terminal tabs. A terminal whose panel has agent presence shows that agent's
// logo instead of the terminal symbol; the logo goes away when the presence clears. An agent
// with a bundled logo (asset catalog `Assets.xcassets/AgentIcons`) shows it; any other agent
// shows the icon of the macOS app it runs from when that can be found, else the terminal
// symbol. Both tab renderers (the SwiftUI bar in Bonsplit and the AppKit glass bar in
// WindowPaneChromePortal) read `Tab.agentIcon`.

import Bonsplit
import Darwin
import Foundation

enum TerminalTabAgentIconResolver {
    /// Detected agent identifier -> asset name. Identifiers are the screen-manifest ids
    /// (`Resources/AgentDetection/*.json`), the hook provider names, and the short names an agent
    /// goes by in its own CLI. Aider, Factory Droid, Letta and Pi have no published mark, so they
    /// use monogram assets drawn for Programa (`Assets.xcassets/AgentIcons/ATTRIBUTIONS.md`).
    private static let assetNamesByIdentifier: [String: String] = [
        "claude-code": "AgentIconClaudeCode",
        "claude": "AgentIconClaudeCode",
        "codex": "AgentIconCodex",
        "copilot-cli": "AgentIconCopilot",
        "copilot": "AgentIconCopilot",
        "github-copilot": "AgentIconCopilot",
        "cursor-agent": "AgentIconCursor",
        "cursor": "AgentIconCursor",
        "gemini-cli": "AgentIconGeminiCLI",
        "gemini": "AgentIconGeminiCLI",
        "opencode": "AgentIconOpenCode",
        "antigravity": "AgentIconAntigravity",
        "agy": "AgentIconAntigravity",
        "aider": "AgentIconAider",
        "amp": "AgentIconAmp",
        "cline": "AgentIconCline",
        "droid": "AgentIconDroid",
        "factory-droid": "AgentIconDroid",
        "goose": "AgentIconGoose",
        "grok": "AgentIconGrok",
        "grok-build": "AgentIconGrok",
        "kiro": "AgentIconKiro",
        "kiro-cli": "AgentIconKiro",
        "letta": "AgentIconLetta",
        "letta-code": "AgentIconLetta",
        "pi": "AgentIconPi",
        "qwen-code": "AgentIconQwen",
        "qwen": "AgentIconQwen",
    ]

    /// Detected agent identifier -> bundle identifier of the macOS app that is the agent, for
    /// agents without a bundled logo. A bundle identifier that is not installed resolves to no
    /// icon, so an entry here costs nothing on machines without the app.
    static let defaultAppBundleIdentifiers: [String: String] = [
        "windsurf": "com.exafunction.windsurf",
        "zed": "dev.zed.Zed",
    ]

    /// The system lookups the chain needs, injectable so tests do not depend on installed apps.
    struct Lookup {
        /// Executable path of a running process.
        var executablePath: (pid_t) -> String?
        /// Whether `.appBundle` names an app that exists on this machine.
        var appExists: (AgentIcon) -> Bool
        /// Bundle path that must never be offered as an agent's app: Programa's own, because
        /// hooks run through the `programa` CLI that ships inside it.
        var excludedAppPath: String?

        static let live = Lookup(
            executablePath: { pid in
                var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
                guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
                return String(cString: buffer)
            },
            appExists: { $0.appURL != nil },
            excludedAppPath: Bundle.main.bundlePath
        )
    }

    static func assetName(forAgent identifier: String) -> String? {
        assetNamesByIdentifier[normalized(identifier)]
    }

    /// Outermost `.app` bundle containing `executablePath`, so a helper app nested inside the
    /// agent's app resolves to the agent's app.
    static func enclosingAppPath(of executablePath: String) -> String? {
        let components = (executablePath as NSString).pathComponents
        guard let index = components.firstIndex(where: { $0.hasSuffix(".app") }) else { return nil }
        return NSString.path(withComponents: Array(components[...index]))
    }

    /// The first source that yields an icon wins: a bundled logo for any identifier, then the
    /// app the agent's process runs from, then the app a known identifier names, else nil.
    static func icon(
        forAgents identifiers: [String],
        pid: pid_t?,
        lookup: Lookup = .live,
        appBundleIdentifiers: [String: String] = defaultAppBundleIdentifiers
    ) -> AgentIcon? {
        if let asset = identifiers.lazy.compactMap(assetName(forAgent:)).first {
            return .asset(asset)
        }
        if let pid,
           let executable = lookup.executablePath(pid),
           let appPath = enclosingAppPath(of: executable),
           appPath != lookup.excludedAppPath {
            let icon = AgentIcon.appBundle(appPath)
            if lookup.appExists(icon) { return icon }
        }
        for identifier in identifiers {
            guard let bundleIdentifier = appBundleIdentifiers[normalized(identifier)] else { continue }
            let icon = AgentIcon.appBundle(bundleIdentifier)
            if lookup.appExists(icon) { return icon }
        }
        return nil
    }

    private static func normalized(_ identifier: String) -> String {
        identifier.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}

extension AgentPresence {
    /// The fields of a presence that decide its tab icon; equal values resolve to the same icon.
    var iconSource: IconSource {
        IconSource(provider: sessionKey?.provider, inferredAgent: inferredAgent, pid: sessionKey?.pid ?? inferredPid)
    }

    struct IconSource: Equatable {
        var provider: String?
        var inferredAgent: String?
        var pid: pid_t?
    }
}

extension Workspace {
    /// The logo for one terminal panel's current agent, or nil when no agent is present or no
    /// icon can be found for it. Identity comes from the hook session key, the screen-manifest
    /// id, then the OSC 7501 root record's `app`; the session key's pid, or the foreground process
    /// the screen-manifest engine matched, locates the agent's app.
    /// Looks up processes and apps, so call it from presence writes, never from view bodies.
    func terminalTabAgentIcon(forPanelId panelId: UUID) -> AgentIcon? {
        guard let presence = panelAgentPresence[panelId] else { return nil }
        let identifiers = [
            presence.sessionKey?.provider,
            presence.inferredAgent,
            presence.source == .program ? terminalPanel(for: panelId)?.programStatus.root?.app : nil,
        ].compactMap { $0 }
        let icon = TerminalTabAgentIconResolver.icon(forAgents: identifiers, pid: presence.iconSource.pid)
        if case .appBundle? = icon, let icon {
            _ = AgentIconImageResolver.image(for: icon)
        }
        return icon
    }

    /// Records the pid of the foreground process behind an inferred agent, so a tab whose agent
    /// was recognized from its process can show that process's app icon. No-op unless the panel's
    /// presence is inferred and the pid is new.
    func noteInferredAgentProcess(panelId: UUID, pid: pid_t?) {
        guard let pid, panelAgentPresence[panelId]?.source == .inferred,
              panelAgentPresence[panelId]?.inferredPid != pid else { return }
        panelAgentPresence[panelId]?.inferredPid = pid
    }

    /// The icon already resolved onto this panel's terminal tab; no lookups, safe from view bodies.
    func syncedTerminalTabAgentIcon(forPanelId panelId: UUID) -> AgentIcon? {
        guard let tabId = surfaceIdFromPanelId(panelId) else { return nil }
        return bonsplitController.tab(tabId)?.agentIcon
    }

    /// Reconciles one terminal tab's logo with its panel's agent presence. No-op when the tab
    /// already shows the right icon.
    func syncTerminalTabAgentIcon(forPanelId panelId: UUID) {
        guard panels[panelId] is TerminalPanel,
              let tabId = surfaceIdFromPanelId(panelId),
              let tab = bonsplitController.tab(tabId) else { return }
        let icon = terminalTabAgentIcon(forPanelId: panelId)
#if DEBUG
        if let presence = panelAgentPresence[panelId] {
            let app = terminalPanel(for: panelId)?.programStatus.root?.app
            dlog(
                "tab.agentIcon panel=\(panelId.uuidString.prefix(5)) source=\(presence.source) " +
                "provider=\(presence.sessionKey?.provider ?? "nil") inferred=\(presence.inferredAgent ?? "nil") " +
                "app=\(app ?? "nil") icon=\(icon.map(String.init(describing:)) ?? "nil")"
            )
        }
#endif
        guard tab.agentIcon != icon else { return }
        bonsplitController.updateTab(tabId, agentIcon: .some(icon))
    }

    /// Runs after any write to `panelAgentPresence`, whichever path made it (hook, screen
    /// inference, OSC 7501, sweep, detach/attach, prune).
    ///
    /// A heartbeat rewrites `lastEventAt` and nothing the icon depends on, so presences that
    /// differ only that way skip the process and app lookups. A program presence always resolves:
    /// its `app` lives on the panel's status record, not on the presence.
    func syncTerminalTabAgentIcons(previous: [UUID: AgentPresence]) {
        for panelId in Set(previous.keys).union(panelAgentPresence.keys)
        where previous[panelId] != panelAgentPresence[panelId] {
            if let old = previous[panelId], let new = panelAgentPresence[panelId],
               new.source != .program, old.iconSource == new.iconSource {
                continue
            }
            syncTerminalTabAgentIcon(forPanelId: panelId)
        }
    }
}
