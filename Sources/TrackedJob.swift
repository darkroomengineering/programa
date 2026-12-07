import Foundation

private let trackedJobOutcomeLimit = 2

struct TrackedJob: Equatable, Identifiable {
    enum State: String, Sendable {
        case running, succeeded, failed, exited

        var title: String {
            switch self {
            case .running: String(localized: "sidebar.job.running", defaultValue: "Running")
            case .succeeded: String(localized: "sidebar.job.succeeded", defaultValue: "Succeeded")
            case .failed: String(localized: "sidebar.job.failed", defaultValue: "Failed")
            case .exited: String(localized: "sidebar.job.exited", defaultValue: "Exited")
            }
        }
    }

    let id: String
    var surfaceId: UUID?
    var name: String
    var state: State
    let pid: Int?
    var ports: [Int]

    static func displayName(command: String, pid: Int, agentNames: [Int: String]) -> String {
        let digits = UInt8(ascii: "0")...UInt8(ascii: "9")
        let dot = UInt8(ascii: ".")
        let bytes = command.utf8
        guard let agentName = agentNames[pid],
              let first = bytes.first, digits.contains(first),
              bytes.contains(dot), bytes.allSatisfy({ digits.contains($0) || $0 == dot }) else {
            return command
        }
        return agentName
    }

    static func agentName(forStatusKey key: String) -> String {
        let provider = key.split(separator: ".", maxSplits: 1).first.map(String.init) ?? key
        return provider == "claude_code" ? "claude" : provider
    }

    var payload: [String: Any] {
        [
            "id": id,
            "surface_id": surfaceId?.uuidString as Any? ?? NSNull(),
            "name": name,
            "state": state.rawValue,
            "pid": pid as Any? ?? NSNull(),
            "ports": ports,
        ]
    }
}

extension Workspace {
    func reportTrackedJob(id: UUID, surfaceId: UUID, name: String?, state: TrackedJob.State) {
        var jobs = trackedJobs
        let jobId = id.uuidString
        if let index = jobs.firstIndex(where: { $0.id == jobId }) {
            guard jobs[index].surfaceId == surfaceId, jobs[index].state == .running, state != .running else { return }
            var job = jobs.remove(at: index)
            job.state = state
            jobs.insert(job, at: 0)
        } else {
            guard state == .running, let name else { return }
            jobs.insert(TrackedJob(id: jobId, surfaceId: surfaceId, name: name, state: state, pid: nil, ports: []), at: 0)
        }
        updateTrackedJobs(jobs)
    }

    func updateServerJobs(
        panelProcesses: [(surfaceId: UUID, processes: [ListeningProcess])],
        agentProcesses: [ListeningProcess],
        agentNames: [Int: String] = [:]
    ) {
        func namedProcess(_ process: ListeningProcess) -> ListeningProcess {
            let command = TrackedJob.displayName(command: process.command, pid: process.pid, agentNames: agentNames)
            guard command != process.command else { return process }
            return ListeningProcess(pid: process.pid, command: command, ports: process.ports)
        }

        var listeners: [Int: (surfaceId: UUID?, process: ListeningProcess)] = [:]
        for process in agentProcesses {
            listeners[process.pid] = (nil, namedProcess(process))
        }
        for (surfaceId, processes) in panelProcesses {
            for process in processes {
                listeners[process.pid] = (surfaceId, namedProcess(process))
            }
        }
        var jobs: [TrackedJob] = []
        var updates: [TrackedJob] = []
        for var job in trackedJobs {
            guard let pid = job.pid, job.state == .running else {
                jobs.append(job)
                continue
            }
            if let listener = listeners[pid], job.name == listener.process.command {
                listeners.removeValue(forKey: pid)
                job.surfaceId = listener.surfaceId
                job.ports = listener.process.ports
                jobs.append(job)
            }
        }
        for pid in listeners.keys.sorted() {
            guard let (surfaceId, process) = listeners[pid] else { continue }
            updates.append(TrackedJob(
                id: UUID().uuidString, surfaceId: surfaceId, name: process.command,
                state: .running, pid: pid, ports: process.ports
            ))
        }
        updateTrackedJobs(updates + jobs)
    }

    private func updateTrackedJobs(_ jobs: [TrackedJob]) {
        // Keep live jobs and the most recent outcomes of explicit jobs.
        var remainingOutcomes = trackedJobOutcomeLimit
        let next = jobs.filter { job in
            if job.state == .running { return true }
            guard remainingOutcomes > 0 else { return false }
            remainingOutcomes -= 1
            return true
        }
        if trackedJobs != next {
            trackedJobs = next
        }
    }
}
