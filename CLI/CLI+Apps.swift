import AppKit
import Darwin
import Foundation
import Security

enum DarkroomPeer: String, CaseIterable {
    case browsee
    case mesinyer

    var bundleID: String {
        switch self {
        case .browsee: return "com.darkroom.browsee"
        case .mesinyer: return "engineering.darkroom.mesinyer"
        }
    }

    var entryPoints: [(path: String, identifier: String)] {
        switch self {
        case .browsee:
            return ["Contents/Helpers/browsee-mcp", "Contents/MacOS/browsee-mcp"].map { ($0, "browsee-mcp") }
        case .mesinyer:
            return [("Contents/MacOS/Mesinyer", bundleID)]
        }
    }

    struct Installation {
        let url: URL
        let version: String
        let advertisesStatus: Bool
        let entryPoint: URL?
        let verified: Bool

        var runningPIDs: Set<pid_t> {
            Set(NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
                .filter { $0.bundleURL?.resolvingSymlinksInPath() == url && !$0.isTerminated }
                .map(\.processIdentifier))
        }

        fileprivate let bundleID: String
    }

    func installation() -> Installation? {
        let workspace = NSWorkspace.shared
        let preferred = workspace.urlForApplication(withBundleIdentifier: bundleID)
        let alternatives = workspace.urlsForApplications(withBundleIdentifier: bundleID)
        let name = self == .browsee ? "browsee.app" : "Mesinyer.app"
        let standard = [
            URL(fileURLWithPath: "/Applications", isDirectory: true),
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications", isDirectory: true)
        ].map { $0.appendingPathComponent(name, isDirectory: true) }
        let candidates = [preferred].compactMap { $0 } + alternatives + standard
        var checked = Set<URL>()
        var firstIncompatible: Installation?
        for candidate in candidates {
            let url = candidate.resolvingSymlinksInPath().standardizedFileURL
            guard checked.insert(url).inserted,
                  let bundle = Bundle(url: url), bundle.bundleIdentifier == bundleID else { continue }
            let verified = Self.verifiedCode(url, identifier: bundleID)
            let entryPoint = verified ? entryPoints.lazy.compactMap { point -> URL? in
                let original = url.appendingPathComponent(point.path)
                let resolved = original.resolvingSymlinksInPath()
                guard resolved.path == original.path,
                      FileManager.default.isExecutableFile(atPath: resolved.path),
                      Self.verifiedCode(resolved, identifier: point.identifier) else { return nil }
                return resolved
            }.first : nil
            let installation = Installation(
                url: url,
                version: bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "",
                advertisesStatus: bundle.object(forInfoDictionaryKey: "DarkroomAppLinkVersion") as? Int == 1,
                entryPoint: entryPoint,
                verified: verified,
                bundleID: bundleID
            )
            if entryPoint != nil { return installation }
            if firstIncompatible == nil || (firstIncompatible?.verified == false && verified) {
                firstIncompatible = installation
            }
        }
        return firstIncompatible
    }

    private static func verifiedCode(_ url: URL, identifier: String) -> Bool {
        var code: SecStaticCode?
        var requirement: SecRequirement?
        let flags = SecCSFlags(rawValue: 0)
        // Check the code and signed Info.plist. Independently verify the nested executable
        // we invoke, without walking unrelated assets in multi-gigabyte app bundles.
        let validation = SecCSFlags(rawValue: UInt32(kSecCSDoNotValidateResources)).union(.noNetworkAccess)
        let rule = "anchor apple generic and certificate leaf[subject.OU] = \"ZNHHMX2RP6\" and identifier \"\(identifier)\""
        guard SecStaticCodeCreateWithPath(url as CFURL, flags, &code) == errSecSuccess,
              SecRequirementCreateWithString(rule as CFString, flags, &requirement) == errSecSuccess,
              let code, let requirement else { return false }
        return SecStaticCodeCheckValidity(code, validation, requirement) == errSecSuccess
    }

    struct Identity: Codable {
        let contract: Int
        let app: String
        let bundleID: String
        let version: String
        let state: String
        let capabilities: [String]

        enum CodingKeys: String, CodingKey {
            case contract, app, version, state, capabilities
            case bundleID = "bundle_id"
        }
    }

    func status(validateEndpoint: ((Installation) -> Bool)? = nil) -> [String: Any] {
        var record: [String: Any] = [
            "app": rawValue, "bundle_id": bundleID, "present": false, "running": false,
            "state": "not_installed", "access": "unknown", "verified": false, "capabilities": [String]()
        ]
        guard let installed = installation() else { return record }
        record["present"] = true
        record["verified"] = installed.verified
        record["running"] = !installed.runningPIDs.isEmpty
        record["version"] = installed.version
        record["path"] = installed.url.path
        record["state"] = "incompatible"
        guard installed.advertisesStatus, let helper = installed.entryPoint else { return record }
        guard let data = Self.readCommand(helper, arguments: ["--app-link-status"]) else {
            record["state"] = "unavailable"
            return record
        }
        guard let identity = try? JSONDecoder().decode(Identity.self, from: data),
              identity.contract == 1, identity.app == rawValue, identity.bundleID == bundleID,
              ["ready", "not_running", "denied", "disabled", "incompatible"].contains(identity.state) else {
            return record
        }
        if ["ready", "disabled"].contains(identity.state), validateEndpoint?(installed) == false {
            record["state"] = "unavailable"
            return record
        }
        record["state"] = identity.state
        record["capabilities"] = identity.capabilities
        switch identity.state {
        case "ready": record["access"] = "allowed"
        case "denied", "disabled": record["access"] = identity.state
        default: break
        }
        return record
    }

    static func readCommand(_ helper: URL, arguments: [String], byteLimit: Int = 16_384) -> Data? {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = helper
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }

        let fd = pipe.fileHandleForReading.fileDescriptor
        guard fcntl(fd, F_SETFL, O_NONBLOCK) != -1 else {
            kill(process.processIdentifier, SIGKILL)
            return nil
        }
        let deadline = DispatchTime.now().uptimeNanoseconds + 1_000_000_000
        var data = Data()
        var bytes = [UInt8](repeating: 0, count: 4096)
        while DispatchTime.now().uptimeNanoseconds < deadline {
            let count = read(fd, &bytes, bytes.count)
            if count > 0 {
                data.append(contentsOf: bytes.prefix(count))
                if data.count > byteLimit { break }
            } else if count == 0 && !process.isRunning {
                return process.terminationStatus == 0 ? data : nil
            } else if count == 0 || errno == EAGAIN || errno == EINTR {
                usleep(5_000)
            } else {
                break
            }
        }
        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        return nil
    }

    static func execHelper(_ helper: URL, arguments: [String]) throws {
        // The CLI ignores SIGPIPE. Restore the default before replacing the process.
        signal(SIGPIPE, SIG_DFL)
        let argv: [UnsafeMutablePointer<CChar>?] = ([helper.path] + arguments).map { strdup($0) } + [nil]
        execv(helper.path, argv)
        let reason = String(cString: strerror(errno))
        argv.forEach { free($0) }
        throw CLIError(message: "Could not run \(helper.path): \(reason)")
    }
}

extension ProgramaCLI {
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

    func runApps(arguments: [String], jsonOutput: Bool) throws {
        switch arguments.first {
        case "status":
            guard arguments == ["status"] || arguments == ["status", "--json"] else {
                throw CLIError(message: "Usage: programa apps status [--json]")
            }
            let records = DarkroomPeer.allCases.map { peer in
                peer == .browsee
                    ? peer.status { self.browseeReadySocket(installation: $0) != nil }
                    : peer.status()
            }
            if jsonOutput || arguments.contains("--json") {
                let data = try JSONSerialization.data(withJSONObject: ["contract": 1, "apps": records], options: [.sortedKeys, .withoutEscapingSlashes])
                print(String(decoding: data, as: UTF8.self))
            } else {
                for record in records {
                    print("\(record["app"] ?? "") · \(record["state"] ?? "")")
                }
            }
        case "agent-config":
            guard arguments.count == 2 else { throw CLIError(message: "Missing agent client.") }
            try printAppLinkAgentConfig(for: arguments[1])
        case "mcp":
            guard arguments.count == 4, arguments[2] == "--session",
                  let peer = DarkroomPeer(rawValue: arguments[1]),
                  arguments[3].hasPrefix("programa-"), UUID(uuidString: String(arguments[3].dropFirst(9))) != nil else {
                throw CLIError(message: "Usage: programa apps mcp <browsee|mesinyer> --session programa-<surface UUID>")
            }
            if peer == .browsee {
                try runBrowsee(arguments: ["mcp", "--session", arguments[3]])
            } else {
                guard let install = peer.installation(), install.advertisesStatus,
                      let entryPoint = install.entryPoint else {
                    throw CLIError(message: "Mesinyer has no compatible signed MCP executable.")
                }
                try DarkroomPeer.execHelper(entryPoint, arguments: ["-mcp", "--session", arguments[3]])
            }
        default:
            throw CLIError(message: "Usage: programa apps status [--json]")
        }
    }
}
