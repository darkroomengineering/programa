// Process-name recognition for screen-manifest agent detection: a manifest's
// `recognize.process_names` matched against the commands running in a terminal's foreground
// job. `PortScanner` already reads the kernel process table for each registered terminal, so
// this adds no scan of its own.
import Foundation

enum AgentProcessRecognition {
    /// Foreground-job commands per tty name. The foreground job is the process group the
    /// terminal reports as foreground (`e_tpgid`); a background or detached process on the same
    /// terminal never counts.
    static func foregroundCommands(
        processTable: [Int: PortScanner.ProcessEntry],
        pidToTTY: [Int: String]
    ) -> [String: [String]] {
        var commandsByTTY: [String: Set<String>] = [:]
        for (pid, tty) in pidToTTY {
            guard let entry = foregroundEntry(pid: pid, processTable: processTable) else { continue }
            commandsByTTY[tty, default: []].insert(entry.command)
        }
        return commandsByTTY.mapValues { $0.sorted() }
    }

    /// The pid behind each foreground command per tty name, keyed by lowercased command. Two
    /// processes sharing a command name report the lower pid, so the choice is stable.
    static func foregroundPIDs(
        processTable: [Int: PortScanner.ProcessEntry],
        pidToTTY: [Int: String]
    ) -> [String: [String: pid_t]] {
        var pidsByTTY: [String: [String: pid_t]] = [:]
        for (pid, tty) in pidToTTY {
            guard let entry = foregroundEntry(pid: pid, processTable: processTable) else { continue }
            let command = entry.command.lowercased()
            if let known = pidsByTTY[tty]?[command], known < pid_t(pid) { continue }
            pidsByTTY[tty, default: [:]][command] = pid_t(pid)
        }
        return pidsByTTY
    }

    private static func foregroundEntry(pid: Int, processTable: [Int: PortScanner.ProcessEntry]) -> PortScanner.ProcessEntry? {
        guard let entry = processTable[pid],
              entry.foregroundGroup > 0,
              entry.processGroup == entry.foregroundGroup,
              !entry.command.isEmpty else { return nil }
        return entry
    }

    /// The pid of the process a manifest's `process_names` matched, among `processIDs` as
    /// `foregroundPIDs` returns them.
    static func pid(for manifest: AgentManifest, in processIDs: [String: pid_t]) -> pid_t? {
        let names = manifest.recognize.processNames + manifest.recognize.ambiguousProcessNames
        return names.lazy.compactMap { processIDs[$0.lowercased()] }.first
    }

    /// The first manifest (ordered by agent id, so the choice is stable) whose `process_names`
    /// contains one of `commands`. Comparison is on the whole command name, case-insensitively:
    /// `p_comm` is the executable's basename, truncated to `MAXCOMLEN`, so `pi` never matches
    /// `pip` or `ping`. `ambiguous_process_names` count only for `confirmedAgent`, the agent the
    /// screen already recognized in this terminal, and only when no unambiguous name matches.
    static func manifest(
        forCommands commands: [String],
        in manifests: [AgentManifest],
        confirmedAgent: String? = nil
    ) -> AgentManifest? {
        guard !commands.isEmpty else { return nil }
        let running = Set(commands.map { $0.lowercased() })
        func runs(_ names: [String]) -> Bool { names.contains { running.contains($0.lowercased()) } }
        let sorted = manifests.sorted { $0.agent < $1.agent }
        if let match = sorted.first(where: { runs($0.recognize.processNames) }) { return match }
        return sorted.first { $0.agent == confirmedAgent && runs($0.recognize.ambiguousProcessNames) }
    }
}
