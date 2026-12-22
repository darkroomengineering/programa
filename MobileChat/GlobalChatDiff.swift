import Foundation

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
    private struct CommentAnchor: Identifiable {
        let id = UUID()
        let path: String
        let line: Int
        let worktree: String?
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
    @State private var anchor: CommentAnchor?
    @State private var commentText = ""
    @State private var revertAsk: RevertAsk?
    @State private var notice: String?
    @State private var working = false

    /// The worktree of the diff on screen, which every action on it carries.
    private var worktree: String? {
        guard case let .diff(diff) = response else { return nil }
        return diff.worktree
    }

    var body: some View {
        Group {
            switch response {
            case let .diff(diff): content(diff)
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
            guard isVisible else { return }
            response = await request(.diff(workspaceID: workspaceID, surfaceID: surfaceID))
        }
        .sheet(item: $anchor) { anchor in commentSheet(anchor) }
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
            notice ?? "", isPresented: Binding(get: { notice != nil }, set: { if !$0 { notice = nil } })
        ) {
            Button(String(localized: "global.diff.ok", defaultValue: "OK"), role: .cancel) {}
        }
    }

    private func run(_ action: GlobalChatRequest, sent: String? = nil, onSuccess: (() -> Void)? = nil) {
        guard !working else { return }
        working = true
        Task {
            let result = await request(action)
            working = false
            switch result {
            case let .diff(diff):
                response = .diff(diff)
                notice = sent
                onSuccess?()
            case let .failure(issue): notice = issue.actionLabel
            case .snapshot, .messages, .terminal, .liveTerminal: notice = GlobalChatIssue.unavailable.actionLabel
            }
        }
    }

    private func commentSheet(_ anchor: CommentAnchor) -> some View {
        NavigationStack {
            Form {
                Section {
                    TextField(
                        String(localized: "global.diff.comment.placeholder", defaultValue: "What should change here?"),
                        text: $commentText, axis: .vertical
                    )
                    .lineLimit(3...8)
                } header: {
                    Text(verbatim: "\(anchor.path):\(anchor.line)").textCase(nil)
                }
            }
            .navigationTitle(String(localized: "global.diff.comment.title", defaultValue: "Comment"))
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(String(localized: "global.diff.comment.cancel", defaultValue: "Cancel")) {
                        commentText = ""
                        self.anchor = nil
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(String(localized: "global.diff.comment.add", defaultValue: "Add")) {
                        let text = commentText.trimmingCharacters(in: .whitespacesAndNewlines)
                        self.anchor = nil
                        // The text stays in the field until the Mac accepts it, so a failure loses nothing.
                        run(.reviewComment(
                            workspaceID: workspaceID, surfaceID: surfaceID, filePath: anchor.path,
                            startLine: anchor.line, endLine: anchor.line, text: text, worktree: anchor.worktree
                        )) { commentText = "" }
                    }
                    .disabled(commentText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .presentationDetents([.medium])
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
                    Section { fileBody(file, comments: diff.comments ?? []) } header: { fileHeader(file) }
                }
                let shown = Set(diff.files.map(\.path))
                let others = (diff.comments ?? []).filter { !shown.contains($0.filePath) }
                if !others.isEmpty {
                    Section {
                        ForEach(others) { comment in commentRow(comment, showsPath: true) }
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
                            .reviewSend(workspaceID: workspaceID, surfaceID: surfaceID, worktree: worktree),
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

    private func fileHeader(_ file: GlobalChatDiff.File) -> some View {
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

    @ViewBuilder private func fileBody(_ file: GlobalChatDiff.File, comments: [GlobalChatDiff.Comment]) -> some View {
        ForEach(Array(file.hunks.enumerated()), id: \.offset) { _, hunk in
            Text(verbatim: hunk.header)
                .font(.system(globalChatMonoStyle, design: .monospaced))
                .foregroundStyle(.secondary)
            let numbers = hunk.newLineNumbers
            ScrollView(.horizontal) {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(hunk.lines.enumerated()), id: \.offset) { index, line in
                        if actions, index < numbers.count {
                            row(line)
                                .contentShape(Rectangle())
                                .onTapGesture { anchor = CommentAnchor(path: file.path, line: numbers[index], worktree: worktree) }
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
        ForEach(comments.filter { $0.filePath == file.path }) { comment in commentRow(comment, showsPath: false) }
    }

    private func commentRow(_ comment: GlobalChatDiff.Comment, showsPath: Bool) -> some View {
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
        case .stale: String(localized: "global.diff.notice.stale", defaultValue: "This changed since you opened it. Reopen Changes and look again.")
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
