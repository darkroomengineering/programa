import MCP

/// `ultron.receipt.*` tools for recording and listing structured verification proof receipts
/// attached to Ultron turn traces. Handlers live in `Sources/TerminalController+Ultron.swift`.
enum UltronReceiptTools {
    static let tools: [ProgramaTool] = [
        ProgramaTool(
            name: "ultron_receipt_record",
            socketMethod: V2MethodNames.ultronReceiptRecord,
            description: "Attach a structured verification proof receipt (build, test, browsee, ax, ci, or command) to an Ultron turn trace. When verdict is omitted, it is derived from exit_code (0 -> pass, non-zero -> fail, nil -> cannot_tell).",
            inputSchema: ProgramaToolSchema.object(
                properties: [
                    "workspace_id": ProgramaToolSchema.string("Target workspace UUID or cached short ref (e.g. workspace:1)."),
                    "surface_id": ProgramaToolSchema.string("Optional surface UUID or cached short ref (e.g. surface:2) used to select the latest matching turn trace when trace_id is omitted."),
                    "trace_id": ProgramaToolSchema.string("Optional turn trace UUID to attach the receipt to directly. If omitted, attaches to the latest trace matching workspace_id (and surface_id if provided)."),
                    "kind": ProgramaToolSchema.stringEnum("Proof category.", ["build", "test", "browsee", "ax", "ci", "command"]),
                    "verdict": ProgramaToolSchema.stringEnum("Optional explicit proof verdict. If omitted, derived from exit_code.", ["pass", "fail", "cannot_tell"]),
                    "exit_code": ProgramaToolSchema.integer("Optional command exit code (0 indicates pass, non-zero indicates fail)."),
                    "summary": ProgramaToolSchema.string("Non-empty human-readable summary of what was verified (max 2000 characters)."),
                    "command": ProgramaToolSchema.string("Optional verification command that was executed (max 1000 characters)."),
                    "artifact_path": ProgramaToolSchema.string("Optional path to a verification artifact such as a screenshot or log (max 1024 characters)."),
                ],
                required: ["workspace_id", "kind", "summary"]
            )
        ),
        ProgramaTool(
            name: "ultron_receipt_list",
            socketMethod: V2MethodNames.ultronReceiptList,
            description: "List recent Ultron turn traces with their recorded proof receipts and effective proof verdict.",
            inputSchema: ProgramaToolSchema.object(properties: [
                "workspace_id": ProgramaToolSchema.string("Optional workspace UUID or cached short ref to filter traces."),
                "surface_id": ProgramaToolSchema.string("Optional surface UUID or cached short ref to filter traces."),
                "limit": ProgramaToolSchema.integer("Maximum number of traces to return (1-100, default 20)."),
            ])
        ),
    ]
}
