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
            guard let entry = processTable[pid],
                  entry.foregroundGroup > 0,
                  entry.processGroup == entry.foregroundGroup,
                  !entry.command.isEmpty else { continue }
            commandsByTTY[tty, default: []].insert(entry.command)
        }
        return commandsByTTY.mapValues { $0.sorted() }
    }

    /// The first manifest (ordered by agent id, so the choice is stable) whose `process_names`
    /// contains one of `commands`. Comparison is on the whole command name, case-insensitively:
    /// `p_comm` is the executable's basename, truncated to `MAXCOMLEN`.
    static func manifest(forCommands commands: [String], in manifests: [AgentManifest]) -> AgentManifest? {
        guard !commands.isEmpty else { return nil }
        let running = Set(commands.map { $0.lowercased() })
        return manifests
            .sorted { $0.agent < $1.agent }
            .first { manifest in
                manifest.recognize.processNames.contains { running.contains($0.lowercased()) }
            }
    }
}
