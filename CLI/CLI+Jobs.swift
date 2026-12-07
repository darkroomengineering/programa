import Darwin
import Foundation

// Read by the SIGTERM/SIGHUP handler, so it must stay a plain word-sized global.
nonisolated(unsafe) private var trackedChildPid: pid_t = 0

private func forwardTrackedSignal(_ sig: Int32) {
    let pid = trackedChildPid
    if pid > 0 { kill(pid, sig) }
}

extension ProgramaCLI {
    func jobDescriptors() -> [CommandDescriptor] {
        let usage = "programa run-job <name> -- <command> [args...]"
        return [
            CommandDescriptor(
                names: ["run-job"],
                helpLines: ["run-job <name> -- <command> [args...]"],
                argumentContract: .handlerParsed,
                detailedUsage: usage + "\n\n" + String(
                    localized: "cli.runJob.description",
                    defaultValue: "Run a build or test in this terminal and show its result in the sidebar."
                ),
                execute: { ctx in
                    try self.runTrackedCommand(ctx, usage: usage)
                }
            ),
        ]
    }

    private func runTrackedCommand(_ ctx: CommandContext, usage: String) throws {
        let args = ctx.commandArgs
        guard args.count >= 3, args[1] == "--" else {
            throw CLIError(message: usage)
        }
        let env = ProcessInfo.processInfo.environment
        guard let workspaceId = env["PROGRAMA_WORKSPACE_ID"], let surfaceId = env["PROGRAMA_SURFACE_ID"] else {
            throw CLIError(message: String(
                localized: "cli.runJob.terminalRequired", defaultValue: "Run this command from a Programa terminal."
            ))
        }

        var report: [String: Any] = [
            "workspace_id": workspaceId,
            "surface_id": surfaceId,
            "job_id": UUID().uuidString,
            "name": args[0],
            "state": "running",
        ]
        _ = try ctx.client.sendV2(method: V2MethodNames.surfaceReportJob, params: report)

        let result = Self.waitForTrackedCommand(Array(args.dropFirst(2)))
        report.removeValue(forKey: "name")
        report["state"] = result.state
        do {
            _ = try ctx.client.sendV2(method: V2MethodNames.surfaceReportJob, params: report, receiveTimeout: 1)
        } catch {
            let message = String(localized: "cli.runJob.reportFailed", defaultValue: "Could not report the job result.")
            FileHandle.standardError.write(Data("\(message) \(error)\n".utf8))
        }
        if let error = result.error {
            FileHandle.standardError.write(Data("\(args[2]): \(String(cString: strerror(error)))\n".utf8))
        }
        exit(result.exitCode)
    }

    private static func waitForTrackedCommand(_ command: [String]) -> (state: String, exitCode: Int32, error: Int32?) {
        var argv = command.map { strdup($0) }
        defer { argv.forEach { free($0) } }
        guard argv.allSatisfy({ $0 != nil }) else { return ("failed", 126, ENOMEM) }
        argv.append(nil)

        // Keep the child in the foreground process group with the original terminal streams.
        // The wrapper survives terminal interrupts so it can report the child's final status.
        var attributes: posix_spawnattr_t?
        let initError = posix_spawnattr_init(&attributes)
        guard initError == 0 else { return ("failed", 126, initError) }
        defer { posix_spawnattr_destroy(&attributes) }
        var defaults = sigset_t()
        sigemptyset(&defaults)
        sigaddset(&defaults, SIGINT)
        sigaddset(&defaults, SIGQUIT)
        sigaddset(&defaults, SIGTERM)
        sigaddset(&defaults, SIGHUP)
        let signalError = posix_spawnattr_setsigdefault(&attributes, &defaults)
        guard signalError == 0 else { return ("failed", 126, signalError) }
        let flagsError = posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSIGDEF))
        guard flagsError == 0 else { return ("failed", 126, flagsError) }
        signal(SIGINT, SIG_IGN)
        signal(SIGQUIT, SIG_IGN)
        // SIGTERM and SIGHUP go to the child so waitpid returns and the result is still reported.
        signal(SIGTERM, forwardTrackedSignal)
        signal(SIGHUP, forwardTrackedSignal)

        var child: pid_t = 0
        let spawnError = posix_spawnp(&child, command[0], nil, &attributes, &argv, environ)
        guard spawnError == 0 else { return ("failed", spawnError == ENOENT ? 127 : 126, spawnError) }
        trackedChildPid = child

        var status: Int32 = 0
        while waitpid(child, &status, 0) == -1 {
            let waitError = errno
            guard waitError == EINTR else { return ("failed", 126, waitError) }
        }
        trackedChildPid = 0
        // Darwin's wait status stores the terminating signal in the low seven bits.
        let terminatingSignal = status & 0x7f
        if terminatingSignal != 0 { return ("exited", 128 + terminatingSignal, nil) }
        let exitCode = (status >> 8) & 0xff
        return (exitCode == 0 ? "succeeded" : "failed", exitCode, nil)
    }
}
