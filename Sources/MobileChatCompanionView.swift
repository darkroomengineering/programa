import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import SwiftUI

@MainActor
@Observable
final class MobileChatCompanionModel {
    static let shared = MobileChatCompanionModel()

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
        case paired(String)
        case revoking(String)
    }

    struct Connection {
        let id: UUID
        let host: any MobileChatHosting
        var enrollment: Enrollment
    }

    enum Service {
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
    private var configuration: Configuration
    @ObservationIgnored private var jobsByRepository: [UUID: MobileChatJobs] = [:]
    private var scopeEdit = ScopeEdit.idle
    private(set) var service: Service = .stopped {
        didSet { MacAwakeKeeper.noteChange() }
    }
    private(set) var issue: Issue?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        configuration = defaults.data(forKey: Self.defaultsKey)
            .flatMap { try? JSONDecoder().decode(Configuration.self, from: $0) } ?? Configuration()
    }

    func attachRunningConnectionForTesting(id: UUID = UUID(), host: any MobileChatHosting, enrollment: Enrollment) {
        service = .running(Connection(id: id, host: host, enrollment: enrollment))
    }

    var checkout: URL? { configuration.repository?.checkout }
    var additionalCheckouts: [URL] { (configuration.additionalRepositories ?? []).map(\.checkout) }
    var isOptedIn: Bool { configuration.enabled }
    var hasPairedPhone: Bool {
        guard case .running(let connection) = service, case .paired = connection.enrollment else { return false }
        return true
    }
    /// Unified Remote Control toggle: enables viewing workspaces, Ultron Global Chat, and typing/launching tasks
    /// from the paired device in one switch.
    var remoteControlEnabled: Bool {
        get { shareGlobalChat && shareOpenWorkspaces && shareTerminalControl }
        set {
            guard hasPairedPhone else { return }
            configuration.shareOpenWorkspaces = newValue
            configuration.shareGlobalChat = newValue
            configuration.shareTerminalControl = newValue
            save()
            MobileChatChangeSignal.shared.note(.list, .global)
        }
    }
    var shareOpenWorkspaces: Bool {
        get { configuration.shareOpenWorkspaces ?? false }
        set {
            guard hasPairedPhone else { return }
            configuration.shareOpenWorkspaces = newValue
            save()
            MobileChatChangeSignal.shared.note(.list, .global)
        }
    }
    var shareGlobalChat: Bool {
        get { configuration.shareGlobalChat == true && hasPairedPhone }
        set {
            guard hasPairedPhone else { return }
            configuration.shareGlobalChat = newValue
            if !newValue { configuration.shareTerminalControl = nil }
            save()
            MobileChatChangeSignal.shared.note(.list, .global)
        }
    }
    /// Whether the paired device may type into terminals, a grant of its own: Global Chat sharing alone lets it
    /// read terminals and message agents, not run commands in a shell.
    var shareTerminalControl: Bool {
        get { configuration.shareTerminalControl == true && shareGlobalChat }
        set {
            guard hasPairedPhone, shareGlobalChat else { return }
            configuration.shareTerminalControl = newValue
            save()
            MobileChatChangeSignal.shared.note(.list, .global)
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
        case .starting, .stopping:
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
        let connectionID = activeConnectionID
        guard let folder = await chooseFile(directory: true) else { return }
        let root = await Self.resolveRepository(folder)
        guard canChooseRepository, activeConnectionID == connectionID else { return }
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

    func autoSeedRepositoriesIfNeeded() async {
        guard configuration.repository == nil, canChangeTaskAccess else { return }
        let connectionID = activeConnectionID
        let directories = openWorkspaceDirectories()
        guard !directories.isEmpty else { return }
        scopeEdit = .resolving
        let open = await Self.resolveOpenRepositories(directories, anchor: nil)
        guard scopeEdit == .resolving else { return }
        scopeEdit = .idle
        guard configuration.repository == nil, acceptsScopeChanges, activeConnectionID == connectionID else { return }
        guard case .available(let checkouts) = open, let primary = checkouts.first else { return }
        var next = configuration
        next.repository = next.grant(primary)
        let additional = checkouts.dropFirst().map { next.grant($0) }
        next.additionalRepositories = additional.isEmpty ? nil : additional
        await applyTaskAccess(next, reportError: false)
    }

    func useOpenWorkspaces() async {
        guard canChangeTaskAccess else { return }
        let connectionID = activeConnectionID
        let anchor = checkout
        let directories = openWorkspaceDirectories()
        scopeEdit = .resolving
        defer { scopeEdit = .idle }
        let open = await Self.resolveOpenRepositories(directories, anchor: anchor)
        guard acceptsScopeChanges, activeConnectionID == connectionID else { return }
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

    private func applyTaskAccess(_ next: Configuration, reportError: Bool = true) async {
        scopeEdit = .applying
        defer { scopeEdit = .idle }
        do {
            if next.repository != nil {
                _ = try MobileChatJobs.validatedRepositories(Self.jobConfigurations(next.repositories))
            }
            if let primary = next.repository, case .running(let connection) = service,
               FileManager.default.isExecutableFile(atPath: executable.path) {
                let jobs = try await legacyJobs(for: primary, repositories: next.repositories)
                if case .running(let current) = service, current.id == connection.id {
                    await current.host.setJobs(jobs)
                }
            }
            configuration.repository = next.repository
            configuration.additionalRepositories = next.additionalRepositories
            configuration.repositoryIDs = next.repositoryIDs
            save()
            MobileChatChangeSignal.shared.note(.list, .global)
            issue = nil
        } catch {
            if reportError {
                issue = .scopeUpdate
            }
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
        configuration.executable = executable
        issue = nil
        save()
    }

    func resumeIfEnabled() async {
        guard configuration.enabled else { return }
        await enable()
    }

    func enable() async {
        guard case .stopped = service, scopeEdit == .idle else { return }
        service = .starting
        issue = nil
        let id = UUID()
        do {
            let jobs: MobileChatJobs?
            if let repository = configuration.repository,
               FileManager.default.isExecutableFile(atPath: executable.path),
               await Self.resolveRepository(repository.checkout) == repository.checkout {
                jobs = try await legacyJobs(for: repository, repositories: configuration.repositories)
            } else {
                jobs = nil
            }
            let host = try await MobileChatHost.start(jobs: jobs, openWorkspaces: { [weak self] in
                self?.openWorkspaces()
            }, taskRepositories: { [weak self] in
                self?.taskRepositories.map { MobileChatRepository(id: $0.id, name: $0.name) } ?? []
            }, globalRequest: { [weak self] request, hostAuthorizes in
                guard let self, self.activeConnectionID == id, self.shareGlobalChat else { return .failure(.disabled) }
                var needsControl = false
                if case .terminalInput = request { needsControl = true }
                guard !needsControl || self.shareTerminalControl else { return .failure(.unavailable) }
                // Held only while this request runs. Sharing is read again after the host's check,
                // since the owner can turn it off while that await is pending.
                return await GlobalChatController.shared.handle(request, isAuthorized: {
                    let shared = await MainActor.run {
                        self.activeConnectionID == id && self.shareGlobalChat && (!needsControl || self.shareTerminalControl)
                    }
                    return shared ? await hostAuthorizes() : false
                }, allowsTyping: { self.activeConnectionID == id && self.shareGlobalChat })
            }) { [weak self] name in
                Task { @MainActor in
                    self?.deviceChanged(name, serviceID: id)
                }
            }
            PhonePushNotifier.shared.isSharing = { [weak self] in
                self?.activeConnectionID == id && self?.shareGlobalChat == true
            }
            let name = await host.pairedDeviceName()
            if name == nil {
                configuration.shareOpenWorkspaces = nil
                configuration.shareGlobalChat = nil
                configuration.shareTerminalControl = nil
            }
            configuration.enabled = true
            save()
            service = .running(Connection(id: id, host: host, enrollment: name.map(Enrollment.paired) ?? .unpaired))
            if configuration.repository == nil {
                await autoSeedRepositoriesIfNeeded()
            }
        } catch {
            service = .stopped
            issue = .start
        }
    }

    private func legacyJobs(for primary: Repository, repositories: [Repository]) async throws -> MobileChatJobs {
        let configs = Self.jobConfigurations(repositories)
        let program = executable
        if let existing = jobsByRepository[primary.id] {
            try await existing.updateClaudeExecutable(program)
            try await existing.updateRepositories(configs)
            return existing
        }
        let jobs = try await Self.openJobs(repositoryID: primary.id, repositories: configs, program: program)
        jobsByRepository[primary.id] = jobs
        return jobs
    }

    /// The repositories the owner granted task access to. Ultra names these by id; a task elsewhere is granted on Start.
    var taskRepositories: [MobileChatRepositoryConfiguration] { Self.jobConfigurations(configuration.repositories) }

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
        if taskRepositories.contains(where: { $0.checkout.path == checkout.path }) { return nil }
        guard configuration.repository != nil else { return .noPrimary }
        guard canChangeTaskAccess else { return .busy }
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
        if let existing = taskRepositories.first(where: { $0.checkout.path == checkout.path }) { return .granted(existing) }
        if let refusal = taskGrantRefusal(checkout) { return .refused(refusal) }
        var next = configuration
        let repository = next.grant(checkout, byUltra: true)
        next.additionalRepositories = (next.additionalRepositories ?? []) + [repository]
        await applyTaskAccess(next)
        return taskRepositories.first { $0.id == repository.id }.map(TaskGrant.granted) ?? .failed
    }

    func disable() async {
        guard !isApplyingTaskAccess else { return }
        let connection: Connection?
        switch service {
        case .running(let current): connection = current
        case .stopped where configuration.enabled: connection = nil
        default: return
        }

        service = .stopping
        configuration.shareOpenWorkspaces = nil
        configuration.shareGlobalChat = nil
                configuration.shareTerminalControl = nil
        save()
        do {
            if let connection {
                await connection.host.cancelInvitation()
                try await connection.host.revoke()
            } else {
                try await Task.detached(priority: .userInitiated) {
                    try MobileChatHost.revokePersistedDevice()
                }.value
            }
            configuration.enabled = false
            save()
            await connection?.host.close()
            service = .stopped
            issue = nil
        } catch {
            if var restored = connection {
                let name = await restored.host.pairedDeviceName()
                restored.enrollment = name.map(Enrollment.paired) ?? .unpaired
                service = .running(restored)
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
              case .paired(let name) = connection.enrollment else { return }
        connection.enrollment = .revoking(name)
        service = .running(connection)
        configuration.shareOpenWorkspaces = nil
        configuration.shareGlobalChat = nil
                configuration.shareTerminalControl = nil
        save()
        issue = nil
        do {
            try await connection.host.revoke()
            deviceChanged(nil, serviceID: connection.id)
        } catch {
            guard case .running(var current) = service, current.id == connection.id else { return }
            current.enrollment = .paired(name)
            service = .running(current)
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

    func deviceChanged(_ name: String?, serviceID: UUID) {
        guard case .running(var current) = service, current.id == serviceID else { return }
        let wasPaired: Bool
        if case .paired = current.enrollment {
            wasPaired = true
        } else {
            wasPaired = false
        }
        current.enrollment = name.map(Enrollment.paired) ?? .unpaired
        service = .running(current)
        if name != nil {
            if configuration.shareGlobalChat == nil
                && configuration.shareOpenWorkspaces == nil
                && configuration.shareTerminalControl == nil {
                configuration.shareOpenWorkspaces = true
                configuration.shareGlobalChat = true
                configuration.shareTerminalControl = true
                save()
                MobileChatChangeSignal.shared.note(.list, .global)
            }
            if !wasPaired && configuration.repository == nil {
                Task { await self.autoSeedRepositoriesIfNeeded() }
            }
        }
    }

    private func expireInvitation(_ invitationID: UUID) {
        guard case .running(var current) = service, case .invitation(let invitation) = current.enrollment,
              invitation.id == invitationID else { return }
        current.enrollment = .unpaired
        service = .running(current)
    }

    private func save() {
        if let data = try? JSONEncoder().encode(configuration) {
            defaults.set(data, forKey: Self.defaultsKey)
        }
    }
}

struct MobileChatCompanionSettings: View {
    private enum Confirmation: Identifiable {
        case revoke
        case disable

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
            if model.hasPairedPhone {
                Toggle(isOn: Binding(get: { model.remoteControlEnabled }, set: { model.remoteControlEnabled = $0 })) {
                    Text(String(localized: "mobileChat.remoteControl", defaultValue: "Enable Mobile Remote Control"))
                    Text(String(localized: "mobileChat.remoteControl.detail", defaultValue: "Your paired phone can view open workspaces, approve prompts, type in live terminals, launch tasks, and use Ultron."))
                }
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
        case .paired(let name):
            LabeledContent(String(localized: "mobileChat.pairedDevice", defaultValue: "Paired Device")) {
                Text(verbatim: name)
            }
            Button(String(localized: "mobileChat.revoke", defaultValue: "Remove Access"), role: .destructive) {
                confirmation = .revoke
            }
        case .revoking(let name):
            LabeledContent(String(localized: "mobileChat.pairedDevice", defaultValue: "Paired Device")) {
                Text(verbatim: name)
            }
            ProgressView(String(localized: "mobileChat.revoking", defaultValue: "Removing access…"))
        }
    }

    private func invitationView(_ invitation: MobileChatCompanionModel.Invitation) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(String(localized: "mobileChat.scan", defaultValue: "Scan this code in Programa on your phone. Pairing enables Mobile Remote Control (viewing workspaces, approving prompts, typing in terminals, launching tasks, and using Ultron), which you can pause or revoke anytime."))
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
