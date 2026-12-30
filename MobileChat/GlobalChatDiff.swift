import Foundation
import Observation

/// A terminal's uncommitted changes, read-only. The Mac builds it from the Review panel's diff and keeps it well
/// under `MobileChatWire.maximumResponseBytes`: files and lines past the caps are replaced by a note, never sent.
nonisolated struct GlobalChatDiff: Codable, Sendable, Equatable {
    enum Note: String, Codable, Sendable { case notRepository, failed }

    enum Status: String, Codable, Sendable { case added, modified, deleted, renamed }

    /// Why a file shows no hunks, or a cut one shows only some.
    enum Skip: String, Codable, Sendable { case binary, tooLarge, untracked, truncated }

    struct Hunk: Codable, Sendable, Equatable {
        let header: String
        /// One string per line: a space, "+" or "-", then the line's text.
        let lines: [String]
    }

    struct File: Codable, Sendable, Equatable, Identifiable {
        var id: String { path }
        let path: String
        let oldPath: String?
        let status: Status
        let additions: Int
        let deletions: Int
        var hunks: [Hunk]
        var skip: Skip?
        /// Names the changes this file had when the Mac built the diff. Revert sends it back and the Mac refuses
        /// when the file has changed since. Nil from older Macs.
        var revision: String? = nil
    }

    /// A review comment on the new-file line range of a file, pending until sent to the agent.
    struct Comment: Codable, Sendable, Equatable, Identifiable {
        let id: UUID
        let filePath: String
        let startLine: Int
        let endLine: Int
        let text: String
        let isStale: Bool
    }

    /// The editor keeps its original target even if the terminal changes folders while it is open.
    @MainActor @Observable final class CommentDraft: Identifiable {
        private let workspaceID: UUID
        private let surfaceID: UUID
        private let worktree: String?
        let path: String
        let line: Int
        var text = ""

        init(diff: GlobalChatDiff, path: String, line: Int) {
            workspaceID = diff.workspaceID
            surfaceID = diff.surfaceID
            worktree = diff.worktree
            self.path = path
            self.line = line
        }

        func matches(_ diff: GlobalChatDiff) -> Bool {
            workspaceID == diff.workspaceID && surfaceID == diff.surfaceID && worktree == diff.worktree
                && diff.files.contains { $0.path == path }
        }

        func request(in diff: GlobalChatDiff) -> GlobalChatRequest? {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, matches(diff) else { return nil }
            return .reviewComment(
                workspaceID: workspaceID, surfaceID: surfaceID, filePath: path,
                startLine: line, endLine: line, text: trimmed, worktree: worktree
            )
        }
    }

    let workspaceID: UUID
    let surfaceID: UUID
    var files: [File]
    /// Changed files the Mac left out to stay under the size cap.
    var omittedFiles: Int
    var note: Note?
    /// The pending review comments. Nil from older Macs.
    var comments: [Comment]? = nil
    /// Names the worktree the diff was read from, without its path. Nil outside one and from older Macs.
    var worktree: String? = nil
}

extension GlobalChatDiff.Hunk {
    /// The new-file line each entry of `lines` is anchored to, the numbering the Review panel's comments use. A
    /// removed line has no new-file line, so it takes the nearest one before it. Empty when the header has no
    /// new-file start.
    nonisolated var newLineNumbers: [Int] {
        guard let plus = header.split(separator: " ").first(where: { $0.hasPrefix("+") }),
              let start = Int(plus.dropFirst().split(separator: ",").first ?? "") else { return [] }
        var next = start
        return lines.map { line in
            if line.first == "-" { return max(next - 1, 1) }
            defer { next += 1 }
            return max(next, 1)
        }
    }
}

#if os(iOS)
import SwiftUI

/// The diff sheet content. With `actions` it also takes line comments, sends them to the agent, asks the agent to
/// fix a file and reverts a file; the Mac answers each with the refreshed diff.
struct GlobalChatDiffView: View {
    private enum ActionState {
        case ready, refreshing, running, sent(String), failed(GlobalChatIssue)

        var message: String? {
            switch self {
            case .ready, .refreshing, .running: nil
            case let .sent(message): message
            case let .failed(issue): issue.actionLabel
            }
        }
    }

    private struct RevertAsk: Identifiable {
        let id = UUID()
        let path: String
        let revision: String
        let worktree: String?
    }

    let isVisible: Bool
    let actions: Bool
    let workspaceID: UUID
    let surfaceID: UUID
    let request: @MainActor (GlobalChatRequest) async -> GlobalChatResponse
    @State private var response: GlobalChatResponse?
    @State private var draft: GlobalChatDiff.CommentDraft?
    @State private var revertAsk: RevertAsk?
    @State private var actionState = ActionState.ready

    private var working: Bool {
        if case .running = actionState { return true }
        return false
    }

    var body: some View {
        Group {
            switch response {
            case let .diff(diff): content(diff)
            case .failure(.stale):
                ContentUnavailableView {
                    Label(GlobalChatIssue.stale.actionLabel, systemImage: "doc.plaintext")
                } actions: { reloadButton }
            case let .failure(issue): ContentUnavailableView(issue.diffLabel, systemImage: "doc.plaintext")
            case .none, .snapshot, .messages, .terminal, .liveTerminal: ProgressView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle(String(localized: "global.diff.title", defaultValue: "Changes"))
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .task(id: isVisible) {
            guard isVisible, !working else { return }
            actionState = .refreshing
            let result = await request(.diff(workspaceID: workspaceID, surfaceID: surfaceID))
            guard !Task.isCancelled, case .refreshing = actionState else { return }
            actionState = .ready
            response = result
        }
        .sheet(item: $draft) { draft in commentSheet(draft) }
        .confirmationDialog(
            String(localized: "global.diff.revert.title", defaultValue: "Revert this file?"),
            isPresented: Binding(get: { revertAsk != nil }, set: { if !$0 { revertAsk = nil } }),
            titleVisibility: .visible, presenting: revertAsk
        ) { ask in
            Button(String(localized: "global.diff.revert.confirm", defaultValue: "Revert"), role: .destructive) {
                run(.revertFile(
                    workspaceID: workspaceID, surfaceID: surfaceID, filePath: ask.path, revision: ask.revision, worktree: ask.worktree
                ))
            }
        } message: { ask in
            Text(String(
                localized: "global.diff.revert.message",
                defaultValue: "This discards your changes to \(ask.path) and restores the last commit. It can’t be undone."
            ))
        }
        .alert(
            actionState.message ?? "", isPresented: Binding(
                get: { draft == nil && actionState.message != nil },
                set: { if !$0, !working { actionState = .ready } }
            )
        ) {
            if case .failed(.stale) = actionState { reloadButton }
            Button(String(localized: "global.diff.ok", defaultValue: "OK"), role: .cancel) {}
        }
    }

    private var reloadButton: some View {
        Button(String(localized: "global.diff.reload", defaultValue: "Reload")) {
            run(.diff(workspaceID: workspaceID, surfaceID: surfaceID))
        }
        .disabled(working)
    }

    private func run(_ action: GlobalChatRequest, sent: String? = nil, onSuccess: (() -> Void)? = nil) {
        guard !working else { return }
        actionState = .running
        Task {
            let result = await request(action)
            switch result {
            case let .diff(diff):
                response = .diff(diff)
                actionState = sent.map(ActionState.sent) ?? .ready
                onSuccess?()
            case let .failure(issue): actionState = .failed(issue)
            case .snapshot, .messages, .terminal, .liveTerminal: actionState = .failed(.unavailable)
            }
        }
    }

    private func commentSheet(_ draft: GlobalChatDiff.CommentDraft) -> some View {
        // The text field can read its binding during dismissal, after the sheet item clears.
        @Bindable var editor = draft
        let target: GlobalChatDiff? = if case let .diff(diff) = response, draft.matches(diff) { diff } else { nil }
        return NavigationStack {
            Form {
                Section {
                    TextField(
                        String(localized: "global.diff.comment.placeholder", defaultValue: "What should change here?"),
                        text: $editor.text, axis: .vertical
                    )
                    .lineLimit(3...8)
                    .disabled(working)
                } header: {
                    Text(verbatim: "\(draft.path):\(draft.line)").textCase(nil)
                }
                if case let .failed(issue) = actionState {
                    Text(issue.actionLabel)
                    if issue == .stale { reloadButton }
                } else if target == nil, !working {
                    Text(GlobalChatIssue.stale.actionLabel)
                    reloadButton
                }
            }
            .navigationTitle(String(localized: "global.diff.comment.title", defaultValue: "Comment"))
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(String(localized: "global.diff.comment.cancel", defaultValue: "Cancel")) {
                        actionState = .ready
                        self.draft = nil
                    }
                    .disabled(working)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(String(localized: "global.diff.comment.add", defaultValue: "Add")) {
                        guard let target, let command = draft.request(in: target) else { return }
                        run(command) { self.draft = nil }
                    }
                    .disabled(working || target == nil || draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .presentationDetents([.medium])
        .interactiveDismissDisabled(working || !draft.text.isEmpty || actionState.message != nil)
    }

    @ViewBuilder private func content(_ diff: GlobalChatDiff) -> some View {
        if let note = diff.note {
            ContentUnavailableView(
                note == .notRepository
                    ? String(localized: "global.diff.notRepository", defaultValue: "This terminal isn’t in a git repository.")
                    : String(localized: "global.diff.failed", defaultValue: "Programa couldn’t read the changes. Try again."),
                systemImage: "doc.plaintext"
            )
        } else if diff.files.isEmpty && (diff.comments ?? []).isEmpty {
            ContentUnavailableView(
                String(localized: "global.diff.empty", defaultValue: "No uncommitted changes."), systemImage: "checkmark.circle"
            )
        } else {
            List {
                ForEach(diff.files) { file in
                    Section { fileBody(file, diff: diff) } header: { fileHeader(file, worktree: diff.worktree) }
                }
                let shown = Set(diff.files.map(\.path))
                let others = (diff.comments ?? []).filter { !shown.contains($0.filePath) }
                if !others.isEmpty {
                    Section {
                        ForEach(others) { comment in commentRow(comment, showsPath: true, worktree: diff.worktree) }
                    } header: {
                        Text(String(localized: "global.diff.comment.others", defaultValue: "Comments on other files")).textCase(nil)
                    }
                }
                if diff.omittedFiles > 0 {
                    Text(String(
                        localized: "global.diff.omitted",
                        defaultValue: "\(diff.omittedFiles) more changed files not shown. Open the Review panel on your Mac to see them."
                    ))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                }
            }
            .listStyle(.plain)
            .disabled(working)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if actions, let comments = diff.comments, !comments.isEmpty {
                    Button {
                        run(
                            .reviewSend(workspaceID: workspaceID, surfaceID: surfaceID, worktree: diff.worktree),
                            sent: String(localized: "global.diff.sent", defaultValue: "Sent to the agent.")
                        )
                    } label: {
                        Text(comments.count == 1
                            ? String(localized: "global.diff.send.one", defaultValue: "Send 1 comment to the agent")
                            : String(localized: "global.diff.send.many", defaultValue: "Send \(comments.count) comments to the agent"))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .padding()
                    .background(.bar)
                }
            }
        }
    }

    private func fileHeader(_ file: GlobalChatDiff.File, worktree: String?) -> some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: file.path)
                    .font(.system(.subheadline, design: .monospaced, weight: .semibold))
                    .foregroundStyle(.primary)
                    .textCase(nil)
                HStack(spacing: 8) {
                    if let oldPath = file.oldPath, oldPath != file.path {
                        Text(String(localized: "global.diff.renamedFrom", defaultValue: "Renamed from \(oldPath)"))
                    }
                    if file.additions > 0 { Text(verbatim: "+\(file.additions)").foregroundStyle(.green) }
                    if file.deletions > 0 { Text(verbatim: "−\(file.deletions)").foregroundStyle(.red) }
                }
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .textCase(nil)
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 0)
            if actions, file.skip != .untracked {
                Menu {
                    Button(String(localized: "global.diff.askFix", defaultValue: "Ask the Agent to Fix")) {
                        run(
                            .askToFix(workspaceID: workspaceID, surfaceID: surfaceID, filePath: file.path, worktree: worktree),
                            sent: String(localized: "global.diff.sent", defaultValue: "Sent to the agent.")
                        )
                    }
                    if let revision = file.revision, file.status == .modified || file.status == .deleted {
                        Button(String(localized: "global.diff.revert", defaultValue: "Revert This File"), role: .destructive) {
                            revertAsk = RevertAsk(path: file.path, revision: revision, worktree: worktree)
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .frame(minWidth: 44, minHeight: 44)
                }
                .accessibilityLabel(String(localized: "global.diff.fileActions", defaultValue: "File Actions"))
            }
        }
    }

    @ViewBuilder private func fileBody(_ file: GlobalChatDiff.File, diff: GlobalChatDiff) -> some View {
        ForEach(Array(file.hunks.enumerated()), id: \.offset) { _, hunk in
            Text(verbatim: hunk.header)
                .font(.system(globalChatMonoStyle, design: .monospaced))
                .foregroundStyle(.secondary)
            let numbers = hunk.newLineNumbers
            ScrollView(.horizontal) {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(hunk.lines.enumerated()), id: \.offset) { index, line in
                        if actions, !working, index < numbers.count {
                            row(line)
                                .contentShape(Rectangle())
                                .onTapGesture { draft = .init(diff: diff, path: file.path, line: numbers[index]) }
                                .accessibilityAddTraits(.isButton)
                                .accessibilityHint(String(localized: "global.diff.comment.hint", defaultValue: "Adds a comment on this line"))
                        } else {
                            row(line)
                        }
                    }
                }
                .textSelection(.enabled)
            }
        }
        if let skip = file.skip {
            Text(skip.label)
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        ForEach((diff.comments ?? []).filter { $0.filePath == file.path }) { comment in
            commentRow(comment, showsPath: false, worktree: diff.worktree)
        }
    }

    private func commentRow(_ comment: GlobalChatDiff.Comment, showsPath: Bool, worktree: String?) -> some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 2) {
                Text(showsPath ? "\(comment.filePath):\(comment.startLine)" : String(localized: "global.diff.comment.line", defaultValue: "Line \(comment.startLine)"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(verbatim: comment.text)
                if comment.isStale {
                    Text(String(localized: "global.diff.comment.stale", defaultValue: "The code around this line changed."))
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }
            Spacer(minLength: 0)
            Button(role: .destructive) {
                run(.reviewRemoveComment(workspaceID: workspaceID, surfaceID: surfaceID, commentID: comment.id, worktree: worktree))
            } label: {
                Image(systemName: "trash").frame(minWidth: 44, minHeight: 44)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(String(localized: "global.diff.comment.delete", defaultValue: "Delete Comment"))
        }
    }

    private func row(_ line: String) -> some View {
        let marker = line.first
        let tint: Color = marker == "+" ? .green : marker == "-" ? .red : .clear
        return Text(verbatim: line.isEmpty ? " " : line)
            .font(.system(globalChatMonoStyle, design: .monospaced))
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, 4)
            .background(tint.opacity(0.18))
    }
}

private extension GlobalChatDiff.Skip {
    var label: String {
        switch self {
        case .binary: String(localized: "global.diff.binary", defaultValue: "Binary file. Its contents aren’t shown.")
        case .tooLarge: String(localized: "global.diff.tooLarge", defaultValue: "This file is too large to show here.")
        case .untracked: String(localized: "global.diff.untracked", defaultValue: "New file, not tracked by git yet. Its contents aren’t shown.")
        case .truncated: String(localized: "global.diff.truncated", defaultValue: "The rest of this file’s changes are cut off to keep this short.")
        }
    }
}

private extension GlobalChatIssue {
    var actionLabel: String {
        switch self {
        case .busy: String(localized: "global.diff.notice.busy", defaultValue: "The agent can’t take this right now. It may be waiting on an approval, or you may have unsent text in the terminal. Check your Mac, then try again.")
        case .stale: String(localized: "global.diff.notice.stale", defaultValue: "The changes you opened are out of date. Reload to see the current changes.")
        default: String(localized: "global.diff.notice.failed", defaultValue: "That didn’t work. Try again.")
        }
    }

    var diffLabel: String {
        switch self {
        case .disabled: String(localized: "global.disabled", defaultValue: "On your computer, open Programa Settings → Integrations → Mobile Access and turn on Share Global Chat.")
        default: String(localized: "global.diff.unavailable", defaultValue: "The changes are unavailable. Try again.")
        }
    }
}
#endif
