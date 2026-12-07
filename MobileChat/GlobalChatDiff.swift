import SwiftUI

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
    }

    let workspaceID: UUID
    let surfaceID: UUID
    var files: [File]
    /// Changed files the Mac left out to stay under the size cap.
    var omittedFiles: Int
    var note: Note?
}

/// The read-only diff sheet content. It only displays; there is no way to edit, stage or revert from here.
struct GlobalChatDiffView: View {
    let isVisible: Bool
    let request: @MainActor () async -> GlobalChatResponse
    @State private var response: GlobalChatResponse?

    var body: some View {
        Group {
            switch response {
            case let .diff(diff): content(diff)
            case let .failure(issue): ContentUnavailableView(issue.diffLabel, systemImage: "doc.plaintext")
            case .none, .snapshot, .messages, .terminal: ProgressView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle(String(localized: "global.diff.title", defaultValue: "Changes"))
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .task(id: isVisible) {
            guard isVisible else { return }
            response = await request()
        }
    }

    @ViewBuilder private func content(_ diff: GlobalChatDiff) -> some View {
        if let note = diff.note {
            ContentUnavailableView(
                note == .notRepository
                    ? String(localized: "global.diff.notRepository", defaultValue: "This terminal isn’t in a git repository.")
                    : String(localized: "global.diff.failed", defaultValue: "Programa couldn’t read the changes. Try again."),
                systemImage: "doc.plaintext"
            )
        } else if diff.files.isEmpty {
            ContentUnavailableView(
                String(localized: "global.diff.empty", defaultValue: "No uncommitted changes."), systemImage: "checkmark.circle"
            )
        } else {
            List {
                ForEach(diff.files) { file in
                    Section { fileBody(file) } header: { fileHeader(file) }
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
        }
    }

    private func fileHeader(_ file: GlobalChatDiff.File) -> some View {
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
    }

    @ViewBuilder private func fileBody(_ file: GlobalChatDiff.File) -> some View {
        ForEach(Array(file.hunks.enumerated()), id: \.offset) { _, hunk in
            Text(verbatim: hunk.header)
                .font(.system(globalChatMonoStyle, design: .monospaced))
                .foregroundStyle(.secondary)
            ScrollView(.horizontal) {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(hunk.lines.enumerated()), id: \.offset) { _, line in
                        row(line)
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
    var diffLabel: String {
        switch self {
        case .disabled: String(localized: "global.disabled", defaultValue: "Enable Global Chat access in Programa on your Mac.")
        default: String(localized: "global.diff.unavailable", defaultValue: "The changes are unavailable. Try again.")
        }
    }
}
