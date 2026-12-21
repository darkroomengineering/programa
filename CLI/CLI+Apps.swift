import AppKit
import Darwin
import Foundation

private struct AppDiscoveryReport: Encodable {
    let contract = 1
    let apps: [DarkroomPeer.Status]
}

extension ProgramaCLI {
    func execAppLinkHelper(_ helper: URL, arguments: [String]) throws {
        // The CLI ignores SIGPIPE. Restore the default before replacing the process.
        signal(SIGPIPE, SIG_DFL)
        let argv: [UnsafeMutablePointer<CChar>?] = ([helper.path] + arguments).map { strdup($0) } + [nil]
        execv(helper.path, argv)
        let reason = String(cString: strerror(errno))
        argv.forEach { free($0) }
        throw CLIError(message: "Could not run \(helper.path): \(reason)")
    }

    func printAppLinkIdentity() throws {
        let bundleID = "com.darkroom.programa"
        let bundle = resolvedExecutableURL()
            .map { $0.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent() }
            .flatMap { Bundle(url: $0) }
        let state = programaAppLinkState(bundle: bundle, bundleID: bundleID)
        let identity = DarkroomPeer.Identity(
            contract: 1, app: "programa", bundleID: bundleID,
            version: bundle?.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "",
            state: state, capabilities: ["mcp.stdio"])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        print(String(decoding: try encoder.encode(identity), as: UTF8.self))
    }

    private func programaAppLinkState(bundle: Bundle?, bundleID: String) -> String {
        guard let bundle, bundle.bundleIdentifier == bundleID else { return "incompatible" }
        let url = bundle.bundleURL.resolvingSymlinksInPath()
        let pids = Set(NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .filter { $0.bundleURL?.resolvingSymlinksInPath() == url && !$0.isTerminated }
            .map(\.processIdentifier))
        guard !pids.isEmpty else { return "not_running" }
        let client = SocketClient(path: CLISocketPathResolver.defaultSocketPath)
        defer { client.close() }
        do {
            try client.connect()
            guard let pid = client.peerProcessIdentifier(), pids.contains(pid) else { return "incompatible" }
            _ = try client.sendV2(method: "system.ping", receiveTimeout: 0.25)
            return "ready"
        } catch let error as SocketConnectError where error.errnoValue == EACCES || error.errnoValue == EPERM {
            return "denied"
        } catch let error as SocketConnectError where error.isTransient {
            return "not_running"
        } catch let error as CLIError where error.message.hasPrefix("auth_required:") || error.message.hasPrefix("ERROR: Access denied") {
            return "denied"
        } catch {
            return "incompatible"
        }
    }

    func runApps(arguments: [String], jsonOutput: Bool, socketPath: () -> String, explicitPassword: String?) throws {
        switch arguments.first {
        case "status":
            guard arguments == ["status"] || arguments == ["status", "--json"] else {
                throw CLIError(message: "Usage: programa apps status [--json]")
            }
            let records = DarkroomPeer.allCases.map { $0.status() }
            if jsonOutput || arguments.contains("--json") {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
                print(String(decoding: try encoder.encode(AppDiscoveryReport(apps: records)), as: UTF8.self))
            } else {
                for record in records { print("\(record.app) · \(record.state.rawValue)") }
            }
        case "agent-config":
            guard arguments.count == 2 else { throw CLIError(message: "Missing agent client.") }
            try printAppLinkAgentConfig(for: arguments[1])
        case "mcp":
            guard arguments.count == 4, arguments[2] == "--session",
                  let peer = DarkroomPeer(rawValue: arguments[1]), peer.supportsAgentMCP,
                  arguments[3].hasPrefix("programa-"), UUID(uuidString: String(arguments[3].dropFirst(9))) != nil else {
                throw CLIError(message: "Usage: programa apps mcp <browsee|mesinyer> --session programa-<surface UUID>")
            }
            if peer == .browsee {
                try runBrowsee(arguments: ["mcp", "--session", arguments[3]], socketPath: socketPath, explicitPassword: explicitPassword)
            } else {
                guard let install = peer.installation(), install.advertisesStatus,
                      let entryPoint = install.entryPoint else {
                    throw CLIError(message: "Mesinyer has no compatible signed MCP executable.")
                }
                try execAppLinkHelper(entryPoint, arguments: ["-mcp", "--session", arguments[3]])
            }
        default:
            throw CLIError(message: "Usage: programa apps status [--json]")
        }
    }
}
