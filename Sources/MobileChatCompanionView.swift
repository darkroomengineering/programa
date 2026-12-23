import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import CryptoKit
import Darwin
import SwiftUI

// A crash cannot leave yesterday's clean exit valid. Consume the receipt under a
// process lock before starting the host, even if a later defaults write fails.
private final class MobileAccessSession {
    let id = UUID()
    private let descriptor: Int32
    private let previous: Previous

    private enum Previous {
        case firstLaunch
        case interrupted
        case clean(Data)
    }

    static func directory(for bundleID: String?) -> URL? {
        guard let bundleID, !bundleID.isEmpty, !bundleID.contains("/"),
              let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return nil }
        return support.appendingPathComponent("programa/companion", isDirectory: true)
            .appendingPathComponent(bundleID, isDirectory: true)
            .appendingPathComponent("access", isDirectory: true)
    }

    init?(directory: URL, synchronize: () -> Bool) {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        } catch { return nil }
        let dir = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dir >= 0 else { return nil }
        defer { close(dir) }
        var info = stat()
        guard fstat(dir, &info) == 0, info.st_uid == getuid(), info.st_mode & 0o7777 == 0o700 else { return nil }

        // Keep the inode between sessions so two Mac processes can't both own it.
        let flags = O_RDWR | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW
        var file = openat(dir, "session", flags | O_CREAT | O_EXCL, 0o600)
        let first = file >= 0
        if !first && errno == EEXIST { file = openat(dir, "session", flags) }
        guard file >= 0 else { return nil }
        var claimed = false
        defer { if !claimed { close(file) } }
        guard flock(file, LOCK_EX | LOCK_NB) == 0, fstat(file, &info) == 0,
              info.st_uid == getuid(), info.st_mode & S_IFMT == S_IFREG,
              info.st_mode & 0o7777 == 0o600, info.st_nlink == 1 else { return nil }

        if first && info.st_size == 0 {
            previous = .firstLaunch
        } else if info.st_size == SHA256.Digest.byteCount + 1 {
            var bytes = Data(count: SHA256.Digest.byteCount + 1)
            guard bytes.withUnsafeMutableBytes({ pread(file, $0.baseAddress, $0.count, 0) }) == info.st_size else { return nil }
            previous = bytes.first == 1 ? .clean(bytes.dropFirst()) : .interrupted
        } else {
            previous = .interrupted
        }
        guard synchronize(), ftruncate(file, 0) == 0, fsync(file) == 0, fsync(dir) == 0 else { return nil }
        descriptor = file
        claimed = true
    }

    deinit { close(descriptor) }

    func canRestore(_ data: Data, enrolled: Bool) -> Bool {
        switch previous {
        case .firstLaunch: !enrolled
        case .clean(let digest): digest == Data(SHA256.hash(data: data))
        case .interrupted: false
        }
    }

    func finish(_ data: Data) {
        // Publish the leading byte only after the whole receipt has synced.
        let digest = Data(SHA256.hash(data: data))
        guard digest.withUnsafeBytes({ pwrite(descriptor, $0.baseAddress, $0.count, 1) }) == digest.count,
              fsync(descriptor) == 0 else { return }
        var committed: UInt8 = 1
        guard pwrite(descriptor, &committed, 1, 0) == 1, fsync(descriptor) == 0 else {
            _ = ftruncate(descriptor, 0)
            return
        }
    }
}

@MainActor
@Observable
final class MobileChatCompanionModel {
    static let shared = MobileChatCompanionModel(
        defaults: .standard, domain: Bundle.main.bundleIdentifier,
        sessionDirectory: MobileAccessSession.directory(for: Bundle.main.bundleIdentifier)
    )

    struct Invitation {
        let id = UUID()
        let url: URL
        let expiresAt: Date
        let image: NSImage
    }

    enum Enrollment {
        case unpaired
        case openingInvitation
        case invitation(Invitation)
        case cancellingInvitation
        case paired(MobileChatPairing)
        case revoking(MobileChatPairing)
    }

    struct Connection {
        let id: UUID
        let host: any MobileChatHosting
        var enrollment: Enrollment
    }

    enum Service {
        case unavailable
        case reviewRequired(UUID)
        case terminated
        case stopped
        case starting
        case running(Connection)
        case stopping
    }

    enum Issue {
        case repository
        case noOpenRepositories
        case tooManyRepositories
        case scopeUpdate
        case start
        case invitation
        case revoke

        var message: String {
            switch self {
            case .repository:
                String(localized: "mobileChat.error.repository", defaultValue: "Choose a Git checkout that Programa can open.")
            case .noOpenRepositories:
                String(localized: "mobileChat.error.noOpenRepositories", defaultValue: "Open a Git workspace in Programa first.")
            case .tooManyRepositories:
                String(localized: "mobileChat.error.tooManyRepositories", defaultValue: "Task access is limited to \(CompanionTaskAccess.maximumWorkspaceRepositories) repositories. Close some Git workspaces and try again.")
            case .scopeUpdate:
                String(localized: "mobileChat.error.scopeUpdate", defaultValue: "Programa couldn’t update task access. Try again.")
            case .start:
                String(localized: "mobileChat.error.start", defaultValue: "Programa couldn’t start the mobile connection. Try again.")
            case .invitation:
                String(localized: "mobileChat.error.invitation", defaultValue: "Programa couldn’t prepare a pairing code. Try again.")
            case .revoke:
                String(localized: "mobileChat.error.revoke", defaultValue: "Programa couldn’t remove access for the paired device. Try again.")
            }
        }
    }

    private struct Repository: Codable, Sendable {
        let id: UUID
        let checkout: URL
        /// Set when Ultra granted it on Start. Missing in configurations saved before Ultra could grant.
        var grantedByUltra: Bool? = nil
    }

    private struct Configuration: Codable {
        var repository: Repository?
        var additionalRepositories: [Repository]?
        var repositoryIDs: [String: UUID] = [:]
        var enabled = false
        var viewWorkspaces: Bool?
        var controlWorkspaces: Bool?
        var shareGlobalChat: Bool?
        var shareBrowserControl: Bool?
        var streamTerminals: Bool?
        var workspaceScope: WorkspaceScope?
        var pairingID: String?
        var writeID: UUID?
        var sessionID: UUID?
        private var migratedFromLegacy = false

        private enum CodingKeys: String, CodingKey {
            case repository
            case additionalRepositories
            case repositoryIDs
            case enabled
            case viewWorkspaces
            case controlWorkspaces
            case shareGlobalChat
            case shareBrowserControl
            case streamTerminals
            case workspaceScope
            case pairingID
            case writeID
            case sessionID
            // Legacy keys decoded for migration only.
            case shareOpenWorkspaces
            case shareTerminalControl
        }

        init() {}

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            repository = try container.decodeIfPresent(Repository.self, forKey: .repository)
            additionalRepositories = try container.decodeIfPresent([Repository].self, forKey: .additionalRepositories)
            repositoryIDs = try container.decodeIfPresent([String: UUID].self, forKey: .repositoryIDs) ?? [:]
            enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
            shareGlobalChat = try container.decodeIfPresent(Bool.self, forKey: .shareGlobalChat)
            shareBrowserControl = try container.decodeIfPresent(Bool.self, forKey: .shareBrowserControl)
            streamTerminals = try container.decodeIfPresent(Bool.self, forKey: .streamTerminals)
            workspaceScope = try container.decodeIfPresent(WorkspaceScope.self, forKey: .workspaceScope)
            pairingID = try container.decodeIfPresent(String.self, forKey: .pairingID)
            writeID = try container.decodeIfPresent(UUID.self, forKey: .writeID)
            sessionID = try container.decodeIfPresent(UUID.self, forKey: .sessionID)

            let decodedView = try container.decodeIfPresent(Bool.self, forKey: .viewWorkspaces)
            let decodedControl = try container.decodeIfPresent(Bool.self, forKey: .controlWorkspaces)
            let legacyOpen = try container.decodeIfPresent(Bool.self, forKey: .shareOpenWorkspaces)
            let legacyTerminal = try container.decodeIfPresent(Bool.self, forKey: .shareTerminalControl)

            if decodedView == nil && decodedControl == nil {
                migratedFromLegacy = true
                let derivedView = (legacyOpen == true) || (shareGlobalChat == true)
                viewWorkspaces = derivedView
                controlWorkspaces = derivedView && (legacyTerminal == true)
            } else {
                let resolvedView = decodedView ?? ((legacyOpen == true) || (shareGlobalChat == true))
                viewWorkspaces = resolvedView
                controlWorkspaces = resolvedView && (decodedControl ?? (legacyTerminal == true))
            }
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encodeIfPresent(repository, forKey: .repository)
            try container.encodeIfPresent(additionalRepositories, forKey: .additionalRepositories)
            try container.encode(repositoryIDs, forKey: .repositoryIDs)
            try container.encode(enabled, forKey: .enabled)
            try container.encode(viewWorkspaces ?? false, forKey: .viewWorkspaces)
            try container.encode(controlWorkspaces ?? false, forKey: .controlWorkspaces)
            try container.encodeIfPresent(shareGlobalChat, forKey: .shareGlobalChat)
            try container.encodeIfPresent(shareBrowserControl, forKey: .shareBrowserControl)
            try container.encodeIfPresent(streamTerminals, forKey: .streamTerminals)
            try container.encodeIfPresent(workspaceScope, forKey: .workspaceScope)
            try container.encodeIfPresent(pairingID, forKey: .pairingID)
            try container.encodeIfPresent(writeID, forKey: .writeID)
            try container.encodeIfPresent(sessionID, forKey: .sessionID)
        }

        mutating func bind(_ pairing: MobileChatPairing?) {
            let legacy = enabled && pairing != nil && pairing?.enrollmentID == nil && pairingID == nil && migratedFromLegacy
            if !enabled || pairing?.id != pairingID || legacy {
                shareBrowserControl = false
                streamTerminals = nil
            }
            if !legacy && (!enabled || pairing == nil || pairing?.id != pairingID) {
                viewWorkspaces = false
                controlWorkspaces = false
                shareGlobalChat = false
                shareBrowserControl = false
            }
            if viewWorkspaces != true {
                controlWorkspaces = false
            }
            if shareGlobalChat != true || controlWorkspaces != true {
                shareBrowserControl = false
            }
            if viewWorkspaces != true {
                streamTerminals = nil
            }
            pairingID = pairing?.id
            migratedFromLegacy = false
        }

        var limitingPermissions: Configuration {
            var value = self
            if value.viewWorkspaces != true {
                value.controlWorkspaces = false
            }
            if value.pairingID == nil || value.shareGlobalChat != true || value.controlWorkspaces != true {
                value.shareBrowserControl = false
            }
            if value.pairingID == nil || value.viewWorkspaces != true {
                value.streamTerminals = nil
            }
            return value
        }

        var repositories: [Repository] {
            guard let repository else { return [] }
            return [repository] + (additionalRepositories ?? [])
        }

        mutating func grant(_ checkout: URL, byUltra: Bool = false) -> Repository {
            let id = repositoryIDs[checkout.path] ?? UUID()
            repositoryIDs[checkout.path] = id
            return Repository(id: id, checkout: checkout, grantedByUltra: byUltra ? true : nil)
        }
    }

    private enum ScopeEdit {
        case idle
        case resolving
        case applying
    }

    private enum OpenRepositories: Sendable {
        case none
        case limitExceeded
        case available([URL])
    }

    private static let defaultsKey = "mobileChatCompanion.configuration"
    private let defaults: UserDefaults
    private let domain: String?
    private let sessionDirectory: URL?
    @ObservationIgnored private var session: MobileAccessSession?

    private enum Storage {
        case saved(Configuration, Data?)
        case pending(Configuration)
    }

    private var storage = Storage.saved(Configuration(), nil)
    private var configuration: Configuration {
        switch storage {
        case .saved(let value, _), .pending(let value): value
        }
    }
    var needsSaveRetry: Bool {
        if case .pending = storage { return true }
        return false
    }

    @ObservationIgnored private var accessRevision = GlobalProviderAuthorization()
    private var scopeEdit = ScopeEdit.idle
    private(set) var service: Service = .unavailable {
        didSet { MacAwakeKeeper.noteChange() }
    }
    private(set) var issue: Issue?

    init(defaults: UserDefaults, domain: String?, sessionDirectory: URL?) {
        self.defaults = defaults
        self.domain = domain
        self.sessionDirectory = sessionDirectory
        loadSession()
    }

    func loadSession() {
        guard case .unavailable = service, let domain, let sessionDirectory,
              let owner = MobileAccessSession(directory: sessionDirectory, synchronize: defaults.synchronize) else { return }
        let value = defaults.persistentDomain(forName: domain)?[Self.defaultsKey]
        if let value {
            guard let data = value as? Data,
                  let record = try? JSONDecoder().decode(Configuration.self, from: data) else { return }
            storage = .saved(record, data)
            session = owner
            if (record.enabled || record.pairingID != nil) && !owner.canRestore(data, enrolled: record.sessionID != nil) {
                service = .reviewRequired(UUID())
                return
            }
        } else {
            storage = .saved(Configuration(), nil)
            session = owner
        }
        service = .stopped
    }

    enum ReviewChoice {
        case resume
        case clear
    }

    var savedPermissions: [String] {
        guard case .reviewRequired = service, configuration.pairingID != nil else { return [] }
        let saved = configuration.limitingPermissions
        var names: [String] = []
        if saved.viewWorkspaces == true {
            names.append(String(localized: "mobileChat.viewWorkspaces", defaultValue: "View Workspaces"))
        }
        if saved.controlWorkspaces == true {
            names.append(String(localized: "mobileChat.controlWorkspaces", defaultValue: "Control Workspaces"))
        }
        if saved.shareGlobalChat == true {
            names.append(String(localized: "global.remote.enable", defaultValue: "Share Global Chat"))
        }
        if saved.shareBrowserControl == true {
            names.append(String(localized: "mobileChat.shareBrowserControl", defaultValue: "Allow Browsee Control"))
        }
#if DEBUG
        if saved.streamTerminals == true {
            names.append(String(localized: "debug.menu.streamTerminals", defaultValue: "Stream Raw Terminal Output to Phone"))
        }
#endif
        return names
    }

    var savedTaskPaths: [String] {
        guard case .reviewRequired = service, configuration.pairingID != nil,
              configuration.limitingPermissions.controlWorkspaces == true else { return [] }
        return configuration.repositories.map { $0.checkout.path }
    }

    @discardableResult
    func reviewAccess(_ id: UUID, choice: ReviewChoice) -> Bool {
        guard case .reviewRequired(let current) = service, id == current,
              case .saved(var next, let data?) = storage else { return false }
        if choice == .clear || next.pairingID == nil { next.bind(nil) }
        if choice == .clear { next.enabled = false }
        guard stillSaved(data), let verified = persist(next.limitingPermissions) else {
            session = nil
            service = .unavailable
            return false
        }
        storage = verified
        service = .stopped
        return true
    }

    private func stillSaved(_ data: Data?) -> Bool {
        guard let domain, defaults.synchronize() else { return false }
        let value = defaults.persistentDomain(forName: domain)?[Self.defaultsKey]
        if let data { return value as? Data == data }
        return value == nil
    }

    private func verifyBeforeEditing() -> Bool {
        if case .saved(_, let data) = storage, !stillSaved(data) {
            session = nil
            service = .unavailable
            return false
        }
        return true
    }

    func willTerminate() {
        let previous = service
        service = .terminated
        accessRevision.revoke()
        // Keep the lock for the lifetime of the Mac host, including its final pairing writes.
        guard scopeEdit == .idle, issue != .revoke, case .saved(let record, let data?) = storage else { return }
        switch previous {
        case .running(let connection):
            switch connection.enrollment {
            case .paired(let phone) where phone.id == record.pairingID: break
            case .unpaired, .invitation: break
            default: return
            }
        case .stopped where issue != .start: break
        default: return
        }
        guard stillSaved(data) else { return }
        session?.finish(data)
    }

    func simulateExitForTesting() {
        willTerminate()
        session = nil
    }

    func attachRunningConnectionForTesting(id: UUID = UUID(), host: any MobileChatHosting, enrollment: Enrollment) {
        switch service {
        case .stopped: guard verifyBeforeEditing() else { return }
        case .running: break
        default: return
        }
        attach(Connection(id: id, host: host, enrollment: enrollment), enabling: true)
    }

    private func attach(_ connection: Connection, enabling: Bool = false) {
        service = .running(connection)
        var next = configuration
        next.bind(pairing)
        if enabling && !next.enabled {
            let disabled = next
            next.enabled = true
            save(next, revertingTo: disabled)
            if !configuration.enabled { service = .stopping }
        } else {
            save(next)
        }
    }

    var checkout: URL? { configuration.repository?.checkout }
    var additionalCheckouts: [URL] { (configuration.additionalRepositories ?? []).map(\.checkout) }
    var isOptedIn: Bool { configuration.enabled }
    private var pairing: MobileChatPairing? {
        guard case .running(let connection) = service, case .paired(let device) = connection.enrollment else { return nil }
        return device
    }
    var hasPairedPhone: Bool { pairing != nil }
    var pairedDeviceID: String? { pairing?.id }

    /// Tier 1: read-only access to open workspaces, branches, PRs, ports, live terminal output, diffs, and APNs alerts.
    var viewWorkspaces: Bool {
        get { configuration.viewWorkspaces == true && hasPairedPhone }
        set {
            guard hasPairedPhone else { return }
            var next = configuration
            next.viewWorkspaces = newValue
            if !newValue {
                next.controlWorkspaces = false
                next.shareBrowserControl = false
            }
            save(next, revertingTo: newValue ? configuration : nil)
            MobileChatChangeSignal.shared.note(.list, .workspaces, .global)
        }
    }

    /// Tier 2: interactive control over workspaces (approvals, typing, diffs, workspace/pane lifecycle, clone, ports).
    /// Requires `viewWorkspaces` and clears automatically when `viewWorkspaces` turns off.
    var controlWorkspaces: Bool {
        get { configuration.controlWorkspaces == true && viewWorkspaces }
        set {
            guard hasPairedPhone, viewWorkspaces else { return }
            var next = configuration
            next.controlWorkspaces = newValue
            if !newValue { next.shareBrowserControl = false }
            save(next, revertingTo: newValue ? configuration : nil)
            MobileChatChangeSignal.shared.note(.list, .workspaces, .global)
        }
    }

    /// Tier 3 (independent): Global Chat (Ultron).
    var shareGlobalChat: Bool {
        get { configuration.shareGlobalChat == true && hasPairedPhone }
        set {
            guard hasPairedPhone else { return }
            var next = configuration
            next.shareGlobalChat = newValue
            if !newValue { next.shareBrowserControl = false }
            save(next, revertingTo: newValue ? configuration : nil)
            MobileChatChangeSignal.shared.note(.list, .workspaces, .global)
        }
    }

    /// Optional macOS sub-toggle: requires both Global Chat and Control Workspaces.
    var canShareBrowserControl: Bool { shareGlobalChat && controlWorkspaces }
    var shareBrowserControl: Bool {
        get { canShareBrowserControl && configuration.shareBrowserControl == true }
        set {
            guard canShareBrowserControl, shareBrowserControl != newValue else { return }
            var next = configuration
            next.shareBrowserControl = newValue
            save(next, revertingTo: newValue ? configuration : nil)
            MobileChatChangeSignal.shared.note(.global, .workspaces)
        }
    }

    /// Whether the phone may follow a terminal's raw output. Unlike what `viewWorkspaces` shows, it can't be redacted.
    /// Its only switch is in the Debug menu, and release builds never allow it.
#if DEBUG
    var streamTerminals: Bool {
        get { viewWorkspaces && configuration.streamTerminals == true }
        set {
            guard viewWorkspaces, streamTerminals != newValue else { return }
            var next = configuration
            next.streamTerminals = newValue ? true : nil
            save(next, revertingTo: newValue ? configuration : nil)
            MobileChatChangeSignal.shared.note(.list, .workspaces, .global)
        }
    }
#else
    var streamTerminals: Bool { false }
#endif

    var workspaceScope: WorkspaceScope {
        get { configuration.workspaceScope ?? .allowedFolders }
        set {
            guard canChangeTaskAccess, newValue != workspaceScope else { return }
            var next = configuration
            next.workspaceScope = newValue
            save(next, revertingTo: configuration)
            MobileChatChangeSignal.shared.note(.workspaces)
        }
    }

    var canChooseRepository: Bool { canChangeTaskAccess }

    var canChangeTaskAccess: Bool { scopeEdit == .idle && acceptsScopeChanges }
    var isApplyingTaskAccess: Bool { scopeEdit == .applying }
    var isFindingOpenWorkspaces: Bool { scopeEdit == .resolving }

    private var acceptsScopeChanges: Bool {
        switch service {
        case .stopped:
            true
        case .running(let connection):
            switch connection.enrollment {
            case .paired, .unpaired: true
            default: false
            }
        case .starting, .stopping, .unavailable, .reviewRequired, .terminated:
            false
        }
    }

    private var activeConnectionID: UUID? {
        if case .running(let connection) = service { return connection.id }
        return nil
    }

    func chooseRepository() async {
        guard canChooseRepository else { return }
        let revision = accessRevision
        guard let folder = await chooseDirectory() else { return }
        let root = await Self.resolveRepository(folder)
        guard canChooseRepository, accessRevision === revision else { return }
        guard let root else {
            issue = .repository
            return
        }
        var next = configuration
        if next.repository?.checkout != root {
            next.repository = next.grant(root)
        }
        next.additionalRepositories = nil
        await applyTaskAccess(next)
    }

    private func openWorkspaceDirectories() -> [String] {
        currentWorkspaces().compactMap { workspace -> String? in
            guard !workspace.isWorktreeFolder, workspace.worktreeBranch?.hasPrefix("programa-mobile/") != true,
                  workspace.currentDirectory.hasPrefix("/") else { return nil }
            return workspace.currentDirectory
        }
    }

    func useOpenWorkspaces() async {
        guard canChangeTaskAccess else { return }
        let revision = accessRevision
        let anchor = checkout
        let directories = openWorkspaceDirectories()
        scopeEdit = .resolving
        defer { scopeEdit = .idle }
        let open = await Self.resolveOpenRepositories(directories, anchor: anchor)
        guard acceptsScopeChanges, accessRevision === revision else { return }
        switch open {
        case .none:
            issue = .noOpenRepositories
        case .limitExceeded:
            issue = .tooManyRepositories
        case .available(let checkouts):
            var next = configuration
            if next.repository == nil, let primary = checkouts.first {
                next.repository = next.grant(primary)
            }
            let additional = checkouts.dropFirst().map { next.grant($0) }
            next.additionalRepositories = additional.isEmpty ? nil : additional
            await applyTaskAccess(next)
        }
    }

    func removeAdditionalRepositories() async {
        guard canChangeTaskAccess, !additionalCheckouts.isEmpty else { return }
        var next = configuration
        next.additionalRepositories = nil
        await applyTaskAccess(next)
    }

    func removeAllRepositories() async {
        guard canChangeTaskAccess, checkout != nil else { return }
        var next = configuration
        next.repository = nil
        next.additionalRepositories = nil
        await applyTaskAccess(next)
    }

    private func applyTaskAccess(_ next: Configuration, byUltra: Bool = false) async {
        scopeEdit = .applying
        defer { scopeEdit = .idle }
        do {
            if next.repository != nil {
                _ = try CompanionTaskAccess.validatedRepositories(Self.repositoryConfigurations(next.repositories))
            }
            var restricted = configuration
            let retained = Set(next.repositories.map(\.id))
            if !configuration.repositories.allSatisfy({ retained.contains($0.id) }) {
                if let primary = restricted.repository, !retained.contains(primary.id) {
                    restricted.repository = nil
                    restricted.additionalRepositories = nil
                } else {
                    restricted.additionalRepositories?.removeAll { !retained.contains($0.id) }
                }
            }
            save(next, revertingTo: restricted, invalidateRequests: !byUltra)
            MobileChatChangeSignal.shared.note(.list, .workspaces, .global)
            issue = nil
        } catch {
            issue = .scopeUpdate
        }
    }

    func resumeIfEnabled() async {
        guard configuration.enabled else { return }
        await enable()
    }

    func enable() async {
        guard case .stopped = service, scopeEdit == .idle, !needsSaveRetry, verifyBeforeEditing() else { return }
        service = .starting
        issue = nil
        let id = UUID()
        do {
            let host = try await MobileChatHost.start(openWorkspaces: { [weak self] owner in
                guard let self, self.activeConnectionID == id, self.pairing?.id == owner else { return nil }
                return self.openWorkspaces()
            }, workspaceRequest: { [weak self] owner, request, hostAuthorizes in
                guard let self, self.activeConnectionID == id, self.pairing?.id == owner else {
                    return .failure(.disabled)
                }
                let revision = self.accessRevision
                let stillBound: @MainActor @Sendable () -> Bool = {
                    self.accessRevision === revision && self.activeConnectionID == id && self.pairing?.id == owner
                }
                return await CompanionWorkspaceService.shared.handle(
                    request,
                    isAuthorized: {
                        guard await hostAuthorizes() else { return false }
                        return await stillBound()
                    },
                    canView: { stillBound() && self.viewWorkspaces },
                    canControl: { stillBound() && self.controlWorkspaces },
                    canUseGlobalChat: { stillBound() && self.shareGlobalChat }
                )
            }, liveScreen: { [weak self] owner, workspaceID, surfaceID in
                guard let self, self.activeConnectionID == id, self.pairing?.id == owner,
                      self.viewWorkspaces else { return .end(.unavailable) }
                return GlobalWorkspaceAccess.shared.liveScreen(workspaceID: workspaceID, surfaceID: surfaceID)
            }, globalRequest: { [weak self] owner, request, hostAuthorizes in
                guard let self, self.activeConnectionID == id, self.pairing?.id == owner,
                      self.shareGlobalChat else { return .failure(.disabled) }
                if case .terminalInput = request, !self.controlWorkspaces { return .failure(.unavailable) }
                if case .launchTask = request, !self.controlWorkspaces { return .failure(.unavailable) }
                let revision = self.accessRevision
                let authorized: @MainActor @Sendable () -> Bool = {
                    self.accessRevision === revision && self.activeConnectionID == id &&
                        self.pairing?.id == owner && self.shareGlobalChat
                }
                let reply = await GlobalChatController.shared.handle(request, isAuthorized: {
                    guard await hostAuthorizes() else { return false }
                    return await authorized()
                }, allowsTyping: { authorized() && self.controlWorkspaces },
                   allowsTasks: { authorized() && self.controlWorkspaces }, globalAccess: revision)
                guard authorized() else {
                    return .failure(self.shareGlobalChat ? .unavailable : .disabled)
                }
                return reply.forPhone(sharingTasks: self.controlWorkspaces)
            }, offersTerminalStream: { [weak self] owner in
                self?.maySeeRawOutput(owner, serviceID: id) ?? false
            }, terminalSource: { [weak self] owner, workspaceID, surfaceID in
                guard let self, self.maySeeRawOutput(owner, serviceID: id) else { return nil }
                return TerminalStreamSurfaceSource(workspaceID: workspaceID, surfaceID: surfaceID) { [weak self] in
                    self?.maySeeRawOutput(owner, serviceID: id) ?? false
                }
            }) { [weak self] device in
                self?.deviceChanged(device, serviceID: id)
            }
            guard case .starting = service else {
                await host.close()
                return
            }
            PhonePushNotifier.shared.sharingPairingID = { [weak self] in
                guard let self, self.activeConnectionID == id, self.viewWorkspaces else { return nil }
                return self.pairing?.id
            }
            let device = await host.pairedDevice()
            guard case .starting = service, verifyBeforeEditing() else {
                await host.close()
                return
            }
            attach(Connection(id: id, host: host, enrollment: device.map(Enrollment.paired) ?? .unpaired), enabling: true)
            if case .stopping = service {
                await host.close()
                if case .stopping = service { service = .stopped }
            }
        } catch {
            guard case .starting = service else { return }
            service = .stopped
            issue = .start
        }
    }

    private func maySeeRawOutput(_ owner: String, serviceID: UUID) -> Bool {
        activeConnectionID == serviceID && pairing?.id == owner && streamTerminals
    }

    /// The configured folders/repositories in Task Access.
    var taskRepositories: [MobileChatRepositoryConfiguration] {
        switch service {
        case .unavailable, .reviewRequired, .terminated: []
        default: Self.repositoryConfigurations(configuration.repositories)
        }
    }

    enum TaskGrantRefusal {
        /// Task Access is being changed in Settings, or the mobile connection is starting or stopping.
        case busy
        /// Task Access already holds `CompanionTaskAccess.maximumWorkspaceRepositories` repositories.
        case full
        /// Task Access has no primary repository yet.
        case noPrimary
        /// The repository configuration is invalid, for example a folder name over its length limit.
        case invalid
    }

    enum TaskGrant {
        case granted(MobileChatRepositoryConfiguration)
        case refused(TaskGrantRefusal)
        case failed
    }

    /// Why `checkout` can't be added to Task Access now, or nil when it can or is already granted. Checked before a
    /// clone, so nothing is cloned that couldn't be granted, and again by `grantTaskRepository`.
    func taskGrantRefusal(_ checkout: URL) -> TaskGrantRefusal? {
        guard canChangeTaskAccess else { return .busy }
        if taskRepositories.contains(where: { $0.checkout.path == checkout.path }) { return nil }
        guard configuration.repository != nil else { return .noPrimary }
        guard configuration.repositories.count < CompanionTaskAccess.maximumWorkspaceRepositories else { return .full }
        var next = configuration
        let repository = next.grant(checkout, byUltra: true)
        let proposed = Self.repositoryConfigurations(next.repositories + [repository])
        return (try? CompanionTaskAccess.validatedRepositories(proposed)) == nil ? .invalid : nil
    }

    /// Adds a canonical checkout Ultra started a task in to Task Access as an additional repository, so it shows in
    /// Settings and stays after the task ends.
    func grantTaskRepository(_ checkout: URL) async -> TaskGrant {
        if let refusal = taskGrantRefusal(checkout) { return .refused(refusal) }
        if let existing = taskRepositories.first(where: { $0.checkout.path == checkout.path }) { return .granted(existing) }
        var next = configuration
        let repository = next.grant(checkout, byUltra: true)
        next.additionalRepositories = (next.additionalRepositories ?? []) + [repository]
        await applyTaskAccess(next, byUltra: true)
        return taskRepositories.first { $0.id == repository.id }.map(TaskGrant.granted) ?? .failed
    }

    /// Adds a newly cloned checkout to the configured folders list when `workspaceScope == .allowedFolders`.
    func addConfiguredRepository(_ checkout: URL) async {
        guard canChangeTaskAccess else { return }
        let canonical = checkout.standardizedFileURL.resolvingSymlinksInPath()
        if taskRepositories.contains(where: { $0.checkout.path == canonical.path }) { return }
        guard configuration.repositories.count < CompanionTaskAccess.maximumWorkspaceRepositories else { return }
        var next = configuration
        let repository = next.grant(canonical)
        if next.repository == nil {
            next.repository = repository
        } else {
            next.additionalRepositories = (next.additionalRepositories ?? []) + [repository]
        }
        await applyTaskAccess(next, byUltra: true)
    }

    func disable() async {
        guard !isApplyingTaskAccess else { return }
        let connection: Connection?
        switch service {
        case .running(let current): connection = current
        case .stopped where configuration.enabled:
            guard verifyBeforeEditing() else { return }
            connection = nil
        default: return
        }

        service = .stopping
        clearPermissions()
        do {
            if let connection {
                await connection.host.cancelInvitation()
                try await connection.host.revoke()
            } else {
                try await Task.detached(priority: .userInitiated) {
                    try MobileChatHost.revokePersistedDevice()
                }.value
            }
            guard case .stopping = service else { return }
            var next = configuration
            next.enabled = false
            save(next)
            await connection?.host.close()
            guard case .stopping = service else { return }
            service = .stopped
            issue = nil
        } catch {
            guard case .stopping = service else { return }
            if var restored = connection {
                let device = await restored.host.pairedDevice()
                guard case .stopping = service else { return }
                restored.enrollment = device.map(Enrollment.paired) ?? .unpaired
                attach(restored)
            } else {
                service = .stopped
            }
            issue = .revoke
        }
    }

    func generateInvitation() async {
        guard !isApplyingTaskAccess, case .running(var connection) = service,
              case .unpaired = connection.enrollment else { return }
        connection.enrollment = .openingInvitation
        service = .running(connection)
        issue = nil
        do {
            let hostName = Host.current().localizedName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let macName = hostName.isEmpty
                ? String(localized: "mobileChat.macName", defaultValue: "Mac")
                : String(decoding: hostName.utf8.prefix(240), as: UTF8.self)
            let code = try await connection.host.newInvitation(macName: macName)
            guard case .running(var current) = service, current.id == connection.id,
                  case .openingInvitation = current.enrollment else { return }
            guard let url = code.url, let qrImage = Self.makeImage(from: url) else {
                await connection.host.cancelInvitation()
                throw IssueError.invalidCode
            }
            let invitation = Invitation(url: url, expiresAt: .now.addingTimeInterval(300), image: qrImage)
            current.enrollment = .invitation(invitation)
            service = .running(current)
            let invitationID = invitation.id
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(300))
                self?.expireInvitation(invitationID)
            }
        } catch {
            guard case .running(var current) = service, current.id == connection.id,
                  case .openingInvitation = current.enrollment else { return }
            current.enrollment = .unpaired
            service = .running(current)
            issue = .invitation
        }
    }

    func cancelInvitation() async {
        guard case .running(var connection) = service, case .invitation = connection.enrollment else { return }
        connection.enrollment = .cancellingInvitation
        service = .running(connection)
        await connection.host.cancelInvitation()
        guard case .running(var current) = service, current.id == connection.id,
              case .cancellingInvitation = current.enrollment else { return }
        current.enrollment = .unpaired
        service = .running(current)
    }

    func revoke() async {
        guard !isApplyingTaskAccess, case .running(var connection) = service,
              case .paired(let device) = connection.enrollment else { return }
        connection.enrollment = .revoking(device)
        service = .running(connection)
        clearPermissions()
        issue = nil
        do {
            try await connection.host.revoke()
            deviceChanged(nil, serviceID: connection.id)
        } catch {
            guard case .running(var current) = service, current.id == connection.id else { return }
            current.enrollment = .paired(device)
            attach(current)
            issue = .revoke
        }
    }

    private func currentWorkspaces() -> [Workspace] {
        guard let delegate = AppDelegate.shared else { return [] }
        let windows = delegate.listMainWindowSummaries().sorted {
            if $0.isKeyWindow != $1.isKeyWindow { return $0.isKeyWindow }
            if $0.isVisible != $1.isVisible { return $0.isVisible }
            return $0.windowId.uuidString < $1.windowId.uuidString
        }
        return windows
            .compactMap { delegate.tabManagerFor(windowId: $0.windowId) }
            .flatMap(\.tabs)
    }

    private func openWorkspaces() -> MobileChatOpenWorkspaces? {
        guard hasPairedPhone, viewWorkspaces else { return nil }
        let limit = 64
        let workspaces = currentWorkspaces()
            .lazy.filter { !$0.isWorktreeFolder }
            .prefix(limit + 1)
        let items = workspaces.prefix(limit).map { workspace in
            let activity = AgentSupervisionMetadata.currentActivityState(
                for: workspace, records: AgentSupervisionMetadata.relatedRecords(for: workspace)
            ).flatMap(MobileChatWorkspace.Activity.init(rawValue:))
            return MobileChatWorkspace(
                id: workspace.id,
                title: String(decoding: workspace.title.utf8.prefix(256), as: UTF8.self),
                activity: activity,
                referenceID: workspace.referenceID
            )
        }
        return MobileChatOpenWorkspaces(items: Array(items), hasMore: workspaces.count > limit)
    }

    func copyPairingCode() {
        guard case .running(let connection) = service,
              case .invitation(let invitation) = connection.enrollment,
              invitation.expiresAt > .now else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(invitation.url.absoluteString, forType: .string)
    }

    private enum IssueError: Error { case invalidCode }

    nonisolated private static func canonicalRepository(_ directory: String) -> URL? {
        GitWorktreeManager.resolveRepoRoot(from: directory)
            .map { URL(fileURLWithPath: $0, isDirectory: true).resolvingSymlinksInPath().standardizedFileURL }
    }

    private static func resolveRepository(_ directory: URL) async -> URL? {
        await Task.detached(priority: .userInitiated) {
            canonicalRepository(directory.path)
        }.value
    }

    private static func resolveOpenRepositories(_ directories: [String], anchor: URL?) async -> OpenRepositories {
        await Task.detached(priority: .userInitiated) {
            var checkouts = anchor.map { [$0] } ?? []
            var seen = Set<String>()
            var hasOpenRepository = false
            for directory in directories where seen.insert(directory).inserted {
                guard let checkout = canonicalRepository(directory) else { continue }
                if checkout == anchor {
                    hasOpenRepository = true
                    continue
                }
                guard !checkouts.contains(checkout),
                      let entry = GitWorktreeManager.worktreeEntry(atPath: checkout.path, repoRoot: checkout.path),
                      entry.branch?.hasPrefix("programa-mobile/") != true else { continue }
                hasOpenRepository = true
                checkouts.append(checkout)
                if checkouts.count > CompanionTaskAccess.maximumWorkspaceRepositories { return .limitExceeded }
            }
            return hasOpenRepository ? .available(checkouts) : .none
        }.value
    }

    private static func repositoryConfigurations(_ repositories: [Repository]) -> [MobileChatRepositoryConfiguration] {
        repositories.map {
            MobileChatRepositoryConfiguration(
                id: $0.id, name: $0.checkout.lastPathComponent, checkout: $0.checkout, grantedByUltra: $0.grantedByUltra == true
            )
        }
    }

    private func chooseDirectory() async -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = checkout
        panel.prompt = String(localized: "mobileChat.choose", defaultValue: "Choose")
        if let window = NSApp.keyWindow {
            let response = await panel.beginSheetModal(for: window)
            return response == .OK ? panel.url : nil
        }
        return panel.runModal() == .OK ? panel.url : nil
    }

    private static func makeImage(from url: URL) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(url.absoluteString.utf8)
        filter.correctionLevel = "M"
        guard let qr = filter.outputImage else { return nil }
        let scaled = qr.transformed(by: .init(scaleX: 4, y: 4))
        guard let image = CIContext().createCGImage(scaled, from: scaled.extent) else { return nil }
        return NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
    }

    func deviceChanged(_ device: MobileChatPairing?, serviceID: UUID) {
        guard case .running(var current) = service, current.id == serviceID else { return }
        if let device {
            guard pairing == nil else { return }
            if case .revoking = current.enrollment { return }
            current.enrollment = .paired(device)
        } else {
            guard case .revoking = current.enrollment else { return }
            current.enrollment = .unpaired
        }
        attach(current)
    }

    private func expireInvitation(_ invitationID: UUID) {
        guard case .running(var current) = service, case .invitation(let invitation) = current.enrollment,
              invitation.id == invitationID else { return }
        current.enrollment = .unpaired
        service = .running(current)
    }

    private func clearPermissions() {
        var next = configuration
        next.bind(nil)
        save(next)
    }

    private func save(_ proposed: Configuration, revertingTo fallback: Configuration? = nil, invalidateRequests: Bool = true) {
        if case .stopped = service, !verifyBeforeEditing() { return }
        let next = proposed.limitingPermissions
        let restricted = fallback?.limitingPermissions
        if invalidateRequests { accessRevision.revoke() }
        let wasStreaming = streamTerminals
        defer {
            if invalidateRequests {
                accessRevision = GlobalProviderAuthorization(browserAccess: configuration.shareBrowserControl == true)
            }
            if wasStreaming, !streamTerminals, case .running(let connection) = service {
                Task { await connection.host.endTerminalStream() }
            }
        }
        if let verified = persist(next) {
            storage = verified
            return
        }
        // A failed flush can still leave a grant queued in the defaults cache. Replace it with the safer value.
        storage = .pending(restricted ?? next)
        if let restricted { _ = persist(restricted) }
    }

    private func persist(_ value: Configuration) -> Storage? {
        guard let session else { return nil }
        // A dropped write can leave the same grants in the persistent domain from an earlier save.
        var record = value
        record.writeID = UUID()
        record.sessionID = session.id
        guard let data = try? JSONEncoder().encode(record) else { return nil }
        defaults.set(data, forKey: Self.defaultsKey)
        return stillSaved(data) ? .saved(record, data) : nil
    }

    func retrySave() {
        guard session != nil, case .pending(let value) = storage else { return }
        save(value, invalidateRequests: false)
    }
}

struct MobileChatCompanionSettings: View {
    private enum Confirmation: Identifiable {
        case revoke
        case disable
        case removeRepositories

        var id: Self { self }
    }

    private let model = MobileChatCompanionModel.shared
    @State private var confirmation: Confirmation?

    /// Two sections of the Settings window's Integrations form.
    var body: some View {
        Section {
            LabeledContent {
                if model.isFindingOpenWorkspaces {
                    ProgressView(String(localized: "mobileChat.findingOpenWorkspaces", defaultValue: "Finding open Git workspaces…"))
                } else {
                    Button(String(localized: "mobileChat.useOpenWorkspaces", defaultValue: "Use Open Workspaces")) {
                        Task { await model.useOpenWorkspaces() }
                    }
                    .disabled(!model.canChangeTaskAccess)
                }
            } label: {
                Text(String(localized: "mobileChat.repositories", defaultValue: "Repositories"))
                Text(SettingsItem.taskAccess.help())
            }
            .settingsRow(.taskAccess)
            LabeledContent(String(localized: "mobileChat.primaryRepository", defaultValue: "Primary Repository")) {
                HStack {
                    pathLabel(model.checkout)
                    Button(String(localized: "mobileChat.choose", defaultValue: "Choose")) {
                        Task { await model.chooseRepository() }
                    }
                    .accessibilityLabel(String(localized: "mobileChat.chooseRepository", defaultValue: "Choose Repository"))
                    .disabled(!model.canChooseRepository)
                }
            }
            if !model.additionalCheckouts.isEmpty {
                LabeledContent(String(localized: "mobileChat.additionalRepositories", defaultValue: "Additional Repositories")) {
                    VStack(alignment: .trailing, spacing: 4) {
                        ForEach(model.additionalCheckouts, id: \.self) { checkout in
                            pathLabel(checkout)
                        }
                        Button(String(localized: "mobileChat.removeAdditionalRepositories", defaultValue: "Remove Additional Repositories")) {
                            Task { await model.removeAdditionalRepositories() }
                        }
                        .disabled(!model.canChangeTaskAccess)
                    }
                }
            }
            if model.checkout != nil {
                Button(String(localized: "mobileChat.removeAll", defaultValue: "Remove All Repositories…"), role: .destructive) {
                    confirmation = .removeRepositories
                }
                .disabled(!model.canChangeTaskAccess)
            }
            Picker(
                String(localized: "mobileChat.workspaceScope", defaultValue: "Workspace Creation Scope"),
                selection: Binding(
                    get: { model.workspaceScope },
                    set: { model.workspaceScope = $0 }
                )
            ) {
                Text(String(localized: "mobileChat.workspaceScope.allowedFolders", defaultValue: "Allowed Folders Only"))
                    .tag(WorkspaceScope.allowedFolders)
                Text(String(localized: "mobileChat.workspaceScope.developerAndOpen", defaultValue: "~/Developer & Open Workspaces"))
                    .tag(WorkspaceScope.developerAndOpenWorkspaces)
            }
            .disabled(!model.canChangeTaskAccess)
        } header: {
            Text(SettingsItem.taskAccess.title())
        }
        .alert(item: $confirmation, content: alert(for:))

        Section {
            VStack(alignment: .leading, spacing: 12) { serviceControls }
                .frame(maxWidth: .infinity, alignment: .leading)
                .disabled(model.isApplyingTaskAccess)
                .settingsRow(.iphoneConnection)
            mobileAppDownloadLinks
            if let device = model.pairedDeviceID {
                Toggle(isOn: permission(\.viewWorkspaces, for: device)) {
                    Text(String(localized: "mobileChat.viewWorkspaces", defaultValue: "View Workspaces"))
                    Text(String(localized: "mobileChat.viewWorkspaces.detail", defaultValue: "View open workspaces, branches, pull requests, ports, live terminal output, diffs, and alerts."))
                }
                Toggle(isOn: permission(\.controlWorkspaces, for: device)) {
                    Text(String(localized: "mobileChat.controlWorkspaces", defaultValue: "Control Workspaces"))
                    Text(String(localized: "mobileChat.controlWorkspaces.detail", defaultValue: "Approve prompts, type in terminals, review or revert diffs, create and close workspaces or panes, clone GitHub repos, and stop ports. Requires View Workspaces."))
                }
                .disabled(!model.viewWorkspaces)
                Toggle(isOn: permission(\.shareGlobalChat, for: device)) {
                    Text(String(localized: "global.remote.enable", defaultValue: "Share Global Chat"))
                    Text(String(localized: "global.remote.detail", defaultValue: "Share Global Chat (Ultron) messages and decisions with your phone."))
                }
                Toggle(isOn: permission(\.shareBrowserControl, for: device)) {
                    Text(String(localized: "mobileChat.shareBrowserControl", defaultValue: "Allow Browsee Control"))
                    Text(String(localized: "mobileChat.shareBrowserControl.detail", defaultValue: "Let Global Chat read and control tabs on this Mac. Requires Share Global Chat, Control Workspaces, and access in Browsee."))
                }
                .disabled(!model.canShareBrowserControl)
            }
            if model.needsSaveRetry {
                SettingsStatusLabel(
                    String(localized: "mobileChat.error.save", defaultValue: "Programa couldn’t save Mobile Access. Retry to save these choices. If you quit now, you’ll need to review access on this Mac."),
                    severity: .warning
                )
                Button(String(localized: "common.retry", defaultValue: "Retry")) { model.retrySave() }
            }
            if let issue = model.issue {
                SettingsStatusLabel(issue.message, severity: .warning)
            }
        } header: {
            Text(SettingsItem.iphoneConnection.title())
        } footer: {
            Text(SettingsItem.iphoneConnection.help())
        }
    }

    private func permission(_ key: ReferenceWritableKeyPath<MobileChatCompanionModel, Bool>, for device: String) -> Binding<Bool> {
        Binding(get: { model.pairedDeviceID == device && model[keyPath: key] }, set: { value in
            guard model.pairedDeviceID == device else { return }
            model[keyPath: key] = value
        })
    }

    private var mobileAppDownloadLinks: some View {
        LabeledContent(String(localized: "mobileChat.getApp", defaultValue: "Get the Mobile App")) {
            HStack(spacing: 12) {
                if let releasesURL = URL(string: "https://github.com/darkroomengineering/programa/releases/latest") {
                    Link(String(localized: "mobileChat.getApp.releases", defaultValue: "Mobile Releases"), destination: releasesURL)
                }
                if let apkURL = URL(string: "https://github.com/darkroomengineering/programa/releases/latest/download/programa-android.apk") {
                    Link(String(localized: "mobileChat.getApp.androidApk", defaultValue: "Android APK"), destination: apkURL)
                }
            }
        }
    }

    private func alert(for action: Confirmation) -> Alert {
        switch action {
        case .removeRepositories:
            Alert(
                title: Text(String(localized: "mobileChat.removeAll.confirm", defaultValue: "Remove all repositories from Task Access?")),
                message: Text(String(localized: "mobileChat.removeAll.message", defaultValue: "This removes all allowed folders from Task Access. Your files and worktrees stay on this Mac.")),
                primaryButton: .destructive(Text(String(localized: "mobileChat.removeAll.action", defaultValue: "Remove All"))) {
                    Task { await model.removeAllRepositories() }
                },
                secondaryButton: .cancel()
            )
        case .revoke:
            Alert(
                title: Text(String(localized: "mobileChat.revoke.confirm", defaultValue: "Remove access for this device?")),
                primaryButton: .destructive(Text(String(localized: "mobileChat.revoke", defaultValue: "Remove Access"))) {
                    Task { await model.revoke() }
                },
                secondaryButton: .cancel()
            )
        case .disable:
            Alert(
                title: Text(String(localized: "mobileChat.disable.confirm", defaultValue: "Turn off mobile access on this Mac?")),
                message: Text(String(localized: "mobileChat.disable.message", defaultValue: "A paired device will need to pair again. Existing worktrees stay on this Mac.")),
                primaryButton: .destructive(Text(String(localized: "mobileChat.disable", defaultValue: "Turn Off"))) {
                    Task { await model.disable() }
                },
                secondaryButton: .cancel()
            )
        }
    }

    @ViewBuilder
    private var serviceControls: some View {
        switch model.service {
        case .unavailable:
            SettingsStatusLabel(String(localized: "mobileChat.review.storage", defaultValue: "Mobile Access is paused. Programa can’t verify its settings. Close any other copy of Programa and retry."), severity: .warning)
            Button(String(localized: "common.retry", defaultValue: "Retry")) { model.loadSession() }
        case .reviewRequired(let id):
            SettingsStatusLabel(String(localized: "mobileChat.review.paused", defaultValue: "Mobile Access is paused. Review the last saved permissions on this Mac before reconnecting. Changes made before Programa closed may be missing."), severity: .warning)
            let permissions = model.savedPermissions
            if permissions.isEmpty {
                Text(String(localized: "mobileChat.review.none", defaultValue: "No permissions will be restored."))
            } else {
                ForEach(permissions, id: \.self) { name in
                    Label { Text(verbatim: name) } icon: {
                        Image(systemName: "lock.shield").accessibilityHidden(true)
                    }
                }
                ForEach(model.savedTaskPaths, id: \.self) { path in
                    Text(verbatim: path)
                        .font(.callout.monospaced())
                        .textSelection(.enabled)
                }
            }
            Button(String(localized: "mobileChat.review.resume", defaultValue: "Resume Mobile Access")) {
                if model.reviewAccess(id, choice: .resume) {
                    Task { await model.enable() }
                }
            }
            Button(String(localized: "mobileChat.review.clear", defaultValue: "Clear Permissions and Stay Offline"), role: .destructive) {
                model.reviewAccess(id, choice: .clear)
            }
        case .terminated:
            EmptyView()
        case .stopped:
            Button(String(localized: "mobileChat.enable", defaultValue: "Turn On Mobile Access")) {
                Task { await model.enable() }
            }
            if model.isOptedIn { disableButton }
        case .starting:
            ProgressView(String(localized: "mobileChat.starting", defaultValue: "Starting the mobile connection…"))
        case .stopping:
            ProgressView(String(localized: "mobileChat.stopping", defaultValue: "Turning off mobile access…"))
        case .running(let connection):
            enrollmentControls(connection.enrollment)
            if case .unpaired = connection.enrollment {
                disableButton
            } else if case .paired = connection.enrollment {
                disableButton
            }
        }
    }

    private var disableButton: some View {
        Button(String(localized: "mobileChat.disable", defaultValue: "Turn Off"), role: .destructive) {
            confirmation = .disable
        }
    }

    @ViewBuilder
    private func enrollmentControls(_ enrollment: MobileChatCompanionModel.Enrollment) -> some View {
        switch enrollment {
        case .unpaired:
            Button(String(localized: "mobileChat.pair", defaultValue: "Pair a Phone…")) {
                Task { await model.generateInvitation() }
            }
        case .openingInvitation:
            ProgressView(String(localized: "mobileChat.preparingCode", defaultValue: "Preparing a pairing code…"))
        case .invitation(let invitation):
            invitationView(invitation)
        case .cancellingInvitation:
            ProgressView(String(localized: "mobileChat.cancellingCode", defaultValue: "Cancelling pairing…"))
        case .paired(let device):
            LabeledContent(String(localized: "mobileChat.pairedDevice", defaultValue: "Paired Device")) {
                Text(verbatim: device.name)
                    .fontWeight(.medium)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button(String(localized: "mobileChat.revoke", defaultValue: "Remove Access"), role: .destructive) {
                confirmation = .revoke
            }
        case .revoking(let device):
            LabeledContent(String(localized: "mobileChat.pairedDevice", defaultValue: "Paired Device")) {
                Text(verbatim: device.name)
                    .fontWeight(.medium)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ProgressView(String(localized: "mobileChat.revoking", defaultValue: "Removing access…"))
        }
    }

    private func invitationView(_ invitation: MobileChatCompanionModel.Invitation) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(String(localized: "mobileChat.scan", defaultValue: "Scan this code in Programa on your phone. Pairing leaves all access off. Choose what to share here after pairing."))
            Image(nsImage: invitation.image)
                .resizable()
                .interpolation(.none)
                .aspectRatio(contentMode: .fit)
                .frame(width: 184, height: 184)
                .padding(12)
                .background(.white)
                .accessibilityHidden(true)
            LabeledContent(String(localized: "mobileChat.expires", defaultValue: "Code expires in")) {
                Text(timerInterval: min(.now, invitation.expiresAt)...invitation.expiresAt, countsDown: true)
                    .monospacedDigit()
            }
            HStack {
                Button(String(localized: "mobileChat.copyCode", defaultValue: "Copy Pairing Code")) {
                    model.copyPairingCode()
                }
                Button(String(localized: "mobileChat.cancelPairing", defaultValue: "Cancel Pairing")) {
                    Task { await model.cancelInvitation() }
                }
            }
        }
    }

    @ViewBuilder
    private func pathLabel(_ url: URL?) -> some View {
        if let url {
            Text(verbatim: (url.path as NSString).abbreviatingWithTildeInPath)
                .font(.callout.monospaced())
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .help(url.path)
        } else {
            Text(String(localized: "mobileChat.noRepository", defaultValue: "No repository selected"))
                .foregroundStyle(.secondary)
        }
    }
}
