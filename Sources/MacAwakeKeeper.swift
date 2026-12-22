import AppKit
import IOKit.pwr_mgt
import os

/// Keeps the Mac from idle-sleeping while an agent works and an iPhone is paired, so the phone can still reach it.
/// The assertion stops idle system sleep only; the display may sleep. It cannot stop a closed lid from sleeping the
/// Mac, which needs power and an external display.
@MainActor
final class MacAwakeKeeper {
    static let shared = MacAwakeKeeper()
    static let releaseDelay: Duration = .seconds(120)

    enum State {
        case off
        case idle
        case holding(IOPMAssertionID)
        case releasing(IOPMAssertionID, Task<Void, Never>)

        init(enabled: Bool) {
            self = enabled ? .idle : .off
        }

        var status: MacAwakeStatus {
            switch self {
            case .off: .off
            case .idle: .canSleep
            case .holding, .releasing: .keepingAwake
            }
        }
    }

    /// What the Mac owes a phone right now.
    enum Demand {
        case hold
        /// An agent often starts again within seconds, so the hold outlasts it by `releaseDelay`.
        case releaseLater
        /// No phone is left to reach this Mac.
        case releaseNow

        init(hasPairedPhone: Bool, agentIsActive: @autoclosure () -> Bool) {
            guard hasPairedPhone else {
                self = .releaseNow
                return
            }
            self = agentIsActive() ? .hold : .releaseLater
        }
    }

    private static let log = Logger(subsystem: "com.darkroom.programa", category: "keepAwake")
    private var state = State(enabled: KeepAwakeSettings.isEnabled()) {
        didSet {
            if state.status != oldValue.status {
                MobileChatChangeSignal.shared.note(.list)
            }
        }
    }
    var status: MacAwakeStatus { state.status }
    private var evaluationQueued = false
    private var observers: [NSObjectProtocol] = []

    private init() {}

    /// Starts listening for setting changes and system sleep. Evaluation is event driven; no timer runs while idle.
    func start() {
        guard observers.isEmpty else { return }
        observers.append(NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: nil, queue: .main
        ) { _ in MacAwakeKeeper.noteChange() })
        observers.append(NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification, object: nil, queue: .main
        ) { _ in
            Task { @MainActor in MacAwakeKeeper.shared.systemWillSleep() }
        })
        MacAwakeKeeper.noteChange()
    }

    /// Safe from any thread and constant work: coalesces bursts into one evaluation on the main actor.
    nonisolated static func noteChange() {
        DispatchQueue.main.async {
            MainActor.assumeIsolated { MacAwakeKeeper.shared.queueEvaluation() }
        }
    }

    private func queueEvaluation() {
        guard !evaluationQueued else { return }
        evaluationQueued = true
        DispatchQueue.main.async { [self] in
            evaluationQueued = false
            evaluate()
        }
    }

    private func evaluate() {
        guard KeepAwakeSettings.isEnabled() else {
            release(enabled: false)
            return
        }
        if case .off = state { state = .idle }
        switch Demand(hasPairedPhone: MobileChatCompanionModel.shared.hasPairedPhone, agentIsActive: agentIsActive()) {
        case .hold: hold()
        case .releaseLater: scheduleRelease()
        case .releaseNow: release(enabled: true)
        }
    }

    /// A blocked agent counts: the phone is how its question gets answered.
    private func agentIsActive() -> Bool {
        guard let delegate = AppDelegate.shared else { return false }
        return delegate.listMainWindowSummaries()
            .compactMap { delegate.tabManagerFor(windowId: $0.windowId) }
            .contains { manager in
                manager.tabs.contains { workspace in
                    workspace.panelAgentPresence.values.contains { $0.state != .idle || ($0.route?.state ?? .idle) != .idle }
                }
            }
    }

    private func hold() {
        switch state {
        case .off, .holding:
            return
        case .releasing(let id, let task):
            task.cancel()
            state = .holding(id)
        case .idle:
            var id = IOPMAssertionID(0)
            let result = IOPMAssertionCreateWithName(
                kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                IOPMAssertionLevel(kIOPMAssertionLevelOn),
                "Programa is keeping this Mac awake while agents work for a paired iPhone" as CFString,
                &id
            )
            if result == kIOReturnSuccess {
                state = .holding(id)
            } else {
                Self.log.error("assertion create failed: \(result)")
            }
        }
    }

    private func scheduleRelease() {
        guard case .holding(let id) = state else { return }
        let task = Task { [weak self] in
            try? await Task.sleep(for: Self.releaseDelay)
            guard !Task.isCancelled else { return }
            self?.release(enabled: KeepAwakeSettings.isEnabled())
        }
        state = .releasing(id, task)
    }

    private func release(enabled: Bool) {
        switch state {
        case .off:
            return
        case .idle:
            break
        case .holding(let id):
            IOPMAssertionRelease(id)
        case .releasing(let id, let task):
            task.cancel()
            IOPMAssertionRelease(id)
        }
        state = State(enabled: enabled)
    }

    /// Logged only. The companion wire has no sleep notice yet, so the phone learns of it when the connection drops.
    private func systemWillSleep() {
        switch state {
        case .off, .idle: return
        case .holding, .releasing:
            Self.log.notice("system sleeping while holding the assertion (lid closed or forced sleep)")
        }
    }
}
