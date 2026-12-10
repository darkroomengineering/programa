import AppKit
import Combine
import Sparkle
import SwiftUI

/// Popover view that displays detailed update information and actions.
struct UpdatePopoverView: View {
    @ObservedObject var model: UpdateViewModel
    let dismiss: () -> Void

    init(model: UpdateViewModel, dismiss: @escaping () -> Void = {}) {
        self.model = model
        self.dismiss = dismiss
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            switch model.effectiveState {
            case .idle:
                if model.showsDetectedBackgroundUpdate,
                   let detectedItem = model.detectedUpdateItem {
                    DetectedBackgroundUpdateView(item: detectedItem, dismiss: dismiss)
                } else if let detectedVersion = model.detectedUpdateVersion,
                          model.showsDetectedBackgroundUpdate {
                    DetectedBackgroundUpdatePendingView(version: detectedVersion)
                } else {
                    EmptyView()
                }

            case .permissionRequest(let request):
                PermissionRequestView(request: request, dismiss: dismiss)

            case .checking(let checking):
                CheckingView(checking: checking, dismiss: dismiss)

            case .updateAvailable(let update):
                UpdateAvailableView(update: update, dismiss: dismiss)

            case .downloading(let download):
                DownloadingView(download: download, dismiss: dismiss)

            case .extracting(let extracting):
                ExtractingView(extracting: extracting)

            case .installing(let installing):
                InstallingView(installing: installing, dismiss: dismiss)

            case .notFound(let notFound):
                NotFoundView(notFound: notFound, dismiss: dismiss)

            case .error(let error):
                UpdateErrorView(error: error, dismiss: dismiss)
            }
        }
        .frame(width: 340)
    }
}

fileprivate struct UpdateMetadataView: View {
    let item: SUAppcastItem
    let labelWidth: CGFloat

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(String(localized: "update.popover.version", defaultValue: "Version:"))
                    .foregroundColor(.secondary)
                    .frame(width: labelWidth, alignment: .trailing)
                Text(item.displayVersionString)
            }
            .font(.system(size: 11))

            if item.contentLength > 0 {
                HStack(spacing: 6) {
                    Text(String(localized: "update.popover.size", defaultValue: "Size:"))
                        .foregroundColor(.secondary)
                        .frame(width: labelWidth, alignment: .trailing)
                    Text(ByteCountFormatter.string(fromByteCount: Int64(item.contentLength), countStyle: .file))
                }
                .font(.system(size: 11))
            }

            if let date = item.date {
                HStack(spacing: 6) {
                    Text(String(localized: "update.popover.released", defaultValue: "Released:"))
                        .foregroundColor(.secondary)
                        .frame(width: labelWidth, alignment: .trailing)
                    Text(date.formatted(date: .abbreviated, time: .omitted))
                }
                .font(.system(size: 11))
            }
        }
        .textSelection(.enabled)
    }
}

fileprivate struct UpdateChangelogSection: View {
    let item: SUAppcastItem?

    var body: some View {
        if let notes = UpdateViewModel.renderedReleaseNotes(from: item) {
            ScrollView {
                Text(notes)
                    .font(.system(size: 11.5))
                    .foregroundColor(.secondary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 240)
        }
    }
}

fileprivate struct UpdateReleaseNotesLink: View {
    let notes: UpdateState.ReleaseNotes

    var body: some View {
        Link(destination: notes.url) {
            HStack {
                Image(systemName: "doc.text")
                    .symbolRasterSize(11)
                Text(notes.label)
                    .font(.system(size: 11, weight: .medium))
                Spacer()
                Image(systemName: "arrow.up.right")
                    .symbolRasterSize(10)
            }
            .foregroundColor(.primary)
            .padding(12)
            .frame(maxWidth: .infinity)
            .background(Color(nsColor: .controlBackgroundColor))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

fileprivate struct DetectedBackgroundUpdateView: View {
    let item: SUAppcastItem
    let dismiss: () -> Void

    private let labelWidth: CGFloat = 60

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(String(localized: "update.popover.updateAvailable", defaultValue: "Update Available"))
                        .font(.system(size: 13, weight: .semibold))

                    UpdateMetadataView(item: item, labelWidth: labelWidth)
                    UpdateChangelogSection(item: item)
                }

                HStack(spacing: 8) {
                    Button(String(localized: "common.later", defaultValue: "Later")) {
                        dismiss()
                    }
                    .controlSize(.small)
                    .keyboardShortcut(.cancelAction)

                    Spacer()

                    Button(String(localized: "common.installAndRelaunch", defaultValue: "Install and Relaunch")) {
                        AppDelegate.shared?.attemptUpdate(nil)
                        dismiss()
                    }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
            }
            .padding(16)

            if let notes = UpdateState.ReleaseNotes(appcastItem: item) {
                Divider()
                UpdateReleaseNotesLink(notes: notes)
            }
        }
    }
}

fileprivate struct DetectedBackgroundUpdatePendingView: View {
    let version: String

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 8) {
                Text(String(localized: "update.popover.updateAvailable", defaultValue: "Update Available"))
                    .font(.system(size: 13, weight: .semibold))

                HStack(spacing: 6) {
                    Text(String(localized: "update.popover.version", defaultValue: "Version:"))
                        .foregroundColor(.secondary)
                        .frame(width: 60, alignment: .trailing)
                    Text(version)
                }
                .font(.system(size: 11))
            }

            HStack(spacing: 10) {
                ProgressView()
                    .controlSize(.small)
                Text(String(localized: "update.popover.checking", defaultValue: "Checking for updates…"))
                    .font(.system(size: 13))
            }
        }
        .padding(16)
    }
}

fileprivate struct PermissionRequestView: View {
    let request: UpdateState.PermissionRequest
    let dismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 8) {
                Text(String(localized: "update.popover.enableAutoUpdates", defaultValue: "Enable automatic updates?"))
                    .font(.system(size: 13, weight: .semibold))

                Text(String(localized: "update.popover.autoUpdatesDescription", defaultValue: "Programa can automatically check for updates in the background."))
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 8) {
                Button(String(localized: "common.notNow", defaultValue: "Not Now")) {
                    request.reply(SUUpdatePermissionResponse(
                        automaticUpdateChecks: false,
                        sendSystemProfile: false
                    ))
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Spacer()

                Button(String(localized: "common.allow", defaultValue: "Allow")) {
                    request.reply(SUUpdatePermissionResponse(
                        automaticUpdateChecks: true,
                        sendSystemProfile: false
                    ))
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(16)
    }
}

fileprivate struct CheckingView: View {
    let checking: UpdateState.Checking
    let dismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                ProgressView()
                    .controlSize(.small)
                Text(String(localized: "update.popover.checking", defaultValue: "Checking for updates…"))
                    .font(.system(size: 13))
            }

            HStack {
                Spacer()
                Button(String(localized: "common.cancel", defaultValue: "Cancel")) {
                    checking.cancel()
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                .controlSize(.small)
            }
        }
        .padding(16)
    }
}

fileprivate struct UpdateAvailableView: View {
    let update: UpdateState.UpdateAvailable
    let dismiss: () -> Void

    private let labelWidth: CGFloat = 60

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(String(localized: "update.popover.updateAvailable", defaultValue: "Update Available"))
                        .font(.system(size: 13, weight: .semibold))

                    UpdateMetadataView(item: update.appcastItem, labelWidth: labelWidth)
                    UpdateChangelogSection(item: update.appcastItem)
                }

                HStack(spacing: 8) {
                    Button(String(localized: "common.skip", defaultValue: "Skip")) {
                        update.reply(.skip)
                        dismiss()
                    }
                    .controlSize(.small)

                    Button(String(localized: "common.later", defaultValue: "Later")) {
                        update.reply(.dismiss)
                        dismiss()
                    }
                    .controlSize(.small)
                    .keyboardShortcut(.cancelAction)

                    Spacer()

                    Button(String(localized: "common.installAndRelaunch", defaultValue: "Install and Relaunch")) {
                        update.reply(.install)
                        dismiss()
                    }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
            }
            .padding(16)

            if let notes = update.releaseNotes {
                Divider()
                UpdateReleaseNotesLink(notes: notes)
            }
        }
    }
}

fileprivate struct DownloadingView: View {
    let download: UpdateState.Downloading
    let dismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 8) {
                Text(String(localized: "update.popover.downloadingUpdate", defaultValue: "Downloading Update"))
                    .font(.system(size: 13, weight: .semibold))

                if let expectedLength = download.expectedLength, expectedLength > 0 {
                    let progress = min(1, max(0, Double(download.progress) / Double(expectedLength)))
                    VStack(alignment: .leading, spacing: 6) {
                        ProgressView(value: progress)
                        Text(String(format: "%.0f%%", progress * 100))
                            .font(.system(size: 11).monospacedDigit())
                            .foregroundColor(.secondary)
                    }
                } else {
                    ProgressView()
                        .controlSize(.small)
                }
            }

            HStack {
                Spacer()
                Button(String(localized: "common.cancel", defaultValue: "Cancel")) {
                    download.cancel()
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                .controlSize(.small)
            }
        }
        .padding(16)
    }
}

fileprivate struct ExtractingView: View {
    let extracting: UpdateState.Extracting

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(String(localized: "update.popover.preparingUpdate", defaultValue: "Preparing Update"))
                .font(.system(size: 13, weight: .semibold))

            VStack(alignment: .leading, spacing: 6) {
                ProgressView(value: min(1, max(0, extracting.progress)), total: 1.0)
                Text(String(format: "%.0f%%", min(1, max(0, extracting.progress)) * 100))
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundColor(.secondary)
            }
        }
        .padding(16)
    }
}

fileprivate struct InstallingView: View {
    let installing: UpdateState.Installing
    let dismiss: () -> Void
    @State private var midTurnAgentCount: Int?
    @State private var midTurnAgentCounts = InstallingView.observeMidTurnAgentCount()

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(headerTitle)
                        .font(.system(size: 13, weight: .semibold))

                    if let item = installing.appcastItem {
                        UpdateMetadataView(item: item, labelWidth: 60)
                    }

                    UpdateChangelogSection(item: installing.appcastItem)

                    Text(restartMessage)
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                HStack {
                    Button(String(localized: "common.later", defaultValue: "Later")) {
                        installing.dismiss()
                        dismiss()
                    }
                    .keyboardShortcut(.cancelAction)
                    .controlSize(.small)

                    Spacer()

                    Button(String(localized: "common.restartToUpdate", defaultValue: "Restart to Update")) {
                        installing.retryTerminatingApplication()
                        dismiss()
                    }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
            }
            .padding(16)

            if let item = installing.appcastItem,
               let notes = UpdateState.ReleaseNotes(appcastItem: item) {
                Divider()
                UpdateReleaseNotesLink(notes: notes)
            }
        }
        .onReceive(midTurnAgentCounts) { midTurnAgentCount = $0 }
    }

    private var headerTitle: String {
        if let version = installing.appcastItem.flatMap({ UpdateViewModel.normalizedDetectedUpdateVersion(from: $0.displayVersionString) }) {
            return String(localized: "update.popover.versionHeader", defaultValue: "Programa \(version)")
        }
        return String(localized: "update.popover.updateAvailable", defaultValue: "Update Available")
    }

    private var restartMessage: String {
        switch midTurnAgentCount {
        case nil:
            return String(localized: "update.popover.restartRequired.message", defaultValue: "The update is ready. Please restart the application to complete the installation.")
        case 0:
            return String(localized: "update.popover.noActiveAgents", defaultValue: "No active agents detected")
        case let count?:
            return String(localized: "update.popover.agentsStillWorking", defaultValue: "\(count) agents are still working")
        }
    }

    @MainActor
    private static func observeMidTurnAgentCount() -> AnyPublisher<Int, Never> {
        guard let app = AppDelegate.shared else {
            return Empty().eraseToAnyPublisher()
        }

        return NotificationCenter.default.publisher(for: .mainWindowContextsDidChange, object: app)
            .map { _ in () }
            .prepend(())
            .map { _ in
                Publishers.MergeMany(app.mainWindowContexts.values.map { context in
                    context.tabManager.$tabs
                        .map { tabs in
                            Publishers.MergeMany(tabs.map { workspace in
                                workspace.$panelAgentPresence
                                    .map(midTurnCount)
                                    .removeDuplicates()
                                    .dropFirst()
                                    .map { _ in () }
                            })
                            .prepend(())
                        }
                        .switchToLatest()
                })
                .prepend(())
            }
            .switchToLatest()
            // @Published emits before its storage changes. Read the settled window and workspace state.
            .receive(on: DispatchQueue.main)
            .map { _ in
                app.mainWindowContexts.values.reduce(0) { count, context in
                    count + context.tabManager.tabs.reduce(0) { $0 + midTurnCount($1.panelAgentPresence) }
                }
            }
            .removeDuplicates()
            .eraseToAnyPublisher()
    }

    private static func midTurnCount(_ presences: [UUID: AgentPresence]) -> Int {
        // The trusted route state counts too: unsigned terminal output can set the displayed state to idle.
        presences.values.count { presence in
            [presence.state, presence.route?.state].contains { $0 == .working || $0 == .blocked }
        }
    }
}

fileprivate struct NotFoundView: View {
    let notFound: UpdateState.NotFound
    let dismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 8) {
                Text(String(localized: "update.popover.noUpdatesFound", defaultValue: "No Updates Found"))
                    .font(.system(size: 13, weight: .semibold))

                Text(String(localized: "update.popover.noUpdatesFound.message", defaultValue: "You're already running the latest version."))
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Spacer()
                Button(String(localized: "common.ok", defaultValue: "OK")) {
                    notFound.acknowledgement()
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .controlSize(.small)
            }
        }
        .padding(16)
    }
}

fileprivate struct UpdateErrorView: View {
    let error: UpdateState.Error
    let dismiss: () -> Void

    var body: some View {
        let title = UpdateViewModel.userFacingErrorTitle(for: error.error)
        let message = UpdateViewModel.userFacingErrorMessage(for: error.error)
        let details = UpdateViewModel.errorDetails(
            for: error.error,
            technicalDetails: error.technicalDetails,
            feedURLString: error.feedURLString
        )

        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .symbolRasterSize(13)
                        .foregroundColor(.orange)
                    Text(title)
                        .font(.system(size: 13, weight: .semibold))
                }

                Text(message)
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text(String(localized: "update.popover.details", defaultValue: "Details"))
                    .font(.system(size: 11, weight: .semibold))
                ScrollView(.vertical) {
                    Text(details)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                }
                .frame(maxHeight: 300)
            }

            HStack(spacing: 8) {
                Button(String(localized: "common.copyDetails", defaultValue: "Copy Details")) {
                    let pasteboard = NSPasteboard.general
                    pasteboard.clearContents()
                    pasteboard.setString(details, forType: .string)
                }
                .controlSize(.small)

                Button(String(localized: "common.ok", defaultValue: "OK")) {
                    error.dismiss()
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                .controlSize(.small)

                Spacer()

                Button(String(localized: "common.retry", defaultValue: "Retry")) {
                    error.retry()
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .controlSize(.small)
            }
        }
        .padding(16)
    }
}
