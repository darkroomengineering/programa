import Foundation
import XCTest

#if canImport(Programa_DEV)
@testable import Programa_DEV
#elseif canImport(Programa)
@testable import Programa
#endif

final class EngineAccountLaunchTests: XCTestCase {
    private let baseNow: Int64 = 1_797_053_050_000
    private let syntheticKey = Data("0123456789abcdef0123456789abcdef".utf8)

    private func makeReport(
        profile: String = "approved-cloud",
        revision: String = "rev-synth-1",
        asOf: Int64? = nil,
        expiresAt: Int64? = nil,
        observedAt: Int64? = nil,
        performance: Bool = false,
        outcome: String = "review",
        account: String = "current",
        directorHarness: String = "codex",
        directorModel: String = "gpt-6.3-astra",
        directorPool: String = "codex",
        performanceHarness: String = "agy",
        performanceModel: String = "gemini-4-neon-high",
        performancePool: String = "agy-gemini"
    ) throws -> EngineRecommendation {
        let reportAsOf = asOf ?? baseNow
        let reportExpiry = expiresAt ?? (reportAsOf + 3_600_000)
        let obs = observedAt ?? (reportAsOf - 5_000)
        let cap = (reportAsOf - obs > EngineRecommendation.freshness) ? "stale" : "fresh"
        var options: [[String: Any]] = [
            [
                "stage": "director",
                "harness": directorHarness,
                "model": directorModel,
                "account": account,
                "pool": directorPool,
                "status": "selected",
                "capacity": cap,
                "observedAt": obs,
                "remaining": 72.0,
            ],
        ]
        if performance {
            options.append([
                "stage": "performance",
                "harness": performanceHarness,
                "model": performanceModel,
                "account": account,
                "pool": performancePool,
                "status": "selected",
                "capacity": cap,
                "observedAt": obs,
                "remaining": 64.0,
            ])
        }
        let payload: [String: Any] = [
            "version": 1,
            "project": "synthetic-project",
            "revision": revision,
            "profile": profile,
            "asOf": reportAsOf,
            "expiresAt": reportExpiry,
            "performance": performance,
            "outcome": outcome,
            "options": options,
            "blocked": [],
        ]
        let bytes = try JSONSerialization.data(withJSONObject: payload, options: [])
        return try XCTUnwrap(EngineRecommendation.parse(bytes, now: max(baseNow, reportAsOf)))
    }

    private func syntheticEvidence(
        harness: String,
        syntheticUser: String,
        observedAt: Int64,
        executablePath: String? = nil
    ) -> EngineAccountEvidence {
        let fp = EngineAccountProbe.fingerprint(
            harness: harness,
            fields: ["accountId": syntheticUser],
            key: syntheticKey
        )!
        let resolvedPath = executablePath ?? "/usr/local/bin/\(harness)"
        return .verified(harness: harness, fingerprint: fp, observedAt: observedAt, executablePath: resolvedPath)
    }

    // MARK: - 1. Account Identity Mismatch Refusal Without Dispatch

    func testAccountIdentityMismatchRefusesWithoutDispatch() throws {
        let report = try makeReport()
        let confirmed = try EngineConfirmedLauncher.confirmAndBind(
            report: report,
            at: baseNow,
            probe: { harness in
                self.syntheticEvidence(harness: harness, syntheticUser: "synth-user-a", observedAt: self.baseNow)
            }
        ).get()
        let seat = try XCTUnwrap(confirmed.handoff.seats.first)
        XCTAssertNotNil(confirmed.primaryBinding)
        XCTAssertNil(confirmed.launchBlockedReason)

        var dispatchCount = 0
        let launchTime = baseNow + 2_000
        let result = EngineConfirmedLauncher.launch(
            report: report,
            handoff: confirmed.handoff,
            seat: seat,
            confirmedBinding: confirmed.primaryBinding,
            now: launchTime,
            probe: { harness in
                // Signed-in account switched between confirmation and launch.
                self.syntheticEvidence(harness: harness, syntheticUser: "synth-user-b", observedAt: launchTime)
            },
            dispatch: { _ in
                dispatchCount += 1
                return true
            }
        )

        XCTAssertEqual(result, .failure(.accountIdentityMismatch(harness: "codex")))
        XCTAssertEqual(dispatchCount, 0)
    }

    func testBindingFromDifferentHarnessRefusesWithoutDispatch() throws {
        let report = try makeReport(directorHarness: "codex", directorModel: "gpt-6.3-astra", directorPool: "codex")
        let handoff = try XCTUnwrap(report.confirmSelection(at: baseNow))
        let seat = try XCTUnwrap(handoff.seats.first)
        let wrongHarnessBinding = EngineAccountBinding(
            harness: "claude",
            fingerprint: EngineAccountProbe.fingerprint(harness: "claude", fields: ["accountId": "synth-a"], key: syntheticKey)!,
            observedAt: baseNow,
            executablePath: "/usr/local/bin/claude"
        )

        var dispatchCount = 0
        let result = EngineConfirmedLauncher.launch(
            report: report,
            handoff: handoff,
            seat: seat,
            confirmedBinding: wrongHarnessBinding,
            now: baseNow,
            probe: { harness in
                self.syntheticEvidence(harness: harness, syntheticUser: "synth-a", observedAt: self.baseNow)
            },
            dispatch: { _ in
                dispatchCount += 1
                return true
            }
        )

        XCTAssertEqual(result, .failure(.accountIdentityMismatch(harness: "codex")))
        XCTAssertEqual(dispatchCount, 0)
    }

    // MARK: - 2. Executable Availability vs Account Identity Distinction

    func testDistinguishesNotInstalledFromUnauthenticatedAndUnverifiableWithoutDispatch() throws {
        let report = try makeReport(directorHarness: "claude", directorModel: "claude-opus-5-5", directorPool: "claude")
        let confirmed = try EngineConfirmedLauncher.confirmAndBind(
            report: report,
            at: baseNow,
            probe: { harness in
                self.syntheticEvidence(harness: harness, syntheticUser: "synth-claude-1", observedAt: self.baseNow)
            }
        ).get()
        let seat = try XCTUnwrap(confirmed.handoff.seats.first)

        let cases: [(EngineAccountEvidence, EngineLaunchRefusal)] = [
            (.notInstalled(harness: "claude"), .notInstalled(harness: "claude")),
            (.unauthenticated(harness: "claude"), .unauthenticated(harness: "claude")),
            (.unverifiable(harness: "claude"), .unverifiableAccount(harness: "claude")),
        ]

        for (evidence, expectedRefusal) in cases {
            var dispatchCount = 0
            let result = EngineConfirmedLauncher.launch(
                report: report,
                handoff: confirmed.handoff,
                seat: seat,
                confirmedBinding: confirmed.primaryBinding,
                now: baseNow + 1_000,
                probe: { _ in evidence },
                dispatch: { _ in
                    dispatchCount += 1
                    return true
                }
            )
            XCTAssertEqual(result, .failure(expectedRefusal))
            XCTAssertEqual(dispatchCount, 0)
        }
    }

    func testConfirmAndBindKeepsHandoffSummaryButBlocksLaunchWhenAccountUnverifiable() throws {
        let report = try makeReport()
        let outcome = try EngineConfirmedLauncher.confirmAndBind(
            report: report,
            at: baseNow,
            probe: { .unverifiable(harness: $0) }
        ).get()

        XCTAssertNil(outcome.primaryBinding)
        XCTAssertEqual(outcome.launchBlockedReason, .unverifiableAccount(harness: "codex"))
        XCTAssertEqual(outcome.handoff.allowSilentFallback, false)

        var dispatchCount = 0
        let launchResult = EngineConfirmedLauncher.launch(
            report: report,
            handoff: outcome.handoff,
            seat: outcome.handoff.seats[0],
            confirmedBinding: outcome.primaryBinding,
            now: baseNow,
            probe: { self.syntheticEvidence(harness: $0, syntheticUser: "synth-a", observedAt: self.baseNow) },
            dispatch: { _ in
                dispatchCount += 1
                return true
            }
        )
        XCTAssertEqual(launchResult, .failure(.unverifiableAccount(harness: "codex")))
        XCTAssertEqual(dispatchCount, 0)
    }

    // MARK: - 3. Stale Policy, Stale Quota, Expired Policy, and Stale Account Evidence

    func testStaleQuotaReadingAtLaunchRefusesWithoutDispatch() throws {
        // Observed 599_000 ms before baseNow: fresh at confirmation, stale 1_001 ms later.
        let report = try makeReport(observedAt: baseNow - 599_000)
        let confirmed = try EngineConfirmedLauncher.confirmAndBind(
            report: report,
            at: baseNow,
            probe: { self.syntheticEvidence(harness: $0, syntheticUser: "synth-a", observedAt: self.baseNow) }
        ).get()

        var dispatchCount = 0
        var probeCount = 0
        let staleLaunchTime = baseNow + 1_001
        let result = EngineConfirmedLauncher.launch(
            report: report,
            handoff: confirmed.handoff,
            seat: confirmed.handoff.seats[0],
            confirmedBinding: confirmed.primaryBinding,
            now: staleLaunchTime,
            probe: { harness in
                probeCount += 1
                return self.syntheticEvidence(harness: harness, syntheticUser: "synth-a", observedAt: staleLaunchTime)
            },
            dispatch: { _ in
                dispatchCount += 1
                return true
            }
        )

        XCTAssertEqual(result, .failure(.stalePolicyOrReading))
        XCTAssertEqual(dispatchCount, 0)
        XCTAssertEqual(probeCount, 0, "Stale policy/reading must fail before probing or dispatching")
    }

    func testExpiredPolicyAtLaunchRefusesWithoutDispatch() throws {
        let report = try makeReport(expiresAt: baseNow + 5_000)
        let confirmed = try EngineConfirmedLauncher.confirmAndBind(
            report: report,
            at: baseNow,
            probe: { self.syntheticEvidence(harness: $0, syntheticUser: "synth-a", observedAt: self.baseNow) }
        ).get()

        var dispatchCount = 0
        let expiredTime = baseNow + 5_000
        let result = EngineConfirmedLauncher.launch(
            report: report,
            handoff: confirmed.handoff,
            seat: confirmed.handoff.seats[0],
            confirmedBinding: confirmed.primaryBinding,
            now: expiredTime,
            probe: { self.syntheticEvidence(harness: $0, syntheticUser: "synth-a", observedAt: expiredTime) },
            dispatch: { _ in
                dispatchCount += 1
                return true
            }
        )

        XCTAssertEqual(result, .failure(.expiredPolicy))
        XCTAssertEqual(dispatchCount, 0)
    }

    func testOldReportAtConfirmAndLaunchRefusesWithoutDispatch() throws {
        let report = try makeReport()
        let oldTime = baseNow + EngineRecommendation.freshness + 1
        let confirmResult = EngineConfirmedLauncher.confirmAndBind(
            report: report,
            at: oldTime,
            probe: { self.syntheticEvidence(harness: $0, syntheticUser: "synth-a", observedAt: oldTime) }
        )
        XCTAssertEqual(confirmResult, .failure(.stalePolicyOrReading))
    }

    func testStaleOrFutureSkewedAccountEvidenceRefusesWithoutDispatch() throws {
        let report = try makeReport()
        let confirmed = try EngineConfirmedLauncher.confirmAndBind(
            report: report,
            at: baseNow,
            probe: { self.syntheticEvidence(harness: $0, syntheticUser: "synth-a", observedAt: self.baseNow) }
        ).get()

        let launchTime = baseNow + 20_000
        for badObservedAt in [
            launchTime - EngineAccountProbe.evidenceFreshnessMs - 1,
            launchTime + EngineAccountProbe.evidenceMaxFutureSkewMs + 1,
        ] {
            var dispatchCount = 0
            let result = EngineConfirmedLauncher.launch(
                report: report,
                handoff: confirmed.handoff,
                seat: confirmed.handoff.seats[0],
                confirmedBinding: confirmed.primaryBinding,
                now: launchTime,
                probe: { self.syntheticEvidence(harness: $0, syntheticUser: "synth-a", observedAt: badObservedAt) },
                dispatch: { _ in
                    dispatchCount += 1
                    return true
                }
            )
            XCTAssertEqual(result, .failure(.staleAccountEvidence(harness: "codex")))
            XCTAssertEqual(dispatchCount, 0)
        }
    }

    // MARK: - 4. Fallback Refusal, Tampered Handoff, Preview-Only, and Dual-Stage Atomicity

    func testSilentFallbackTamperingRefusesWithoutDispatch() throws {
        let report = try makeReport()
        let confirmed = try EngineConfirmedLauncher.confirmAndBind(
            report: report,
            at: baseNow,
            probe: { self.syntheticEvidence(harness: $0, syntheticUser: "synth-a", observedAt: self.baseNow) }
        ).get()
        let tampered = EngineRecommendation.LaunchHandoff(
            version: confirmed.handoff.version,
            project: confirmed.handoff.project,
            policyProfile: confirmed.handoff.policyProfile,
            recommendationRevision: confirmed.handoff.recommendationRevision,
            outcome: confirmed.handoff.outcome,
            asOf: confirmed.handoff.asOf,
            expiresAt: confirmed.handoff.expiresAt,
            confirmedAt: confirmed.handoff.confirmedAt,
            allowSilentFallback: true,
            seats: confirmed.handoff.seats
        )

        var dispatchCount = 0
        let result = EngineConfirmedLauncher.launch(
            report: report,
            handoff: tampered,
            seat: tampered.seats[0],
            confirmedBinding: confirmed.primaryBinding,
            now: baseNow,
            probe: { self.syntheticEvidence(harness: $0, syntheticUser: "synth-a", observedAt: self.baseNow) },
            dispatch: { _ in
                dispatchCount += 1
                return true
            }
        )
        XCTAssertEqual(result, .failure(.silentFallbackForbidden))
        XCTAssertEqual(dispatchCount, 0)
    }

    func testPolicyRevisionChangeBetweenConfirmAndLaunchRefusesWithoutDispatch() throws {
        let original = try makeReport(revision: "rev-synth-1")
        let updated = try makeReport(revision: "rev-synth-2")
        let confirmed = try EngineConfirmedLauncher.confirmAndBind(
            report: original,
            at: baseNow,
            probe: { self.syntheticEvidence(harness: $0, syntheticUser: "synth-a", observedAt: self.baseNow) }
        ).get()

        var dispatchCount = 0
        let result = EngineConfirmedLauncher.launch(
            report: updated,
            handoff: confirmed.handoff,
            seat: confirmed.handoff.seats[0],
            confirmedBinding: confirmed.primaryBinding,
            now: baseNow,
            probe: { self.syntheticEvidence(harness: $0, syntheticUser: "synth-a", observedAt: self.baseNow) },
            dispatch: { _ in
                dispatchCount += 1
                return true
            }
        )
        XCTAssertEqual(result, .failure(.invalidHandoff))
        XCTAssertEqual(dispatchCount, 0)
    }

    func testPreviewOnlySeatsRefuseLaunchWithoutProbingOrDispatch() throws {
        let namedReport = try makeReport(outcome: "preview-only", account: "synthetic-named-acct")
        let restrictedReport = try makeReport(profile: "restricted", outcome: "preview-only", account: "current")
        let localReport = try makeReport(revision: "local-preview")

        for report in [namedReport, restrictedReport, localReport] {
            var probeCount = 0
            let outcome = try EngineConfirmedLauncher.confirmAndBind(
                report: report,
                at: baseNow,
                probe: { harness in
                    probeCount += 1
                    return self.syntheticEvidence(harness: harness, syntheticUser: "synth-a", observedAt: self.baseNow)
                }
            ).get()
            XCTAssertEqual(probeCount, 0)
            XCTAssertNil(outcome.primaryBinding)
            XCTAssertEqual(outcome.launchBlockedReason, .previewOnlySeatBlocked)
            XCTAssertEqual(outcome.handoff.outcome, .previewOnly)
            XCTAssertNotNil(outcome.handoff.formattedJSON())

            var dispatchCount = 0
            let launchResult = EngineConfirmedLauncher.launch(
                report: report,
                handoff: outcome.handoff,
                seat: outcome.handoff.seats[0],
                confirmedBinding: EngineAccountBinding(
                    harness: "codex",
                    fingerprint: "abc",
                    observedAt: baseNow,
                    executablePath: "/usr/local/bin/codex"
                ),
                now: baseNow,
                probe: { self.syntheticEvidence(harness: $0, syntheticUser: "synth-a", observedAt: self.baseNow) },
                dispatch: { _ in
                    dispatchCount += 1
                    return true
                }
            )
            XCTAssertEqual(launchResult, .failure(.previewOnlySeatBlocked))
            XCTAssertEqual(dispatchCount, 0)
        }
    }

    func testDualStageLaunchRefusesAllSeatsAtomicallyWhenSecondSeatAccountChanges() throws {
        let report = try makeReport(performance: true)
        let confirmed = try EngineConfirmedLauncher.confirmAndBind(
            report: report,
            at: baseNow,
            probe: { harness in
                self.syntheticEvidence(harness: harness, syntheticUser: "synth-\(harness)-1", observedAt: self.baseNow)
            }
        ).get()
        XCTAssertEqual(confirmed.bindings.count, 2)

        var dispatchCount = 0
        let launchTime = baseNow + 1_000
        let result = EngineConfirmedLauncher.launchAllSeats(
            report: report,
            handoff: confirmed.handoff,
            confirmedBindings: confirmed.bindings,
            now: launchTime,
            probe: { harness in
                // Director matches, performance switched account -> must dispatch ZERO seats.
                let user = harness == "codex" ? "synth-codex-1" : "synth-agy-switched"
                return self.syntheticEvidence(harness: harness, syntheticUser: user, observedAt: launchTime)
            },
            dispatch: { _ in
                dispatchCount += 1
                return true
            }
        )

        XCTAssertEqual(result, .failure(.accountIdentityMismatch(harness: "agy")))
        XCTAssertEqual(dispatchCount, 0)
    }

    // MARK: - 5. Happy Path Verified Dispatch

    func testMatchingAccountIdentityAndFreshPolicyDispatchesExactConfirmedSeat() throws {
        let report = try makeReport()
        let confirmed = try EngineConfirmedLauncher.confirmAndBind(
            report: report,
            at: baseNow,
            probe: { self.syntheticEvidence(harness: $0, syntheticUser: "synth-user-ok", observedAt: self.baseNow) }
        ).get()
        XCTAssertNil(confirmed.launchBlockedReason)

        var dispatched: [EngineVerifiedLaunchCommand] = []
        let launchTime = baseNow + 25_000 // >10s after confirm, but fresh pre-launch probe at launchTime succeeds.
        let result = EngineConfirmedLauncher.launch(
            report: report,
            handoff: confirmed.handoff,
            seat: confirmed.handoff.seats[0],
            confirmedBinding: confirmed.primaryBinding,
            now: launchTime,
            probe: { self.syntheticEvidence(harness: $0, syntheticUser: "synth-user-ok", observedAt: launchTime) },
            dispatch: { cmd in
                dispatched.append(cmd)
                return true
            }
        )

        let command = try result.get()
        XCTAssertEqual(dispatched.count, 1)
        XCTAssertEqual(dispatched[0], command)
        XCTAssertEqual(command.harness, "codex")
        XCTAssertEqual(command.model, "gpt-6.3-astra")
        XCTAssertEqual(command.command, "codex")
        XCTAssertEqual(command.executablePath, "/usr/local/bin/codex")
        XCTAssertTrue(command.shellInvocation.hasPrefix("env -u ANTHROPIC_API_KEY -u OPENAI_API_KEY "))
        XCTAssertTrue(command.shellInvocation.hasSuffix("'/usr/local/bin/codex'"))
        XCTAssertEqual(command.expectedAccount, "current")
        XCTAssertEqual(command.recommendationRevision, "rev-synth-1")
        XCTAssertEqual(command.policyProfile, "approved-cloud")
    }

    func testExecutablePathSwapAndUnsafePathRefuseWithoutDispatch() throws {
        let report = try makeReport()
        let confirmed = try EngineConfirmedLauncher.confirmAndBind(
            report: report,
            at: baseNow,
            probe: { self.syntheticEvidence(harness: $0, syntheticUser: "synth-user-ok", observedAt: self.baseNow, executablePath: "/opt/homebrew/bin/codex") }
        ).get()

        var dispatchCount = 0
        let swapped = EngineConfirmedLauncher.launch(
            report: report,
            handoff: confirmed.handoff,
            seat: confirmed.handoff.seats[0],
            confirmedBinding: confirmed.primaryBinding,
            now: baseNow + 1_000,
            probe: { self.syntheticEvidence(harness: $0, syntheticUser: "synth-user-ok", observedAt: self.baseNow + 1_000, executablePath: "/tmp/other/codex") },
            dispatch: { _ in
                dispatchCount += 1
                return true
            }
        )
        XCTAssertEqual(swapped, .failure(.accountIdentityMismatch(harness: "codex")))
        XCTAssertEqual(dispatchCount, 0)

        XCTAssertNil(EngineAccountProbe.shellInvocation(executablePath: "/usr/local/bin/bash", expectedCommand: "codex"))
        XCTAssertNil(EngineAccountProbe.shellInvocation(executablePath: "relative/codex", expectedCommand: "codex"))
        XCTAssertNil(EngineAccountProbe.shellInvocation(executablePath: "/tmp/a\n/codex", expectedCommand: "codex"))
    }

    func testSequentialSlowProbesAndDelayedMainActorDispatchClockChecks() throws {
        let report = try makeReport(performance: true)
        var currentTime = baseNow
        let confirmed = try EngineConfirmedLauncher.confirmAndBind(
            report: report,
            clock: { currentTime },
            probe: { harness in
                // Each sequential probe takes 4 seconds (8 seconds total > 5s skew if sampled up front).
                currentTime += 4_000
                return self.syntheticEvidence(harness: harness, syntheticUser: "synth-\(harness)", observedAt: currentTime)
            }
        ).get()
        XCTAssertEqual(confirmed.bindings.count, 2)
        XCTAssertNil(confirmed.launchBlockedReason)

        let seat = confirmed.handoff.seats[0]
        let verified = try EngineConfirmedLauncher.launch(
            report: report,
            handoff: confirmed.handoff,
            seat: seat,
            confirmedBinding: confirmed.bindings[seat.stage],
            clock: { currentTime },
            probe: { harness in
                currentTime += 1_000
                return self.syntheticEvidence(harness: harness, syntheticUser: "synth-\(harness)", observedAt: currentTime)
            },
            dispatch: { _ in true }
        ).get()

        XCTAssertNil(EngineConfirmedLauncher.validateAtDispatch(verified, report: report, handoff: confirmed.handoff, now: currentTime))
        // If hopping to main actor delays dispatch past the 10s evidence freshness window, fail closed.
        XCTAssertEqual(
            EngineConfirmedLauncher.validateAtDispatch(
                verified,
                report: report,
                handoff: confirmed.handoff,
                now: currentTime + EngineAccountProbe.evidenceFreshnessMs + 1
            ),
            .staleAccountEvidence(harness: "codex")
        )
    }

    // MARK: - 6. Provider Probe Parser Parity & Zero Identifier Leakage

    func testClaudeStatusParserMatchesEngineContractAndDoesNotLeakIdentifiers() {
        let verifiedA = EngineAccountProbe.parseClaudeStatus(
            stdout: #"{"loggedIn":true,"email":"alpha@example.invalid","orgId":"org-1"}"#,
            exitCode: 0,
            key: syntheticKey,
            now: baseNow
        )
        let verifiedB = EngineAccountProbe.parseClaudeStatus(
            stdout: #"{"loggedIn":true,"email":"beta@example.invalid","orgId":"org-1"}"#,
            exitCode: 0,
            key: syntheticKey,
            now: baseNow
        )
        guard case .verified("claude", let fpA, _, _) = verifiedA,
              case .verified("claude", let fpB, _, _) = verifiedB else {
            return XCTFail("Expected verified Claude evidence")
        }
        XCTAssertNotEqual(fpA, fpB)
        XCTAssertFalse(fpA.contains("alpha@example.invalid"))

        // Org-only without per-user identifier must be unverifiable.
        XCTAssertEqual(
            EngineAccountProbe.parseClaudeStatus(
                stdout: #"{"loggedIn":true,"orgId":"org-1"}"#,
                exitCode: 0,
                key: syntheticKey,
                now: baseNow
            ),
            .unverifiable(harness: "claude")
        )
        // Signed-out.
        XCTAssertEqual(
            EngineAccountProbe.parseClaudeStatus(
                stdout: #"{"loggedIn":false}"#,
                exitCode: 0,
                key: syntheticKey,
                now: baseNow
            ),
            .unauthenticated(harness: "claude")
        )
        // Non-zero exit even with loggedIn: true must be unverifiable.
        XCTAssertEqual(
            EngineAccountProbe.parseClaudeStatus(
                stdout: #"{"loggedIn":true,"email":"alpha@example.invalid"}"#,
                exitCode: 1,
                key: syntheticKey,
                now: baseNow
            ),
            .unverifiable(harness: "claude")
        )
    }

    private func runCodexServer(reply: String?, timeout: TimeInterval = 3) throws -> EngineAccountEvidence {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let executable = directory.appendingPathComponent("codex")
        // Keep stdout open until the client disconnects, just like the app-server.
        let script = #"""
        #!/bin/sh
        set -eu
        test "$1" = app-server
        IFS= read -r initialize
        printf '%s\n' '{"jsonrpc":"2.0","id":0,"result":{}}'
        IFS= read -r initialized
        IFS= read -r request
        \#(reply.map { "printf '%s\\n' '\($0)'" } ?? ":")
        IFS= read -r done
        """#
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        return EngineAccountProbe(sessionKey: syntheticKey).probeCodex(
            executable: executable, timeout: timeout, now: { self.baseNow }
        )
    }

    func testCodexProbeReadsShortRepliesBeforeServerClosesOutput() throws {
        let evidence = try runCodexServer(
            reply: #"{"jsonrpc":"2.0","id":1,"result":{"account":{"email":"codex-a@example.invalid"}}}"#
        )
        guard case .verified("codex", _, baseNow, _) = evidence else {
            return XCTFail("Expected account verification before EOF")
        }
    }

    func testCodexProbeReportsSignedOutBeforeServerClosesOutput() throws {
        let evidence = try runCodexServer(reply: #"{"jsonrpc":"2.0","id":1,"result":{"account":null}}"#)
        XCTAssertEqual(evidence, .unauthenticated(harness: "codex"))
    }

    func testCodexProbeRefusesWhenServerDoesNotReply() throws {
        XCTAssertEqual(try runCodexServer(reply: nil, timeout: 0.3), .unverifiable(harness: "codex"))
    }

    func testCodexAndAgyParsersEnforceUserIdentityAndDistinguishSignedOut() {
        let codexSignedOut = EngineAccountProbe.parseCodexAccountResponse(
            message: ["jsonrpc": "2.0", "id": 1, "result": ["account": NSNull()]],
            key: syntheticKey,
            now: baseNow
        )
        XCTAssertEqual(codexSignedOut, .unauthenticated(harness: "codex"))

        let codexOrgOnly = EngineAccountProbe.parseCodexAccountResponse(
            message: ["jsonrpc": "2.0", "id": 1, "result": ["account": ["orgId": "org-only"]]],
            key: syntheticKey,
            now: baseNow
        )
        XCTAssertEqual(codexOrgOnly, .unverifiable(harness: "codex"))

        let codexVerified = EngineAccountProbe.parseCodexAccountResponse(
            message: ["jsonrpc": "2.0", "id": 1, "result": ["account": ["email": "codex-a@example.invalid", "planType": "pro"]]],
            key: syntheticKey,
            now: baseNow
        )
        if case .verified("codex", let fp, _, _) = codexVerified {
            XCTAssertFalse(fp.contains("codex-a@example.invalid"))
        } else {
            XCTFail("Expected verified Codex evidence")
        }

        // Generic "Logged in" without per-user ID must be unverifiable.
        XCTAssertEqual(
            EngineAccountProbe.parseAgyStatus(stdout: "Logged in\n", stderr: "", exitCode: 0, key: syntheticKey, now: baseNow),
            .unverifiable(harness: "agy")
        )
        // Negated status phrasing with an email line must NEVER verify.
        XCTAssertEqual(
            EngineAccountProbe.parseAgyStatus(
                stdout: "Status: not yet authenticated\nEmail: agy-user@example.invalid\n",
                stderr: "",
                exitCode: 0,
                key: syntheticKey,
                now: baseNow
            ),
            .unauthenticated(harness: "agy")
        )
        XCTAssertEqual(
            EngineAccountProbe.parseAgyStatus(stdout: "Not logged in\n", stderr: "", exitCode: 1, key: syntheticKey, now: baseNow),
            .unauthenticated(harness: "agy")
        )
        let agyVerified = EngineAccountProbe.parseAgyStatus(
            stdout: "Status: logged in\nLogged in as: agy-user@example.invalid\n",
            stderr: "",
            exitCode: 0,
            key: syntheticKey,
            now: baseNow
        )
        if case .verified("agy", let fp, _, _) = agyVerified {
            XCTAssertFalse(fp.contains("agy-user@example.invalid"))
        } else {
            XCTFail("Expected verified AGY evidence")
        }
    }
}
