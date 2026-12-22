import Foundation

/// What `AgentResumeGatePolicy` decides from. Times are seconds on one monotonic timeline.
struct AgentResumeGateInputs: Equatable {
    /// When the first resume was held.
    let heldAt: TimeInterval
    /// When the launch session restore finished creating its windows, once it has.
    var restoreCompletedAt: TimeInterval?
    /// Whether restored terminals are still waiting in their one-per-turn creation queue.
    var restoredSurfacesPending = true
    /// When the last heartbeat arrived late enough to count as a main-thread stall.
    var lastStallAt: TimeInterval?
}

enum AgentResumeGateDecision: Equatable {
    enum Reason: String {
        case restoreSettled
        case maximumWait
    }

    case wait
    case open(Reason)
}

/// When the agent resumes held at launch may start (`AgentResumeLaunchGate`). Agent startup
/// work that overlaps the session restore stalls the main thread; the same work after the
/// restore does not, so resumes wait until the restore has finished, its terminals exist and
/// the main thread has stayed responsive for a moment, and never longer than `maximumWait`.
enum AgentResumeGatePolicy {
    static let maximumWait: TimeInterval = 10
    static let quietPeriod: TimeInterval = 0.5
    static let heartbeatInterval: TimeInterval = 0.1
    /// How late a heartbeat may arrive before it counts as a stall.
    static let stallTolerance: TimeInterval = 0.05

    static func decision(for inputs: AgentResumeGateInputs, now: TimeInterval) -> AgentResumeGateDecision {
        if now - inputs.heldAt >= maximumWait {
            return .open(.maximumWait)
        }
        guard let completedAt = inputs.restoreCompletedAt, !inputs.restoredSurfacesPending else {
            return .wait
        }
        let quietSince = max(completedAt, inputs.lastStallAt ?? completedAt)
        return now - quietSince >= quietPeriod ? .open(.restoreSettled) : .wait
    }

    /// The inputs after a heartbeat that arrived at `now`, one interval after `previousBeat`.
    static func recordingBeat(
        _ inputs: AgentResumeGateInputs,
        previousBeat: TimeInterval,
        now: TimeInterval
    ) -> AgentResumeGateInputs {
        guard now - previousBeat > heartbeatInterval + stallTolerance else { return inputs }
        var next = inputs
        next.lastStallAt = now
        return next
    }
}
