import Foundation

enum ScopedAgentStatusSnapshot {
    static let maximumAgents = 256
    static let maximumLineBytes = 64 * 1024

    private struct Agent: Encodable {
        let workspaceID: UUID
        let surfaceID: UUID
        let state: AgentActivityState

        enum CodingKeys: String, CodingKey {
            case workspaceID = "workspace_id"
            case surfaceID = "surface_id"
            case state
        }
    }

    private struct Snapshot: Encodable {
        let contract = 1
        let agents: [Agent]
    }

    /// Only IDs and the typed state are accepted as input. Output, paths, prompts,
    /// agent metadata, and workspace names never enter this encoder.
    static func encode(_ workspaces: some Sequence<(UUID, [UUID: AgentActivityState])>) -> Data? {
        var agents: [Agent] = []
        var workspaceIDs: Set<UUID> = []
        for (workspaceID, states) in workspaces {
            guard workspaceIDs.insert(workspaceID).inserted,
                  states.count <= maximumAgents - agents.count else { return nil }
            agents.append(contentsOf: states.map {
                Agent(workspaceID: workspaceID, surfaceID: $0.key, state: $0.value)
            })
        }
        agents.sort {
            ($0.workspaceID.uuidString, $0.surfaceID.uuidString) <
                ($1.workspaceID.uuidString, $1.surfaceID.uuidString)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard var data = try? encoder.encode(Snapshot(agents: agents)),
              data.count < maximumLineBytes else { return nil }
        data.append(0x0a)
        return data
    }
}

@MainActor
final class ScopedAgentStatusPublisher {
    static let shared = ScopedAgentStatusPublisher()
    nonisolated static let preferenceKey = "shareAgentStatusWithMesinyer"
    nonisolated static let defaultEnabled = true
    nonisolated static var available: Bool { Bundle.main.bundleIdentifier == "com.darkroom.programa" }

    nonisolated static func isEnabled(defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: preferenceKey) == nil ? defaultEnabled : defaults.bool(forKey: preferenceKey)
    }

    private var transport: ScopedAgentStatusTransport?
    private var publication: Task<Void, Never>?

    func applyPreference() {
        guard Self.available, Self.isEnabled() else {
            stop()
            return
        }
        guard transport == nil else { return }

        let transport = ScopedAgentStatusTransport(authenticate: ScopedAgentStatusTransport.authenticateMesinyer)
        self.transport = transport
        publication = Task {
            while !Task.isCancelled {
                if await transport.hasSubscribers(), !Task.isCancelled {
                    await transport.publish(Self.snapshot())
                }
                do {
                    try await Task.sleep(for: .milliseconds(500))
                } catch {
                    return
                }
            }
        }
    }

    func stop() {
        transport?.revoke()
        publication?.cancel()
        transport = nil
        publication = nil
    }

    private static func snapshot() -> Data? {
        guard let app = AppDelegate.shared else { return nil }
        let workspaces = app.listMainWindowSummaries().lazy
            .compactMap { app.tabManagerFor(windowId: $0.windowId) }
            .flatMap(\.tabs)
        return ScopedAgentStatusSnapshot.encode(workspaces.map { ($0.id, $0.panelAgentStates) })
    }
}
