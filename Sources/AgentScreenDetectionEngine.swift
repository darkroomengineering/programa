// Screen-manifest agent detection, screen-inference tier of #164's agent activity state model. See
// docs/plans/screen-manifest-detection.md for the full design; this file implements its §1.5
// two-phase engine.
//
// Phase A recognition (`recognize.screen_patterns`) runs against the sampled screen text, on its
// own slow ~3s cadence, for every open terminal surface that is not already a candidate and not
// already hooks-owned. Shell integration's foreground-command telemetry
// (`surface.report_shell_state`) carries only a bare "prompt"/"running" state, never the command
// string, so it cannot drive recognition. The scan is not a per-keystroke poll and respects the
// settings gate -- see `runRecognitionScanOnce()`. A manifest's `recognize.process_names` is a
// second recognition signal: `PortScanner` reports each terminal's foreground commands and
// `noteForegroundCommands` promotes a match for as long as the process runs.
//
// Threading (mirrors `TerminalController.v2StartOutputPollLoopIfNeeded`, per root CLAUDE.md's
// "Socket command threading policy" and the typing-latency-sensitive-paths pitfalls): a single
// `Thread.detachNewThread` background loop drives both phases. Each tick does one
// `DispatchQueue.main.sync { MainActor.assumeIsolated { ... } }` hop only to copy terminal text
// (never to run regex or mutate state) -- see `runRecognitionScanOnce`'s doc comment for why this
// engine can't just call `TerminalController.v2MainSync` the way the output-poll loop does. All
// classification/hysteresis work happens back on the background thread, and only
// `DispatchQueue.main.async` hops to main when a surface's *reported* state actually changes or a
// new approval box replaces the one last reported blocked.
import AppKit
import Foundation

/// Singleton screen-manifest detection engine. Samples recognized (candidate) terminal surfaces
/// on a background thread and reports inferred `working`/`blocked`/`idle` states through the same
/// funnel lifecycle hooks use (`TabManager.updateSurfaceAgentState(..., source: .inferred)`),
/// which silently drops the write if a hook already authoritatively owns that surface.
final class AgentScreenDetectionEngine: @unchecked Sendable {
    static let shared = AgentScreenDetectionEngine()

    /// Phase B classification-sampling cadence (§1.5: "500ms-1s").
    private static let sampleInterval: TimeInterval = 0.75
    /// Phase A recognition-scan cadence (§1.5 fallback: "every ~3s"), expressed as a multiple of
    /// `sampleInterval` so the engine only ever runs one background thread/timer.
    private static let recognitionScanEveryNTicks = 4
    /// How many trailing lines of screen+scrollback Phase B reads per candidate sample (§2.2:
    /// "enough for any spinner/prompt UI, far short of full scrollback").
    private static let sampleTailLineLimit = 60
    /// How many trailing lines Phase A's recognition scan reads per not-yet-candidate surface.
    /// Smaller than the Phase B tail since recognition patterns are typically short banner/UI
    /// fragments, not full state-classification anchors.
    private static let recognitionTailLineLimit = 40
    /// Consecutive matching samples required before `working`/`idle`/`done` flips the reported
    /// state (§1.6 hysteresis). `blocked` bypasses this entirely (applied immediately).
    private static let hysteresisRequiredSamples = 2
    /// A candidate stops matching *any* state pattern for this long -> demoted back out of the
    /// sampling set (§1.5 demotion conditions).
    private static let demotionGracePeriod: TimeInterval = 30.0

    private enum DwellState {
        case idle
        case matching(bucket: String, count: Int)
    }

    private struct CandidateState {
        let generation: UUID
        var workspaceId: UUID
        let manifest: AgentManifest
        var lastSampledText: String?
        /// Cached result of classifying `lastSampledText`, reused (instead of re-running regex)
        /// on a tick whose freshly-read text is byte-identical to the last one (§1.5 step 2).
        /// Crucially, a cache hit still flows through the *same* hysteresis/demotion bookkeeping
        /// below as a fresh classification would -- a persistently-static idle prompt or
        /// approval box must still accumulate consecutive samples and refresh the demotion
        /// timer, not stall forever just because nothing on screen changed between ticks.
        var lastClassification: AgentManifest.ClassificationResult?
        var dwell: DwellState
        var lastAnyMatchAt: Date
        var lastReportedState: AgentActivityState?
        /// The box behind the last blocked report. The state stays `.blocked` across back-to-back
        /// approval boxes, so a new fingerprint is what re-reports (and re-arms the person-input
        /// gate the person's answer lifted). Nil after any non-blocked sample.
        var lastReportedBlockedFingerprint: Int?
        /// The manifest's `process_names` matched this surface's foreground job. The surface
        /// stays a candidate, reporting idle when no state pattern matches, until that process
        /// exits (`noteForegroundCommands`), instead of demoting after `demotionGracePeriod`.
        var processBacked = false
    }

    private let lock = NSLock()
    private var candidates: [UUID: CandidateState] = [:]
    private let now: @Sendable () -> Date
    private let resolveWorkspace: @MainActor @Sendable (UUID, UUID?) -> Workspace?
    private let timerQueue = DispatchQueue(label: "com.darkroom.programa.agent-screen-detection", qos: .utility)
    private var pollTimer: DispatchSourceTimer?
    private var pollTick: UInt64 = 0

    private static let startLock = NSLock()
    private nonisolated(unsafe) static var started = false

    init(
        now: @escaping @Sendable () -> Date = { Date() },
        resolveWorkspace: @escaping @MainActor @Sendable (UUID, UUID?) -> Workspace? = { surfaceId, workspaceId in
            AppDelegate.shared?.workspaceContainingPanel(panelId: surfaceId, preferredWorkspaceId: workspaceId)?.workspace
        }
    ) {
        self.now = now
        self.resolveWorkspace = resolveWorkspace
    }

    /// Lazily starts (once, process-lifetime) the shared background thread driving both phases.
    /// Safe to call multiple times/from multiple places -- only the first call actually starts
    /// anything. No-op cost when the setting is off: the loop still ticks (cheap sleep + a single
    /// `UserDefaults` read) but never samples or scans (§1.5: "checked once at the top of both
    /// phases... true zero-cost when off").
    func startIfNeeded() {
        Self.startLock.lock()
        defer { Self.startLock.unlock() }
        guard !Self.started else { return }
        Self.started = true
        let timer = DispatchSource.makeTimerSource(queue: timerQueue)
        timer.schedule(
            deadline: .now() + Self.sampleInterval,
            repeating: Self.sampleInterval,
            leeway: .milliseconds(150)
        )
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            guard AgentScreenDetectionSettings.enabled() else {
                self.clearAllCandidates()
                return
            }
            self.sampleCandidatesOnce()
            self.pollTick &+= 1
            if self.pollTick % UInt64(Self.recognitionScanEveryNTicks) == 0 {
                self.runRecognitionScanOnce()
            }
        }
        pollTimer = timer
        timer.resume()
    }

    func clearAllCandidates() {
        lock.lock()
        let removed = candidates
        candidates.removeAll()
        lock.unlock()
        for (surfaceId, candidate) in removed {
            clearInferredState(surfaceId: surfaceId, workspaceId: candidate.workspaceId)
        }
    }

    func promoteCandidate(
        surfaceId: UUID,
        workspaceId: UUID,
        manifest: AgentManifest,
        processBacked: Bool = false
    ) {
        lock.lock()
        if candidates[surfaceId] == nil {
            candidates[surfaceId] = CandidateState(
                generation: UUID(),
                workspaceId: workspaceId,
                manifest: manifest,
                lastSampledText: nil,
                lastClassification: nil,
                dwell: .idle,
                lastAnyMatchAt: now(),
                lastReportedState: processBacked ? .idle : nil,
                lastReportedBlockedFingerprint: nil,
                processBacked: processBacked
            )
        }
        lock.unlock()
    }

    // MARK: - Phase A: recognition by process name

    /// Applies one panel's foreground-job commands (from `PortScanner`'s scan of the terminal's
    /// tty). A command named in a manifest's `recognize.process_names` makes the panel a
    /// process-backed candidate and writes an idle presence at once, so the logo shows for as
    /// long as the process runs; the screen sampler then refines the state. When no command
    /// matches any more, a process-backed candidate and its inferred presence are removed.
    ///
    /// Hooks win: a panel whose presence a hook owns is never promoted. A screen-recognized
    /// candidate of another agent is left alone; a process-backed one of another agent is replaced.
    @MainActor
    func noteForegroundCommands(
        workspaceId: UUID,
        panelId: UUID,
        commands: [String],
        processIDs: [String: pid_t] = [:]
    ) {
        guard AgentScreenDetectionSettings.enabled() else { return }
        lock.lock()
        let existing = candidates[panelId]
        lock.unlock()
        let manifest = AgentProcessRecognition.manifest(
            forCommands: commands,
            in: AgentManifestLoader.shared.allManifests(),
            confirmedAgent: existing?.manifest.agent
        )

        guard let manifest else {
            guard let existing, existing.processBacked else { return }
            lock.lock()
            if candidates[panelId]?.generation == existing.generation { candidates.removeValue(forKey: panelId) }
            lock.unlock()
            if let workspace = resolveWorkspace(panelId, workspaceId),
               workspace.panelAgentStateSources[panelId] == .inferred {
                workspace.clearPanelAgentState(panelId: panelId, source: .inferred)
            }
            return
        }

        guard let workspace = resolveWorkspace(panelId, workspaceId), workspace.panels[panelId] != nil,
              (workspace.panelAgentStateSources[panelId]?.rank ?? AgentStateSource.inferred.rank) < AgentStateSource.hooks.rank
        else { return }
        let pid = AgentProcessRecognition.pid(for: manifest, in: processIDs)
        if let existing {
            if existing.manifest.agent == manifest.agent {
                if !existing.processBacked {
                    lock.lock()
                    candidates[panelId]?.processBacked = true
                    lock.unlock()
                }
                workspace.noteInferredAgentProcess(panelId: panelId, pid: pid)
                return
            }
            // A process-backed candidate belongs to a process that is gone: another agent now
            // has the foreground. A screen-recognized candidate of another agent is left alone.
            guard existing.processBacked else { return }
            lock.lock()
            if candidates[panelId]?.generation == existing.generation { candidates.removeValue(forKey: panelId) }
            lock.unlock()
            if workspace.panelAgentStateSources[panelId] == .inferred {
                workspace.clearPanelAgentState(panelId: panelId, source: .inferred)
            }
        }
        promoteCandidate(surfaceId: panelId, workspaceId: workspaceId, manifest: manifest, processBacked: true)
        workspace.updatePanelAgentState(
            panelId: panelId,
            state: .idle,
            source: .inferred,
            inferredAgent: manifest.agent,
            inferredPid: pid
        )
    }

    private func removeCandidate(surfaceId: UUID, generation: UUID) {
        lock.lock()
        guard let candidate = candidates[surfaceId], candidate.generation == generation else {
            lock.unlock()
            return
        }
        candidates.removeValue(forKey: surfaceId)
        lock.unlock()
        clearInferredState(surfaceId: surfaceId, workspaceId: candidate.workspaceId)
    }

    private func clearInferredState(surfaceId: UUID, workspaceId: UUID) {
        DispatchQueue.main.async {
            self.lock.lock()
            let remainsRemoved = self.candidates[surfaceId] == nil
            self.lock.unlock()
            guard remainsRemoved,
                  let workspace = self.resolveWorkspace(surfaceId, workspaceId),
                  workspace.panels[surfaceId] != nil,
                  workspace.panelAgentStateSources[surfaceId] == .inferred else { return }
            workspace.clearPanelAgentState(panelId: surfaceId, source: .inferred)
        }
    }

    // MARK: - Phase A: recognition (fallback: slow-cadence screen-pattern scan)

    /// Scans every open terminal surface that is neither already a candidate nor already
    /// hooks-owned, checking each loaded manifest's `recognize.screen_patterns`. A single match
    /// promotes that surface into the Phase B candidate set with the matching manifest. One
    /// `v2MainSync` hop total per scan (batched across every surface), never per-surface, keeping
    /// this a coalesced "read a small tail" operation rather than a per-surface poll storm.
    private func runRecognitionScanOnce() {
        let manifests = AgentManifestLoader.shared.allManifests()
        guard !manifests.isEmpty else { return }

        lock.lock()
        let alreadyCandidates = Set(candidates.keys)
        lock.unlock()

        // `AgentScreenDetectionEngine` is a plain nonisolated class (this method runs on the
        // engine's own background thread), so it can't call an @MainActor-isolated method like
        // `TerminalController.v2MainSync` directly -- unlike `v2StartOutputPollLoopIfNeeded`,
        // whose enclosing methods are themselves @MainActor (inherited from the TerminalController
        // class annotation) and get away with a synchronous call because `Thread.detachNewThread`'s
        // closure parameter isn't `@Sendable`, so the compiler treats that closure as still
        // running on the main actor even though `Thread` actually runs it on a background thread.
        // Here there's no such inherited isolation to lean on, so hop over explicitly with a raw
        // `DispatchQueue.main.sync` (a real, actor-agnostic thread hop) and assert the isolation
        // once inside via `MainActor.assumeIsolated` -- the same idiom already used in this
        // codebase for genuinely-off-main-thread-but-runtime-on-main-thread callbacks (see
        // `TerminalWindowPortal.swift`'s NotificationCenter `queue: .main` observers).
        var samples: [(surfaceId: UUID, workspaceId: UUID, text: String)] = []
        DispatchQueue.main.sync {
            MainActor.assumeIsolated {
                // Recognition only promotes new candidates, so it can wait until a window is
                // visible again; skipping it keeps a hidden app from reading every pane's text
                // every few seconds. Phase B keeps sampling existing candidates regardless.
                guard NSApp?.occlusionState.contains(.visible) ?? true else { return }
                guard let contexts = AppDelegate.shared?.mainWindowContexts.values else { return }
                for context in contexts {
                    for workspace in context.tabManager.tabs {
                        for (panelId, panel) in workspace.panels {
                            guard let terminalPanel = panel as? TerminalPanel else { continue }
                            guard !alreadyCandidates.contains(panelId) else { continue }
                            guard (workspace.panelAgentStateSources[panelId]?.rank ?? AgentStateSource.inferred.rank) < AgentStateSource.hooks.rank else { continue }
                            // Viewport only: a full-scrollback read on every tick costs main-thread
                            // time proportional to history size, and detection needs only the tail.
                            guard let text = TerminalController.shared.readTerminalText(
                                terminalPanel: terminalPanel,
                                includeScrollback: false,
                                lineLimit: Self.recognitionTailLineLimit
                            ) else { continue }
                            samples.append((panelId, workspace.id, text))
                        }
                    }
                }
            }
        }

        for sample in samples {
            for manifest in manifests {
                guard manifest.recognizes(text: sample.text) else { continue }
                promoteCandidate(surfaceId: sample.surfaceId, workspaceId: sample.workspaceId, manifest: manifest)
                break
            }
        }
    }

    // MARK: - Phase B: classification sampling

    /// One sampling tick over the current candidate set. For each candidate: a single main-hop
    /// (see `runRecognitionScanOnce`'s doc comment for why this is a raw `DispatchQueue.main.sync`
    /// + `MainActor.assumeIsolated` rather than `TerminalController.v2MainSync`) copies its
    /// current text (and checks it hasn't gone hooks-owned or closed), then all further work --
    /// the identical-text skip, regex classification, hysteresis, and demotion bookkeeping --
    /// happens back on this background thread.
    private func sampleCandidatesOnce() {
        let snapshot: [UUID: CandidateState]
        lock.lock()
        snapshot = candidates
        lock.unlock()
        guard !snapshot.isEmpty else { return }

        enum CandidateReadResult {
            case gone
            case hooksOwned
            case sampled(workspaceId: UUID, text: String?)
        }

        // Batch all candidate viewport reads into a single main-thread hop.
        var results: [UUID: CandidateReadResult] = [:]
        results.reserveCapacity(snapshot.count)
        DispatchQueue.main.sync {
            MainActor.assumeIsolated {
                for surfaceId in snapshot.keys {
                    guard let located = AppDelegate.shared?.locateSurface(surfaceId: surfaceId),
                          let ws = located.tabManager.tabs.first(where: { $0.id == located.workspaceId }),
                          let terminalPanel = ws.panels[surfaceId] as? TerminalPanel else {
                        results[surfaceId] = .gone
                        continue
                    }
                    guard (ws.panelAgentStateSources[surfaceId]?.rank ?? AgentStateSource.inferred.rank) < AgentStateSource.hooks.rank else {
                        results[surfaceId] = .hooksOwned
                        continue
                    }
                    let text = TerminalController.shared.readTerminalText(
                        terminalPanel: terminalPanel,
                        includeScrollback: false,
                        lineLimit: Self.sampleTailLineLimit
                    )
                    results[surfaceId] = .sampled(workspaceId: ws.id, text: text)
                }
            }
        }

        for (surfaceId, candidate) in snapshot {
            switch results[surfaceId] {
            case .gone, .hooksOwned, .none:
                removeCandidate(surfaceId: surfaceId, generation: candidate.generation)
            case .sampled(let workspaceId, let sampledText):
                guard let sampledText else { continue }
                processSample(
                    surfaceId: surfaceId,
                    workspaceId: workspaceId,
                    manifest: candidate.manifest,
                    text: sampledText,
                    expectedGeneration: candidate.generation
                )
            }
        }
    }

    /// Classifies one freshly-read sample against `manifest` and resolves hysteresis. Runs
    /// entirely off-main. Only dispatches to main (to actually mutate `Workspace.panelAgentStates`)
    /// when the resolved state differs from what was last reported for this surface, or when a
    /// different approval box replaces the one last reported blocked.
    ///
    /// Hysteresis counts *sampling ticks*, not distinct text observations: a tick whose text is
    /// byte-identical to the previous one reuses the cached classification (skipping regex work,
    /// §1.5 step 2) but still runs through the exact same bookkeeping below. Without this, a
    /// surface sitting at a static idle prompt or approval box (nothing redraws between ticks)
    /// would classify once, then stall at one matching sample forever, since every subsequent
    /// tick would bail out on the identical-text check before ever incrementing it.
    func processSample(surfaceId: UUID, workspaceId: UUID, manifest: AgentManifest, text: String, expectedGeneration: UUID? = nil) {
        lock.lock()
        guard let candidateForClassification = candidates[surfaceId] else { lock.unlock(); return }
        if let expectedGeneration, candidateForClassification.generation != expectedGeneration {
            lock.unlock()
            return
        }
        let textUnchanged = candidateForClassification.lastSampledText == text
        let cachedClassification = candidateForClassification.lastClassification
        lock.unlock()

        let screenClassification = textUnchanged ? cachedClassification : manifest.classify(text: text)

        lock.lock()
        guard var current = candidates[surfaceId],
              current.generation == candidateForClassification.generation else { lock.unlock(); return }
        current.workspaceId = workspaceId
        current.lastSampledText = text
        current.lastClassification = screenClassification
        // A running recognized process is an idle agent when no state pattern matches.
        let classification = screenClassification ?? (current.processBacked
            ? AgentManifest.ClassificationResult(bucket: "idle", matchedPattern: "process_names")
            : nil)

        var resolvedState: AgentActivityState?
        if let classification {
            current.lastAnyMatchAt = now()
            if classification.bucket == "blocked" {
                // Hysteresis §1.6: blocked applies immediately, no dwell.
                current.dwell = .idle
                resolvedState = .blocked
            } else if let mapped = AgentActivityState(manifestBucket: classification.bucket) {
                let count: Int
                if case let .matching(bucket, previousCount) = current.dwell,
                   bucket == classification.bucket {
                    count = previousCount + 1
                } else {
                    count = 1
                }
                current.dwell = .matching(bucket: classification.bucket, count: count)
                if count >= Self.hysteresisRequiredSamples {
                    resolvedState = mapped
                }
            }
        } else {
            current.dwell = .idle
        }
        let shouldDemote = classification == nil
            && now().timeIntervalSince(current.lastAnyMatchAt) > Self.demotionGracePeriod
        let previousReportedState = current.lastReportedState
        if let resolvedState {
            current.lastReportedState = resolvedState
        }
        let blockedFingerprint = resolvedState == .blocked ? classification?.blockedFingerprint : nil
        let isNewBlockedBox = resolvedState == .blocked && blockedFingerprint != current.lastReportedBlockedFingerprint
        current.lastReportedBlockedFingerprint = blockedFingerprint
        // Demote under the lock that read `processBacked`: a foreground scan promoting this
        // candidate to process-backed must not land between the decision and the removal.
        if shouldDemote {
            candidates.removeValue(forKey: surfaceId)
            lock.unlock()
            clearInferredState(surfaceId: surfaceId, workspaceId: current.workspaceId)
            return
        }
        candidates[surfaceId] = current
        lock.unlock()

        guard let resolvedState, resolvedState != previousReportedState || isNewBlockedBox else { return }

        let generation = current.generation
        DispatchQueue.main.async {
            self.lock.lock()
            let stillCurrent = self.candidates[surfaceId]?.generation == generation
            self.lock.unlock()
            guard stillCurrent,
                  let workspace = self.resolveWorkspace(surfaceId, workspaceId),
                  workspace.panels[surfaceId] != nil else { return }
            workspace.updatePanelAgentState(
                panelId: surfaceId,
                state: resolvedState,
                source: .inferred,
                inferredAgent: manifest.agent,
                // A manifest's blocked bucket matches the agent's approval box.
                promptKind: resolvedState == .blocked ? .permission : nil
            )
        }
    }
}
