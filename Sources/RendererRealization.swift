import AppKit
import Foundation

enum RendererRealizationSettings {
    struct Values: Equatable, Sendable {
        let enabled: Bool
        let idleSeconds: TimeInterval
        let maxWarmRenderers: Int
    }

    // Reclamation is non-destructive: only Ghostty's Metal swap chain is released.
    // The PTY, terminal state, scrollback, and surface wrapper remain alive.
    static let current = Values(enabled: true, idleSeconds: 30, maxWarmRenderers: 1)

    /// Under system memory pressure a hidden renderer is released without waiting out the idle window.
    static func underMemoryPressure(_ base: Values) -> Values {
        Values(enabled: base.enabled, idleSeconds: 0, maxWarmRenderers: 0)
    }
}

struct RendererRealizationPlannerInput: Sendable {
    let surfaceId: UUID
    let isVisible: Bool
    let isRealized: Bool
    let lastVisibleAt: TimeInterval
}

enum RendererRealizationPlanner {
    static func selectedSurfaceIds(
        inputs: [RendererRealizationPlannerInput],
        settings: RendererRealizationSettings.Values,
        now: TimeInterval
    ) -> Set<UUID> {
        guard settings.enabled else { return [] }

        let ranked = inputs
            .filter(\.isRealized)
            .sorted { lhs, rhs in
                if lhs.lastVisibleAt == rhs.lastVisibleAt {
                    return lhs.surfaceId.uuidString < rhs.surfaceId.uuidString
                }
                return lhs.lastVisibleAt > rhs.lastVisibleAt
            }

        // With no surface visible, no renderer stays warm; reclaiming releases only the swap chain.
        let warmCap = inputs.contains(where: \.isVisible) ? max(0, settings.maxWarmRenderers) : 0
        var selected: Set<UUID> = []
        for (index, input) in ranked.enumerated() {
            if index < warmCap || input.isVisible { continue }
            guard now - input.lastVisibleAt >= settings.idleSeconds else { continue }
            selected.insert(input.surfaceId)
        }
        return selected
    }
}

/// Releases hidden terminal Metal swap chains after a short idle window while
/// leaving each terminal's PTY and state alive. A revealed surface rebuilds its
/// renderer before it is marked visible again.
@MainActor
final class RendererRealizationController {
    static let shared = RendererRealizationController()

    private static let timerInitialDelaySeconds = 10
    private static let timerIntervalSeconds = 20
    // 25% tolerance lets the OS coalesce wakeups with other background work.
    private static let timerLeewaySeconds = 5

    private let timerQueue = DispatchQueue(label: "com.darkroom.programa.renderer-realization", qos: .utility)
    private var timer: DispatchSourceTimer?
    private var memoryPressureSource: DispatchSourceMemoryPressure?
    private var notificationObservers: [NSObjectProtocol] = []
    private var workspaceObservers: [NSObjectProtocol] = []
    private var isSystemAsleep = false
    private var hasScheduledImmediatePass = false

    private init() {}

    func start() {
        startMemoryPressureMonitoring()
        startLifecycleMonitoring()
        armTimerIfNeeded()
    }

    private func hasHiddenRealizedSurfaces() -> Bool {
        TerminalSurfaceRegistry.shared.allSurfaces().contains {
            $0.hasLiveSurface && !$0.isRendererPortalVisible && $0.isRendererRealized
        }
    }

    private func armTimerIfNeeded() {
        guard timer == nil, !isSystemAsleep else { return }
        let timer = DispatchSource.makeTimerSource(queue: timerQueue)
        timer.schedule(
            deadline: .now() + .seconds(Self.timerInitialDelaySeconds),
            repeating: .seconds(Self.timerIntervalSeconds),
            leeway: .seconds(Self.timerLeewaySeconds)
        )
        timer.setEventHandler {
            let now = Date()
            Task { @MainActor in
                RendererRealizationController.shared.evaluate(now: now)
            }
        }
        timer.resume()
        self.timer = timer
    }

    private func disarmTimer() {
        timer?.cancel()
        timer = nil
    }

    private func startLifecycleMonitoring() {
        guard notificationObservers.isEmpty && workspaceObservers.isEmpty else { return }

        let center = NotificationCenter.default
        notificationObservers.append(center.addObserver(
            forName: NSApplication.didHideNotification,
            object: nil,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                RendererRealizationController.shared.handleAppDidHide()
            }
        })
        notificationObservers.append(center.addObserver(
            forName: NSApplication.didUnhideNotification,
            object: nil,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                RendererRealizationController.shared.scheduleImmediatePass()
            }
        })
        notificationObservers.append(center.addObserver(
            forName: NSWindow.didChangeOcclusionStateNotification,
            object: nil,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                RendererRealizationController.shared.scheduleImmediatePass()
            }
        })

        let workspaceCenter = NSWorkspace.shared.notificationCenter
        workspaceObservers.append(workspaceCenter.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                RendererRealizationController.shared.handleSystemWillSleep()
            }
        })
        workspaceObservers.append(workspaceCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                RendererRealizationController.shared.handleSystemDidWake()
            }
        })
    }

    private func handleAppDidHide() {
        evaluate(
            now: Date(),
            settings: RendererRealizationSettings.underMemoryPressure(RendererRealizationSettings.current)
        )
        // Window occlusion notifications can arrive on the next turn; run one coalesced follow-up pass.
        scheduleImmediatePass()
    }

    private func handleSystemWillSleep() {
        isSystemAsleep = true
        evaluate(
            now: Date(),
            settings: RendererRealizationSettings.underMemoryPressure(RendererRealizationSettings.current)
        )
        disarmTimer()
    }

    private func handleSystemDidWake() {
        isSystemAsleep = false
        scheduleImmediatePass()
    }

    private func startMemoryPressureMonitoring() {
        guard memoryPressureSource == nil else { return }
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        source.setEventHandler {
            MainActor.assumeIsolated {
                let controller = RendererRealizationController.shared
                let event = controller.memoryPressureSource?.data ?? .warning
                controller.shedUnderMemoryPressure(event: event)
            }
        }
        source.resume()
        memoryPressureSource = source
    }

    func shedUnderMemoryPressure() {
        shedUnderMemoryPressure(event: .warning)
    }

    func shedUnderMemoryPressure(event: DispatchSource.MemoryPressureEvent) {
        if event.contains(.critical) {
            NSLog("memory.pressure.critical aggressively reclaiming all non-visible terminal renderers")
        } else {
            NSLog("memory.pressure.warning releasing hidden warm terminal renderers")
        }
        evaluate(now: Date(), settings: RendererRealizationSettings.underMemoryPressure(RendererRealizationSettings.current))
    }

    func noteSurfaceBecameHidden() {
        armTimerIfNeeded()
    }

    func scheduleImmediatePass() {
        guard !isSystemAsleep else { return }
        guard !hasScheduledImmediatePass else { return }
        hasScheduledImmediatePass = true
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(50))
            RendererRealizationController.shared.hasScheduledImmediatePass = false
            RendererRealizationController.shared.evaluate(now: Date())
        }
    }

    func evaluate(now: Date, settings: RendererRealizationSettings.Values = RendererRealizationSettings.current) {
        guard settings.enabled else {
            disarmTimer()
            return
        }

        let isHiddenOrAsleep = isSystemAsleep || (NSApp?.isHidden ?? false)
        let effectiveSettings = isHiddenOrAsleep
            ? RendererRealizationSettings.underMemoryPressure(settings)
            : settings

        let surfaces = TerminalSurfaceRegistry.shared.allSurfaces()
        if !isHiddenOrAsleep {
            for surface in surfaces where surface.isRendererPortalVisible {
                surface.noteBecameVisibleForRendererReclamation()
                if surface.hasLiveSurface, !surface.isRendererRealized {
                    surface.realizeRenderer()
                }
            }
        }

        let inputs = surfaces.compactMap { surface -> RendererRealizationPlannerInput? in
            guard surface.hasLiveSurface else { return nil }
            return RendererRealizationPlannerInput(
                surfaceId: surface.id,
                isVisible: surface.isRendererPortalVisible,
                isRealized: surface.isRendererRealized,
                lastVisibleAt: surface.rendererLastVisibleAt
            )
        }

        let selected = RendererRealizationPlanner.selectedSurfaceIds(
            inputs: inputs,
            settings: effectiveSettings,
            now: now.timeIntervalSince1970
        )
        for surface in surfaces where selected.contains(surface.id) {
            surface.releaseRenderer()
        }

        // Disarm the periodic timer once asleep or no hidden realized surfaces remain to reclaim.
        let hasHiddenRealized = surfaces.contains {
            $0.hasLiveSurface && !$0.isRendererPortalVisible && $0.isRendererRealized
        }
        if hasHiddenRealized && !isSystemAsleep {
            armTimerIfNeeded()
        } else {
            disarmTimer()
        }
    }
}
