import Foundation

extension ProgramaCLI {
    /// `handoff`, registered from `commandDescriptors()` (programa.swift).
    func handoffDescriptors() -> [CommandDescriptor] {
        [
            CommandDescriptor(
                names: ["handoff"],
                helpLines: ["handoff --from <id|ref> [--lines <n>] [--note <text>] [--to <id|ref>] [--force]"],
                detailedUsage: """
                Usage: programa handoff --from <id|ref> [flags]

                Paste another pane's recent output into a pane's prompt as context. The text
                arrives as one paste and Return is never pressed, so you can keep typing before
                you submit. If you have typed into the target pane and not submitted it, nothing
                is pasted and the command fails unless you pass --force. Nothing is pasted
                either while the agent in the target pane waits on a permission or sign-in prompt.

                Flags:
                  --from <id|ref>   Pane to copy output from (required)
                  --lines <n>       How many of its last lines to include (default: \(PaneHandoffFormatter.defaultLineCount), max: \(PaneHandoffFormatter.maxLineCount))
                  --note <text>     Add a "Note:" line after the context
                  --to <id|ref>     Pane to paste into (default: $PROGRAMA_SURFACE_ID)
                  --force           Paste even if the target pane has unsent typed input

                Examples:
                  Paste recent output without pressing Enter:
                    programa handoff --from surface:3 --to surface:2
                  Paste the last 50 lines with a note (without pressing Enter):
                    programa handoff --from surface:3 --to surface:2 --lines 50 --note "Why does this test fail?"
                """,
                grammar: CLIArgumentGrammar(valueOptions: ["from", "lines", "note", "to"], booleanOptions: ["force"], requiredOptions: ["from"]),
                execute: { ctx in
                    try self.runHandoff(ctx: ctx)
                }
            ),
        ]
    }

    private func runHandoff(ctx: CommandContext) throws {
        let (fromArg, rem0) = parseOption(ctx.commandArgs, name: "--from")
        let (linesArg, rem1) = parseOption(rem0, name: "--lines")
        let (noteArg, rem2) = parseOption(rem1, name: "--note")
        let (toArg, rem3) = parseOption(rem2, name: "--to")
        let force = takeFlag("--force", rem3).isSet

        var lineCount = PaneHandoffFormatter.defaultLineCount
        if let linesArg {
            guard let parsed = Int(linesArg), parsed > 0, parsed <= PaneHandoffFormatter.maxLineCount else {
                throw CLIError(message: "handoff: --lines must be between 1 and \(PaneHandoffFormatter.maxLineCount)")
            }
            lineCount = parsed
        }
        guard let source = try normalizeSurfaceHandle(fromArg, client: ctx.client) else {
            throw CLIError(message: "handoff: --from is required")
        }
        guard let target = try resolveCommandSurface(
            explicitSurface: toArg, explicitWorkspace: nil,
            windowId: ctx.windowId, workspaceHandle: nil, client: ctx.client
        ) else {
            throw CLIError(message: "handoff: no target pane; pass --to <id|ref> or run inside a Programa pane")
        }

        // Resolved from surface.list, not a read: a pane whose terminal is not attached yet
        // cannot be read, but surface.send_paste still queues text for it.
        let targetList: [String: Any]
        do {
            targetList = try ctx.client.sendV2(method: V2MethodNames.surfaceList, params: ["surface_id": target])
        } catch let error as CLIError where error.message.hasPrefix("not_found:") {
            throw CLIError(message: "handoff: target pane \(target) not found")
        }
        let targetUUID = UUID(uuidString: target)
        guard let targetRow = (targetList["surfaces"] as? [[String: Any]])?.first(where: { row in
            if let targetUUID { return (row["id"] as? String).flatMap(UUID.init(uuidString:)) == targetUUID }
            return (row["ref"] as? String)?.lowercased() == target.lowercased()
        }), let targetId = targetRow["id"] as? String else {
            throw CLIError(message: "handoff: target pane \(target) not found")
        }
        guard (targetRow["type"] as? String) == "terminal" else {
            throw CLIError(message: "handoff: target pane \(target) is not a terminal")
        }
        let sourceIsTarget = UUID(uuidString: source).map { $0 == UUID(uuidString: targetId) }
            ?? ((targetRow["ref"] as? String)?.lowercased() == source.lowercased())
        if sourceIsTarget {
            throw CLIError(message: "handoff: --from and the target are the same pane; pick another pane with --from")
        }

        let sourcePayload = try ctx.client.sendV2(
            method: V2MethodNames.surfaceReadText, params: ["surface_id": source, "lines": lineCount]
        )

        let sourceRef = (sourcePayload["surface_ref"] as? String) ?? source
        let label = handoffSourceTitle(sourcePayload: sourcePayload, targetList: targetList, client: ctx.client)
            .map { "\($0) (\(sourceRef))" } ?? sourceRef
        let text = PaneHandoffFormatter.format(
            sourceLabel: label,
            text: (sourcePayload["text"] as? String) ?? "",
            note: noteArg
        )
        var pasteParams: [String: Any] = ["surface_id": targetId, "text": text]
        if force { pasteParams["force"] = true }
        let payload = try sendDraftGuardedV2(
            ctx.client, method: V2MethodNames.surfaceSendPaste, params: pasteParams,
            approvalHint: "Answer the prompt in that pane, then run handoff again."
        )
        if ctx.jsonOutput {
            print(jsonString(formatIDs(payload, mode: ctx.idFormat)))
        } else {
            print("OK")
        }
    }

    /// The source pane's title from `surface.list`, or nil when it is unavailable or empty.
    /// Reuses the target's listing when both panes are in the same workspace.
    private func handoffSourceTitle(sourcePayload: [String: Any], targetList: [String: Any], client: SocketClient) -> String? {
        guard let workspaceId = sourcePayload["workspace_id"] as? String,
              let sourceId = sourcePayload["surface_id"] as? String else { return nil }
        let sameWorkspace = (targetList["workspace_id"] as? String).flatMap(UUID.init(uuidString:)) == UUID(uuidString: workspaceId)
        let listed = sameWorkspace
            ? targetList
            : (try? client.sendV2(method: V2MethodNames.surfaceList, params: ["workspace_id": workspaceId]))
        guard let surfaces = listed?["surfaces"] as? [[String: Any]],
              let match = surfaces.first(where: { ($0["id"] as? String) == sourceId }),
              let title = (match["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !title.isEmpty else { return nil }
        return title
    }
}
