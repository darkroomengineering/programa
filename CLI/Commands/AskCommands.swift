import Foundation

extension ProgramaCLI {
    func askDescriptors() -> [CommandDescriptor] {
        [
            CommandDescriptor(
                names: ["ask"],
                helpLines: ["ask <question> <option> <option> [<option>...]"],
                detailedUsage: """
                Usage: programa ask <question> <option> <option> [<option> <option> <option>]

                Ask the owner to decide, through a card in Ultra on the Mac and the paired
                iPhone. Run it from the agent's own Programa terminal. It returns at once and
                prints the ask's id: end your turn and wait at your prompt. When the owner
                picks an option, Programa types that option into this terminal as your next
                message. A newer ask from this terminal replaces the open one.

                The question is at most 1024 bytes and may not start with '/'. Give 2 to 5
                distinct options, each one line of at most 200 bytes that starts with a
                letter or digit and is not one of Ultra's own button labels (Ship, Hold,
                Allow, Deny, Send It, Start, Dismiss, Cancel, Don't Send, Show Me, Open
                Workspace). A terminal can ask once per second. Close an open ask with
                `programa close-ask <ask-id>`.

                Example:
                  programa ask "Merge the migration now?" "Merge it" "Wait for review"
                """,
                grammar: CLIArgumentGrammar(minPositionals: 3, maxPositionals: 6),
                execute: { ctx in
                    let terminal = try self.askingTerminal(command: "ask")
                    let positional = self.parseFlagArgs(ctx.commandArgs).positional
                    let payload = try ctx.client.sendV2(method: V2MethodNames.agentAsk, params: [
                        "workspace_id": terminal.workspaceID,
                        "surface_id": terminal.surfaceID,
                        "question": positional[0],
                        "options": Array(positional.dropFirst()),
                    ])
                    self.printV2Payload(
                        payload, jsonOutput: ctx.jsonOutput, idFormat: ctx.idFormat,
                        fallbackText: payload["ask_id"] as? String ?? "OK"
                    )
                }
            ),

            CommandDescriptor(
                names: ["close-ask"],
                helpLines: ["close-ask <ask-id>"],
                detailedUsage: """
                Usage: programa close-ask <ask-id>

                Close an ask this terminal opened with 'programa ask', for example after the
                owner answered in the terminal instead. The card stays in Ultra, marked closed,
                with no buttons. Closing an ask that already settled changes nothing.

                Example:
                  programa close-ask 3F2504E0-4F89-11D3-9A0C-0305E82C3301
                """,
                grammar: CLIArgumentGrammar(minPositionals: 1, maxPositionals: 1),
                execute: { ctx in
                    let terminal = try self.askingTerminal(command: "close-ask")
                    let payload = try ctx.client.sendV2(method: V2MethodNames.agentAskClose, params: [
                        "workspace_id": terminal.workspaceID,
                        "surface_id": terminal.surfaceID,
                        "ask_id": self.parseFlagArgs(ctx.commandArgs).positional[0],
                    ])
                    self.printV2Payload(payload, jsonOutput: ctx.jsonOutput, idFormat: ctx.idFormat, fallbackText: "OK")
                }
            ),
        ]
    }

    /// The terminal this process runs in. An ask belongs to it; there is no flag to name another,
    /// and Programa checks the caller really runs there.
    private func askingTerminal(command: String) throws -> (workspaceID: String, surfaceID: String) {
        let environment = ProcessInfo.processInfo.environment
        guard let workspaceID = environment["PROGRAMA_WORKSPACE_ID"], !workspaceID.isEmpty,
              let surfaceID = environment["PROGRAMA_SURFACE_ID"], !surfaceID.isEmpty else {
            throw CLIError(message: "programa \(command) runs only inside a Programa terminal")
        }
        return (workspaceID, surfaceID)
    }
}
