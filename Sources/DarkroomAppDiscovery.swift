import AppKit
import CoreFoundation
import Darwin
import Foundation
import Security

enum DarkroomPeer: String, CaseIterable, Sendable {
    case browsee
    case mesinyer
    case notetaker

    var title: String {
        switch self {
        case .browsee: return "Browsee"
        case .mesinyer: return "Mesinyer"
        case .notetaker: return "NoteTaker"
        }
    }

    var supportsAgentMCP: Bool { self != .notetaker }

    var bundleID: String {
        switch self {
        case .browsee: return "com.darkroom.browsee"
        case .mesinyer: return "engineering.darkroom.mesinyer"
        case .notetaker: return "engineering.darkroom.NoteTaker"
        }
    }

    var entryPoints: [(path: String, identifier: String)] {
        switch self {
        case .browsee:
            return ["Contents/Helpers/browsee-mcp", "Contents/MacOS/browsee-mcp"].map { ($0, "browsee-mcp") }
        case .mesinyer:
            return [("Contents/MacOS/Mesinyer", bundleID)]
        case .notetaker:
            return [("Contents/MacOS/notetaker-mcp", "notetaker-mcp")]
        }
    }

    struct Installation: Sendable {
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
        let name = self == .browsee ? "browsee.app" : "\(title).app"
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
                advertisesStatus: Self.advertisesStatus(bundle.object(forInfoDictionaryKey: "DarkroomAppLinkVersion")),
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

    static func advertisesStatus(_ value: Any?) -> Bool {
        guard let marker = value as? NSNumber, CFGetTypeID(marker) == CFNumberGetTypeID() else { return false }
        return !CFNumberIsFloatType(marker) && marker == 1
    }

    static func verifiedCode(_ url: URL, identifier: String) -> Bool {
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

    enum State: String, Codable, Sendable {
        case available
        case ready
        case notRunning = "not_running"
        case denied
        case disabled
        case incompatible
        case notInstalled = "not_installed"
        case unavailable
    }

    enum Access: String, Codable, Sendable {
        case unknown, allowed, denied, disabled
    }

    struct Status: Encodable, Sendable {
        let app: String
        let bundleID: String
        let present: Bool
        let verified: Bool
        let running: Bool
        let version: String?
        let path: String?
        var state: State
        var access: Access = .unknown
        var capabilities: [String] = []

        enum CodingKeys: String, CodingKey {
            case app, present, verified, running, version, path, state, access, capabilities
            case bundleID = "bundle_id"
        }
    }

    func status() -> Status {
        status(for: installation())
    }

    func status(for install: Installation?) -> Status {
        var result = Status(
            app: rawValue, bundleID: bundleID, present: install != nil,
            verified: install?.verified ?? false, running: install?.runningPIDs.isEmpty == false,
            version: install?.version, path: install?.url.path, state: install == nil ? .notInstalled : .incompatible)
        guard let install, install.bundleID == bundleID, install.verified, install.advertisesStatus,
              let helper = install.entryPoint else { return result }
        guard let data = Self.runProbe(helper) else {
            result.state = .unavailable
            return result
        }
        guard let identity = try? JSONDecoder().decode(Identity.self, from: data),
              let state = validatedState(for: identity, installedVersion: install.version) else {
            return result
        }
        if self == .browsee, state == .ready || state == .disabled,
           BrowseeSocket.endpoint(pids: install.runningPIDs) == nil {
            result.state = .unavailable
            return result
        }
        result.state = state
        result.capabilities = identity.capabilities
        switch state {
        case .ready: result.access = .allowed
        case .denied: result.access = .denied
        case .disabled: result.access = .disabled
        default: break
        }
        return result
    }

    func validatedState(for identity: Identity, installedVersion: String) -> State? {
        guard identity.contract == 1, identity.app == rawValue, identity.bundleID == bundleID,
              let state = State(rawValue: identity.state), state != .notInstalled, state != .unavailable else {
            return nil
        }
        guard !installedVersion.isEmpty, identity.version == installedVersion else { return nil }
        if self == .notetaker {
            guard state == .available, identity.capabilities.isEmpty else { return nil }
        } else if state == .available || (state == .ready && !identity.capabilities.contains("mcp.stdio")) {
            return nil
        }
        return state
    }

    static func runProbe(_ helper: URL) -> Data? {
        readCommand(
            helper,
            arguments: ["--app-link-status"],
            environment: ["HOME": URL.homeDirectory.path, "PATH": "/usr/bin:/bin"]
        )
    }

    static func readCommand(
        _ helper: URL,
        arguments: [String],
        byteLimit: Int = 16_384,
        environment: [String: String]? = nil
    ) -> Data? {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = helper
        process.arguments = arguments
        if let environment { process.environment = environment }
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

}


enum BrowseeSocket {
    private static let socketRelativePath = "Library/Application Support/browsee/mcp.sock"
    private static let sunPathBytes = 104

    static func endpoint(
        pids: Set<pid_t>?,
        home: String = FileManager.default.homeDirectoryForCurrentUser.path,
        fallbackFolder: String = "/tmp/browsee-\(geteuid())"
    ) -> String? {
        if pids?.isEmpty == true { return nil }
        return probePaths(home: home, fallbackFolder: fallbackFolder).first { accepts($0, pids: pids) }
    }

    /// A trusted-pane key as Browsee issues and accepts it: 64 ASCII hex digits.
    static func isTrustKey(_ key: String) -> Bool {
        key.utf8.count == 64 && key.utf8.allSatisfy { (0x30...0x39).contains($0) || (0x41...0x46).contains($0) || (0x61...0x66).contains($0) }
    }

    /// Overwrites a buffer that held a trust key, with a call the optimizer cannot drop.
    static func erase(_ bytes: inout [UInt8]) {
        bytes.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            _ = memset_s(base, raw.count, 0, raw.count)
        }
    }

    /// The sockets whose answer means browsee runs. A socket path that does not fit `sun_path`
    /// moves to a hashed name in browsee's fallback folder, `/tmp/browsee-<uid>/` (`socket_path`
    /// in browsee-mcp). Only browsee's MCP sockets live there, so any socket in it counts.
    private static func probePaths(home: String, fallbackFolder: String) -> [String] {
        let natural = (home as NSString).appendingPathComponent(socketRelativePath)
        if natural.utf8.count < sunPathBytes { return [natural] }
        return ownedFolderEntries(fallbackFolder)
            .filter { $0.hasSuffix(".sock") }
            .sorted()
            .map { (fallbackFolder as NSString).appendingPathComponent($0) }
    }

    /// The folder's entries, or none unless it is a directory this user owns, as browsee requires.
    private static func ownedFolderEntries(_ folder: String) -> [String] {
        var info = stat()
        guard lstat(folder, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid() else { return [] }
        return (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []
    }

    /// Whether browsee's MCP socket accepts a connection, which is what "running" means. The
    /// probe closes without a session header; browsee drops such a connection.
    private static func accepts(_ path: String, pids: Set<pid_t>?) -> Bool {
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return false }
        defer { Darwin.close(descriptor) }
        guard fcntl(descriptor, F_SETFL, O_NONBLOCK) != -1 else { return false }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { return false }
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.copyBytes(from: bytes)
        }
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) == 0
            }
        }
        guard connected else { return false }
        guard let pids else { return true }
        var pid: pid_t = 0
        var length = socklen_t(MemoryLayout<pid_t>.size)
        return getsockopt(descriptor, SOL_LOCAL, LOCAL_PEERPID, &pid, &length) == 0 && pids.contains(pid)
    }

}
