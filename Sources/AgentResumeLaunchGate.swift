import AppKit
#if DEBUG
import Bonsplit
#endif

/// Holds the resume lines of agents restored at launch until the session restore settles, so
/// their startup work does not compete with the restore for the main thread
/// (`AgentResumeGatePolicy` decides when). It exists only while at least one resume is held:
/// the first hold creates it with a heartbeat on the main queue, and opening it sends every
/// held line in restore order, cancels the heartbeat and drops the instance.
///
/// A held line goes out at once when its pane is the focused terminal of the key window, so
/// what a person types into that pane always follows the resume line and never interleaves.
/// That is checked when the line is held, on every heartbeat, and on the focus and key-window
/// notifications. A closed pane drops its held or pending line (`cancel(panelId:)`).
@MainActor
final class AgentResumeLaunchGate {
    private struct Hold {
        weak var panel: TerminalPanel?
        let line: String
    }

    private static var current: AgentResumeLaunchGate?
    /// Released lines waiting for a pane that has not started yet, by panel id.
    private static var pendingDeliveries: [UUID: NSObjectProtocol] = [:]

    private var inputs: AgentResumeGateInputs
    private var holds: [Hold] = []
    private var lastBeat: TimeInterval
    private var heartbeat: DispatchSourceTimer?
    private var observers: [NSObjectProtocol] = []

    /// Whether a restored pane's resume line is held instead of typed at spawn: the setting is
    /// on and the launch session restore is still running.
    static var holdsRestoredResumes: Bool {
        AgentAutoResumeSettings.isResumeAfterRestoreEnabled()
            && (AppDelegate.shared?.isStartupSessionRestoreInProgress ?? false)
    }

    static func hold(_ line: String, for panel: TerminalPanel) {
        let gate = current ?? AgentResumeLaunchGate()
        current = gate
        gate.holds.append(Hold(panel: panel, line: line))
        gate.releaseKeyFocused()
    }

    /// Drops a closed pane's held line, or its released line still waiting for the pane to start.
    static func cancel(panelId: UUID) {
        current?.holds.removeAll { $0.panel == nil || $0.panel?.id == panelId }
        if let token = pendingDeliveries.removeValue(forKey: panelId) {
            NotificationCenter.default.removeObserver(token)
        }
    }

    static func startupRestoreDidComplete() {
        guard let gate = current else { return }
        gate.inputs.restoreCompletedAt = clock()
        gate.evaluate(now: clock())
    }

    private static func clock() -> TimeInterval {
        ProcessInfo.processInfo.systemUptime
    }

    private init() {
        let now = Self.clock()
        inputs = AgentResumeGateInputs(heldAt: now)
        lastBeat = now
        startHeartbeat()
        observeFocus()
    }

    private func startHeartbeat() {
        let interval = AgentResumeGatePolicy.heartbeatInterval
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(5))
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.beat() }
        }
        heartbeat = timer
        timer.resume()
    }

    /// A late beat means the main thread was busy; the policy reads it as a stall.
    private func beat() {
        let now = Self.clock()
        inputs = AgentResumeGatePolicy.recordingBeat(inputs, previousBeat: lastBeat, now: now)
        inputs.restoredSurfacesPending = TerminalSurface.hasPendingRestoredSurfaceCreations
        lastBeat = now
        releaseKeyFocused()
        evaluate(now: now)
    }

    private func evaluate(now: TimeInterval) {
        switch AgentResumeGatePolicy.decision(for: inputs, now: now) {
        case .wait:
            return
        case .open(let reason):
            open(reason: reason, now: now)
        }
    }

    private func open(reason: AgentResumeGateDecision.Reason, now: TimeInterval) {
        heartbeat?.cancel()
        heartbeat = nil
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
        observers = []
        if Self.current === self {
            Self.current = nil
        }
#if DEBUG
        dlog("agent.resume.gate open reason=\(reason.rawValue) held=\(holds.count) waited=\(String(format: "%.2f", now - inputs.heldAt))s")
#endif
        let released = holds
        holds = []
        for hold in released {
            Self.send(hold)
        }
    }

    // MARK: Focus

    private func observeFocus() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(
            forName: .ghosttyDidBecomeFirstResponderSurface, object: nil, queue: .main
        ) { [weak self] notification in
            guard let surfaceId = notification.userInfo?[GhosttyNotificationKey.surfaceId] as? UUID else { return }
            MainActor.assumeIsolated { self?.releaseIfKeyFocused(surfaceId: surfaceId) }
        })
        observers.append(center.addObserver(
            forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main
        ) { [weak self] notification in
            guard let window = notification.object as? NSWindow else { return }
            MainActor.assumeIsolated { self?.releaseFirstResponder(of: window) }
        })
    }

    /// A pane that just took focus: release it when its window is key (typing goes there).
    private func releaseIfKeyFocused(surfaceId: UUID) {
        release { panel in panel.surface.id == surfaceId && panel.surface.hostedView.window?.isKeyWindow == true }
    }

    /// The pane that has keyboard focus right now, if its line is held.
    private func releaseKeyFocused() {
        guard let window = NSApp.keyWindow else { return }
        releaseFirstResponder(of: window)
    }

    /// A window that just became key: release the pane holding its keyboard focus.
    private func releaseFirstResponder(of window: NSWindow) {
        guard let responder = window.firstResponder as? NSView else { return }
        release { panel in
            panel.surface.hostedView.window === window && responder.isDescendant(of: panel.surface.hostedView)
        }
    }

    private func release(where matches: (TerminalPanel) -> Bool) {
        holds.removeAll { $0.panel == nil }
        guard let index = holds.firstIndex(where: { hold in hold.panel.map(matches) ?? false }) else { return }
        let hold = holds.remove(at: index)
#if DEBUG
        dlog("agent.resume.gate release focused surface=\(hold.panel?.surface.id.uuidString.prefix(5) ?? "nil")")
#endif
        Self.send(hold)
    }

    // MARK: Sending

    /// Types the line into a running pane, or into a pane that has not started yet (a hidden
    /// workspace) once it starts, without starting it early.
    private static func send(_ hold: Hold) {
        guard let panel = hold.panel else { return }
        if panel.surface.surface != nil {
            panel.sendInput(hold.line)
            return
        }
        let line = hold.line
        let panelId = panel.id
        pendingDeliveries[panelId] = NotificationCenter.default.addObserver(
            forName: .terminalSurfaceDidBecomeReady, object: panel.surface, queue: .main
        ) { [weak panel] _ in
            MainActor.assumeIsolated {
                if let token = pendingDeliveries.removeValue(forKey: panelId) {
                    NotificationCenter.default.removeObserver(token)
                }
                panel?.sendInput(line)
            }
        }
    }
}
