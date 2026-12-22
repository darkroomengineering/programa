import Foundation

private struct MissionSnapshot: Codable {
    enum Phase: String, Codable {
        case ready, running, approval, blocked, completed, retry, capacity
    }

    let version: Int
    let phase: Phase
    let total: Int
    let completed: Int
    let running: Int
    let ready: Int
    let slots: Int
    let recommended: Int

    var isConsistent: Bool {
        guard version == 1, total > 0, (0...total).contains(completed),
              (0...(total - completed)).contains(running),
              (0...(total - completed - running)).contains(ready),
              (0...100).contains(slots), (0...min(slots, ready)).contains(recommended),
              (phase == .ready || phase == .capacity) == (ready > 0),
              (phase == .ready) == (recommended > 0) else { return false }
        switch phase {
        case .ready: return running == 0
        case .running: return running > 0
        case .capacity: return running == 0 && slots == 0
        case .blocked, .approval: return running < total - completed
        case .retry: return running == 0 && completed < total
        case .completed: return completed == total
        }
    }

    var nextStep: String {
        switch phase {
        case .ready: return "Ready. Recommended workers: \(recommended)."
        case .running: return "Work is running. Check again after the active stages finish."
        case .approval: return "Decide in Engine whether to approve this step. This report grants no access."
        case .blocked: return "Blocked. Check the run status in Engine to see why."
        case .completed: return "Mission complete."
        case .retry: return "In Engine, check what the failed step already did before retrying."
        case .capacity: return "Waiting for a free worker slot."
        }
    }

    var sidebarStatus: String {
        let status: String
        switch phase {
        case .ready: status = "Recommended workers: \(recommended)"
        case .running: status = "\(running) running"
        case .approval: status = "Approval needed in Engine"
        case .blocked: status = "Blocked in Engine"
        case .completed: status = "Mission complete"
        case .retry: status = "Review retry in Engine"
        case .capacity: status = "Waiting for a worker slot"
        }
        return "\(completed)/\(total) · \(status)"
    }

    /// The sidebar icon and color, matching `sidebar_indicator` in programa-cli's mission.rs: gray
    /// waits by itself, orange needs a person, red is blocked. The other phases use the defaults.
    var sidebarIndicator: (icon: String, color: String)? {
        switch phase {
        case .capacity: return ("clock", "#8E8E93")
        case .approval: return ("hand.raised", "#FF9500")
        case .retry: return ("arrow.clockwise", "#FF9500")
        case .blocked: return ("exclamationmark.triangle", "#FF3B30")
        case .ready, .running, .completed: return nil
        }
    }

    static func read(command: String) throws -> MissionSnapshot {
        guard isatty(STDIN_FILENO) == 0 else {
            throw CLIError(message: "Pipe an Engine mission snapshot into programa \(command).")
        }
        let limit = 4096
        var data = Data()
        while data.count <= limit,
              let bytes = try FileHandle.standardInput.read(upToCount: limit + 1 - data.count),
              !bytes.isEmpty {
            data.append(bytes)
        }
        // A snapshot contains eight fields. Reject extra data and never echo the input.
        guard data.count <= limit,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              object.count == 8,
              let mission = try? JSONDecoder().decode(MissionSnapshot.self, from: data),
              mission.isConsistent else {
            throw CLIError(message: "Expected an Engine v1 mission snapshot. Use blueprints mission --json.")
        }
        return mission
    }
}

extension ProgramaCLI {
    func runMissionStatus(_ ctx: CommandContext) throws {
        let options = parseFlagArgs(ctx.commandArgs).options
        let target = try explicitWorkspace(options, "workspace", command: ctx.command)
        let mission = try MissionSnapshot.read(command: ctx.command)
        let workspace = try resolveWorkspaceId(target, client: ctx.client)
        var params: [String: Any] = [
            "workspace_id": workspace, "key": "engine.mission", "value": mission.sidebarStatus, "format": "plain",
        ]
        if let indicator = mission.sidebarIndicator {
            params["icon"] = indicator.icon
            params["color"] = indicator.color
        }
        _ = try ctx.client.sendV2(method: V2MethodNames.workspaceSetStatus, params: params)
        print("OK")
    }

    func runWorkspaceParent(_ ctx: CommandContext) throws {
        let options = parseFlagArgs(ctx.commandArgs).options
        let child = try explicitWorkspace(options, "workspace", command: ctx.command)
        let parent = options["clear"] == nil ? try explicitWorkspace(options, "parent", command: ctx.command) : nil
        let childId = try resolveWorkspaceId(child, client: ctx.client)
        let parentId = try parent.map { try resolveWorkspaceId($0, client: ctx.client) }
        let result = try ctx.client.sendV2(method: V2MethodNames.workspaceSetParent, params: [
            "workspace_id": childId, "parent_workspace_id": parentId as Any? ?? NSNull(),
        ])
        print(ctx.jsonOutput ? jsonString(result) : "OK")
    }

    /// The general workspace resolver can fall back to the focused workspace, so these commands
    /// take only a named one.
    private func explicitWorkspace(_ options: [String: String], _ name: String, command: String) throws -> String {
        guard let target = normalizedFlagValue(options[name]),
              isUUID(target) || (target.hasPrefix("workspace:") && isHandleRef(target)) else {
            throw CLIError(message: "\(command): --\(name) must be a workspace UUID or ref")
        }
        return target
    }

    func runMission(jsonOutput: Bool) throws {
        let mission = try MissionSnapshot.read(command: "mission")
        if jsonOutput {
            print(String(decoding: try JSONEncoder().encode(mission), as: UTF8.self))
        } else {
            print("\(mission.completed)/\(mission.total) complete · \(mission.running) running · \(mission.ready) ready · \(mission.slots) free slots")
            print(mission.nextStep)
        }
    }
}
