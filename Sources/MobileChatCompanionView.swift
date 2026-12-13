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
        case executable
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
                String(localized: "mobileChat.error.tooManyRepositories", defaultValue: "Task access is limited to \(MobileChatJobs.maximumWorkspaceRepositories) repositories. Close some Git workspaces and try again.")
            case .scopeUpdate:
                String(localized: "mobileChat.error.scopeUpdate", defaultValue: "Programa couldn’t update task access. Try again.")
            case .executable:
                String(localized: "mobileChat.error.executable", defaultValue: "Choose an executable Claude Code binary.")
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
        var executable: URL?
        var enabled = false
        var shareOpenWorkspaces: Bool?
        var shareGlobalChat: Bool?
        var shareTerminalControl: Bool?
        var shareTaskRepositories: Bool?
        var shareBrowserControl: Bool?
        // Legacy pending jobs have no ID and can resume only under the uninterrupted legacy grant.
        var taskGrantID: UUID?
        var pairingID: String?
        var writeID: UUID?
        var sessionID: UUID?

        mutating func bind(_ pairing: MobileChatPairing?) {
            let legacy = enabled && pairing != nil && pairing?.enrollmentID == nil && pairingID == nil && shareTaskRepositories == nil
            if !enabled || pairing?.id != pairingID || legacy { shareBrowserControl = false }
            if legacy {
                // The Mac's task inbox was available independently of terminal control.
                shareTaskRepositories = repository != nil
            } else if !enabled || pairing == nil || pairing?.id != pairingID {
                shareOpenWorkspaces = false
                shareGlobalChat = false
                shareTerminalControl = false
                shareTaskRepositories = false
            }
            if repository == nil { shareTaskRepositories = false }
            if shareTaskRepositories != true { taskGrantID = nil }
            pairingID = pairing?.id
        }

        var limitingBrowserControl: Configuration {
            var value = self
            if pairingID == nil || shareGlobalChat != true || shareTerminalControl != true ||
                shareTaskRepositories != true || repository == nil {
                value.shareBrowserControl = false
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

    @ObservationIgnored private var jobsByRepository: [UUID: MobileChatJobs] = [:]
    private var taskScope: MobileChatTaskScope?
    var taskAccess: MobileChatTaskAccess? { taskScope?.access }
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
        let saved = configuration.limitingBrowserControl
        var names: [String] = []
        if saved.shareOpenWorkspaces == true {
            names.append(String(localized: "mobileChat.shareWorkspaces", defaultValue: "Share Open Workspaces"))
        }
        if saved.shareGlobalChat == true {
            names.append(String(localized: "global.remote.enable", defaultValue: "Share Global Chat"))
            if saved.shareTerminalControl == true {
                names.append(String(localized: "mobileChat.shareTerminalControl", defaultValue: "Allow Typing in Terminals"))
            }
        }
        if saved.shareTaskRepositories == true && saved.repository != nil {
            names.append(String(localized: "mobileChat.shareTasks", defaultValue: "Share Task Repositories"))
        }
        if saved.shareBrowserControl == true {
            names.append(String(localized: "mobileChat.shareBrowserControl", defaultValue: "Allow Browsee Control"))
        }
        return names
    }

    var savedTaskPaths: [String] {
        guard case .reviewRequired = service, configuration.pairingID != nil,
              configuration.shareTaskRepositories == true else { return [] }
        return configuration.repositories.map { $0.checkout.path }
    }

    @discardableResult
    func reviewAccess(_ id: UUID, choice: ReviewChoice) -> Bool {
        guard case .reviewRequired(let current) = service, id == current,
              case .saved(var next, let data?) = storage else { return false }
        if choice == .clear || next.pairingID == nil { next.bind(nil) }
        if choice == .clear { next.enabled = false }
        // Authorizing this session must not restart a job queued under the old grant.
        if next.shareTaskRepositories == true { next.taskGrantID = UUID() }
        guard stillSaved(data), let verified = persist(next.limitingBrowserControl) else {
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
        taskAccess?.revoke()
        taskScope = nil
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
        refreshTaskAccess()
    }

    var checkout: URL? { configuration.repository?.checkout }
    var additionalCheckouts: [URL] { (configuration.additionalRepositories ?? []).map(\.checkout) }
    var isOptedIn: Bool { configuration.enabled }
    private var pairing: MobileChatPairing? {
        guard case .running(let connection) = service, case .paired(let device) = connection.enrollment else { return nil }
        return device
    }
    var hasPairedPhone: Bool { pairing != nil }
    var shareTaskRepositories: Bool {
        get { taskAccess != nil }
        set {
            guard hasPairedPhone, !newValue || checkout != nil, newValue != shareTaskRepositories else { return }
            var next = configuration
            next.shareTaskRepositories = newValue
            next.taskGrantID = newValue ? UUID() : nil
            save(next, revertingTo: newValue ? configuration : nil)
            refreshTaskAccess()
            MobileChatChangeSignal.shared.note(.list, .global)
        }
    }

    var pairedDeviceID: String? { pairing?.id }
    var shareOpenWorkspaces: Bool {
        get { configuration.shareOpenWorkspaces == true && hasPairedPhone }
        set {
            guard hasPairedPhone else { return }
            var next = configuration
            next.shareOpenWorkspaces = newValue
            save(next, revertingTo: newValue ? configuration : nil)
            MobileChatChangeSignal.shared.note(.list, .global)
        }
    }
    var shareGlobalChat: Bool {
        get { configuration.shareGlobalChat == true && hasPairedPhone }
        set {
            guard hasPairedPhone else { return }
            var next = configuration
            if !newValue || !shareGlobalChat { next.shareTerminalControl = false }
            next.shareGlobalChat = newValue
            save(next, revertingTo: newValue ? configuration : nil)
            MobileChatChangeSignal.shared.note(.list, .global)
        }
    }
    /// Whether the paired device may type into terminals, a grant of its own: Global Chat sharing alone lets it
    /// read terminals and message agents, not run commands in a shell.
    var shareTerminalControl: Bool {
        get { configuration.shareTerminalControl == true && shareGlobalChat }
        set {
            guard hasPairedPhone, shareGlobalChat else { return }
            var next = configuration
            next.shareTerminalControl = newValue
            save(next, revertingTo: newValue ? configuration : nil)
            MobileChatChangeSignal.shared.note(.list, .global)
        }
    }
    var canShareBrowserControl: Bool { shareTerminalControl && shareTaskRepositories }
    var shareBrowserControl: Bool {
        get { canShareBrowserControl && configuration.shareBrowserControl == true }
        set {
            guard canShareBrowserControl, shareBrowserControl != newValue else { return }
            var next = configuration
            next.shareBrowserControl = newValue
            save(next, revertingTo: newValue ? configuration : nil)
            MobileChatChangeSignal.shared.note(.global)
        }
    }
    var executable: URL {
        configuration.executable ?? Self.defaultExecutable
    }

    private static let defaultExecutable: URL = {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let locations = [
            home.appendingPathComponent(".local/bin/claude"),
            URL(fileURLWithPath: "/opt/homebrew/bin/claude"),
            URL(fileURLWithPath: "/usr/local/bin/claude"),
        ]
        return locations.first { FileManager.default.isExecutableFile(atPath: $0.path) } ?? locations[0]
    }()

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

    var canChooseExecutable: Bool {
        if case .stopped = service { return true }
        return false
    }

    func chooseRepository() async {
        guard canChooseRepository else { return }
        let revision = accessRevision
        guard let folder = await chooseFile(directory: true) else { return }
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
                _ = try MobileChatJobs.validatedRepositories(Self.jobConfigurations(next.repositories))
            }
            var updated = next
            var restricted = configuration
            let retained = Set(next.repositories.map(\.id))
            if !configuration.repositories.allSatisfy({ retained.contains($0.id) }) {
                if let primary = restricted.repository, !retained.contains(primary.id) {
                    restricted.repository = nil
                    restricted.additionalRepositories = nil
                    restricted.shareTaskRepositories = false
                } else {
                    restricted.additionalRepositories?.removeAll { !retained.contains($0.id) }
                }
                if configuration.shareTaskRepositories == true {
                    updated.taskGrantID = next.repository == nil ? nil : UUID()
                    restricted.taskGrantID = restricted.repository == nil ? nil : updated.taskGrantID
                }
            }
            if next.repository == nil { updated.shareTaskRepositories = false }
            save(updated, revertingTo: restricted, invalidateRequests: !byUltra)
            refreshTaskAccess()
            MobileChatChangeSignal.shared.note(.list, .global)
            issue = nil
        } catch {
            issue = .scopeUpdate
        }
    }

    func chooseExecutable() async {
        guard canChooseExecutable,
              let program = await chooseFile(directory: false), canChooseExecutable else { return }
        let executable = program.resolvingSymlinksInPath().standardizedFileURL
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: executable.path, isDirectory: &isDirectory),
              !isDirectory.boolValue, FileManager.default.isExecutableFile(atPath: executable.path) else {
            issue = .executable
            return
        }
        var next = configuration
        next.executable = executable
        issue = nil
        save(next, revertingTo: configuration)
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
            }, taskScope: { [weak self] owner in
                guard let self, self.activeConnectionID == id, self.pairing?.id == owner,
                      let scope = self.taskScope, scope.access.permits(owner) else { return nil }
                return scope
            }, globalRequest: { [weak self] owner, request, hostAuthorizes in
                guard let self, self.activeConnectionID == id, self.pairing?.id == owner,
                      self.shareGlobalChat else { return .failure(.disabled) }
                if case .terminalInput = request, !self.shareTerminalControl { return .failure(.unavailable) }
                if case .launchTask = request, !self.shareTerminalControl { return .failure(.unavailable) }
                let revision = self.accessRevision
                let authorized: @MainActor @Sendable () -> Bool = {
                    self.accessRevision === revision && self.activeConnectionID == id &&
                        self.pairing?.id == owner && self.shareGlobalChat
                }
                let reply = await GlobalChatController.shared.handle(request, isAuthorized: {
                    guard await hostAuthorizes() else { return false }
                    return await authorized()
                }, allowsTyping: { authorized() && self.shareTerminalControl },
                   allowsTasks: { authorized() && self.shareTaskRepositories }, globalAccess: revision)
                guard authorized() else {
                    return .failure(self.shareGlobalChat ? .unavailable : .disabled)
                }
                return reply.forPhone(sharingTasks: self.shareTaskRepositories)
            }) { [weak self] device in
                self?.deviceChanged(device, serviceID: id)
            }
            guard case .starting = service else {
                await host.close()
                return
            }
            PhonePushNotifier.shared.sharingPairingID = { [weak self] in
                guard let self, self.activeConnectionID == id, self.shareGlobalChat else { return nil }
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

    private func refreshTaskAccess() {
        taskAccess?.revoke()
        taskScope = nil
        guard configuration.shareTaskRepositories == true, let owner = pairing?.id,
              owner == configuration.pairingID, let primary = configuration.repository else { return }
        let access = MobileChatTaskAccess(owner: owner, grantID: configuration.taskGrantID)
        let configs = taskRepositories
        let listed = configs.map { MobileChatRepository(id: $0.id, name: $0.name) }
        taskScope = MobileChatTaskScope(access: access, repositories: listed, jobs: nil)
        let program = executable
        guard FileManager.default.isExecutableFile(atPath: program.path) else { return }
        Task {
            guard await Self.resolveRepository(primary.checkout) == primary.checkout, access.permits(owner) else { return }
            do {
                let jobs: MobileChatJobs
                if let existing = jobsByRepository[primary.id] {
                    jobs = existing
                } else {
                    jobs = try await Self.openJobs(repositoryID: primary.id, repositories: configs, program: program)
                    guard access.permits(owner) else { return }
                    jobsByRepository[primary.id] = jobs
                }
                try await jobs.activate(access, repositories: configs, executable: program)
                guard access.permits(owner) else { return }
                taskScope = MobileChatTaskScope(access: access, repositories: listed, jobs: jobs)
                MobileChatChangeSignal.shared.note(.list)
            } catch {
                if access.permits(owner) { issue = .scopeUpdate }
            }
        }
    }

    /// The repositories the owner granted task access to. Ultra names these by id; a task elsewhere is granted on Start.
    var taskRepositories: [MobileChatRepositoryConfiguration] {
        switch service {
        case .unavailable, .reviewRequired, .terminated: []
        default: Self.jobConfigurations(configuration.repositories)
        }
    }

    enum TaskGrantRefusal {
        /// Task Access is being changed in Settings, or the iPhone connection is starting or stopping.
        case busy
        /// Task Access already holds `MobileChatJobs.maximumWorkspaceRepositories` repositories.
        case full
        /// Task Access has no primary repository. Job storage and the iPhone's jobs runner are keyed by the primary,
        /// and Ultra never sets one.
        case noPrimary
        /// The jobs runner would reject the checkout, for example a folder name over its length limit.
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
        guard configuration.repositories.count < MobileChatJobs.maximumWorkspaceRepositories else { return .full }
        var next = configuration
        let repository = next.grant(checkout, byUltra: true)
        let proposed = Self.jobConfigurations(next.repositories + [repository])
        return (try? MobileChatJobs.validatedRepositories(proposed)) == nil ? .invalid : nil
    }

    /// Adds a canonical checkout Ultra started a task in to Task Access as an additional repository, so it shows in
    /// Settings and stays after the task ends. It never becomes the primary repository and is left out of the
    /// iPhone's workspace-wide tasks. A checkout that is already granted keeps its grant; nothing granted is ever
    /// removed to make room.
    func grantTaskRepository(_ checkout: URL) async -> TaskGrant {
        if let refusal = taskGrantRefusal(checkout) { return .refused(refusal) }
        if let existing = taskRepositories.first(where: { $0.checkout.path == checkout.path }) { return .granted(existing) }
        var next = configuration
        let repository = next.grant(checkout, byUltra: true)
        next.additionalRepositories = (next.additionalRepositories ?? []) + [repository]
        await applyTaskAccess(next, byUltra: true)
        return taskRepositories.first { $0.id == repository.id }.map(TaskGrant.granted) ?? .failed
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
        guard hasPairedPhone, shareOpenWorkspaces else { return nil }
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

    private enum IssueError: Error { case invalidCode, missingSupportDirectory }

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
                if checkouts.count > MobileChatJobs.maximumWorkspaceRepositories { return .limitExceeded }
            }
            return hasOpenRepository ? .available(checkouts) : .none
        }.value
    }

    private static func jobConfigurations(_ repositories: [Repository]) -> [MobileChatRepositoryConfiguration] {
        repositories.map {
            MobileChatRepositoryConfiguration(
                id: $0.id, name: $0.checkout.lastPathComponent, checkout: $0.checkout, grantedByUltra: $0.grantedByUltra == true
            )
        }
    }

    private static func openJobs(
        repositoryID: UUID, repositories: [MobileChatRepositoryConfiguration], program: URL
    ) async throws -> MobileChatJobs {
        try await Task.detached(priority: .userInitiated) {
            guard let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first,
                  let bundleID = Bundle.main.bundleIdentifier else {
                throw IssueError.missingSupportDirectory
            }
            let directory = support.appendingPathComponent("programa/companion", isDirectory: true)
                .appendingPathComponent(bundleID, isDirectory: true)
                .appendingPathComponent("jobs", isDirectory: true)
                .appendingPathComponent(repositoryID.uuidString, isDirectory: true)
            return try MobileChatJobs(directory: directory, repositories: repositories, claudeExecutable: program)
        }.value
    }

    private func chooseFile(directory: Bool) async -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = !directory
        panel.canChooseDirectories = directory
        panel.canCreateDirectories = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = directory ? checkout : executable.deletingLastPathComponent()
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
        refreshTaskAccess()
    }

    private func save(_ proposed: Configuration, revertingTo fallback: Configuration? = nil, invalidateRequests: Bool = true) {
        if case .stopped = service, !verifyBeforeEditing() { return }
        let next = proposed.limitingBrowserControl
        let restricted = fallback?.limitingBrowserControl
        if invalidateRequests { accessRevision.revoke() }
        defer {
            if invalidateRequests {
                accessRevision = GlobalProviderAuthorization(browserAccess: configuration.shareBrowserControl == true)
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
            LabeledContent(String(localized: "mobileChat.executable", defaultValue: "Claude Code")) {
                HStack {
                    pathLabel(model.executable)
                    Button(String(localized: "mobileChat.choose", defaultValue: "Choose")) {
                        Task { await model.chooseExecutable() }
                    }
                    .accessibilityLabel(String(localized: "mobileChat.chooseExecutable", defaultValue: "Choose Claude Code"))
                    .disabled(!model.canChooseExecutable)
                }
            }
        } header: {
            Text(SettingsItem.taskAccess.title())
        }
        .alert(item: $confirmation, content: alert(for:))

        Section {
            VStack(alignment: .leading, spacing: 8) { serviceControls }
                .frame(maxWidth: .infinity, alignment: .leading)
                .disabled(model.isApplyingTaskAccess)
                .settingsRow(.iphoneConnection)
            mobileAppDownloadLinks
            if let device = model.pairedDeviceID {
                Toggle(isOn: permission(\.shareOpenWorkspaces, for: device)) {
                    Text(String(localized: "mobileChat.shareWorkspaces", defaultValue: "Share Open Workspaces"))
                    Text(String(localized: "mobileChat.shareWorkspaces.detail", defaultValue: "Show workspace names and agent status in the Inbox on iPhone."))
                }
                Toggle(isOn: permission(\.shareGlobalChat, for: device)) {
                    Text(String(localized: "global.remote.enable", defaultValue: "Share Global Chat"))
                    Text(String(localized: "global.remote.detail", defaultValue: "Share chat, workspace activity and terminal output. Your phone can message agents, approve prompts and revert file changes."))
                }
                Toggle(isOn: permission(\.shareTerminalControl, for: device)) {
                    Text(String(localized: "mobileChat.shareTerminalControl", defaultValue: "Allow Typing in Terminals"))
                    Text(String(localized: "mobileChat.shareTerminalControl.detail", defaultValue: "Type commands and send keys to live terminals, including shells. Requires Share Global Chat."))
                }
                .disabled(!model.shareGlobalChat)
                Toggle(isOn: permission(\.shareTaskRepositories, for: device)) {
                    Text(String(localized: "mobileChat.shareTasks", defaultValue: "Share Task Repositories"))
                    Text(model.checkout == nil
                         ? String(localized: "mobileChat.shareTasks.empty", defaultValue: "Choose a repository under Task Access first.")
                         : String(localized: "mobileChat.shareTasks.detail", defaultValue: "Let this phone see and run tasks in all Task Access repositories. Starting a task in a new repository adds it to Task Access."))
                }
                .disabled(model.checkout == nil)
                Toggle(isOn: permission(\.shareBrowserControl, for: device)) {
                    Text(String(localized: "mobileChat.shareBrowserControl", defaultValue: "Allow Browsee Control"))
                    Text(String(localized: "mobileChat.shareBrowserControl.detail", defaultValue: "Let Global Chat read and control tabs on this Mac. Requires terminal typing, shared task repositories and access in Browsee."))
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
                message: Text(String(localized: "mobileChat.removeAll.message", defaultValue: "This turns off task sharing for your phone. Your files and worktrees stay on this Mac.")),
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
                ForEach(permissions, id: \.self) { name in Text(verbatim: name) }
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
            }
            Button(String(localized: "mobileChat.revoke", defaultValue: "Remove Access"), role: .destructive) {
                confirmation = .revoke
            }
        case .revoking(let device):
            LabeledContent(String(localized: "mobileChat.pairedDevice", defaultValue: "Paired Device")) {
                Text(verbatim: device.name)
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
                .lineLimit(1)
                .truncationMode(.middle)
                .help(url.path)
        } else {
            Text(String(localized: "mobileChat.noRepository", defaultValue: "No repository selected"))
                .foregroundStyle(.secondary)
        }
    }
}
