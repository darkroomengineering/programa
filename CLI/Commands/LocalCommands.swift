import Foundation

extension ProgramaCLI {
    /// `codex`, `claude` and `opencode`: one subcommand plus `--yes`. `-y` is a
    /// single-dash token, so it arrives as a positional after the subcommand.
    private var integrationInstallGrammar: CLIArgumentGrammar {
        CLIArgumentGrammar(booleanOptions: ["yes", "y"], minPositionals: 1, maxPositionals: 2, shortFlags: ["-y"], validate: { command, parsed in
            guard parsed.positional.count == 1 || parsed.positional[1] == "-y" else {
                throw CLIError(message: "\(command): unexpected arguments: \(parsed.positional[1])")
            }
        })
    }

    /// Commands dispatched before any socket work (`CLICommandDispatcher.run()`),
    /// listed here so `usage()` has one source for their help text.
    func localCommandDescriptors() -> [CommandDescriptor] {
        [
            CommandDescriptor(
                names: ["welcome"],
                helpLines: ["welcome"],
                connectionPolicy: .local,
                detailedUsage: """
                Usage: programa welcome

                Read shortcut bindings and show a welcome screen with the programa logo and
                useful shortcuts. Auto-runs once on first launch.

                Example:
                  programa welcome
                """,
                grammar: CLIArgumentGrammar(),
                execute: nil
            ),
            CommandDescriptor(
                names: ["shortcuts"],
                helpLines: ["shortcuts"],
                connectionPolicy: .local,
                argumentContract: .handlerParsed,
                detailedUsage: """
                Usage: programa shortcuts

                Open the Settings window to Keyboard Shortcuts.

                Example:
                  programa shortcuts
                """,
                execute: nil
            ),
            CommandDescriptor(
                names: ["feedback"],
                helpLines: ["feedback [--email <email> --body <text> [--image <path> ...]]  (opens GitHub issues; direct submission disabled)"],
                connectionPolicy: .local,
                argumentContract: .handlerParsed,
                detailedUsage: """
                Usage: programa feedback
                       programa feedback --email <email> --body <text> [--image <path> ...]

                Without args, opens the GitHub issues page (https://github.com/darkroomengineering/programa/issues) in your browser.

                Direct feedback submission is disabled; --email/--body/--image are accepted but the app will
                return an error telling you to report the issue on GitHub instead.

                Flags:
                  --email <email>   Contact email for follow-up (submission disabled)
                  --body <text>     Feedback body (submission disabled)
                  --image <path>    Attach an image file, repeat for multiple images (submission disabled)

                Example:
                  programa feedback
                """,
                execute: nil
            ),
            CommandDescriptor(names: ["themes"], helpLines: ["themes [list|set|clear]"], connectionPolicy: .local, argumentContract: .handlerParsed, execute: nil),
            CommandDescriptor(
                names: ["mission"],
                helpLines: ["mission  (summarize an Engine mission from standard input)"],
                connectionPolicy: .local,
                detailedUsage: """
                Usage: programa [--json] mission < mission.json

                Read one Engine mission snapshot from standard input. Show progress,
                available worker slots and the next step without launching any agents.
                Use --json to emit the validated counts and phase.

                Examples:
                  programa mission < mission.json
                  programa --json mission < mission.json
                """,
                grammar: CLIArgumentGrammar(),
                execute: nil
            ),
            CommandDescriptor(names: ["claude-teams"], helpLines: ["claude-teams [claude-args...]"], connectionPolicy: .local, helpPolicy: .passthrough, argumentContract: .handlerParsed, execute: nil),
            CommandDescriptor(
                names: ["codex"],
                helpLines: ["codex <install-integration|uninstall-integration> [--yes]"],
                connectionPolicy: .local,
                detailedUsage: """
                Usage: programa codex <install-integration|uninstall-integration> [--yes]

                Shows the changes and asks before applying them. --yes (-y) applies
                without asking; without it a non-interactive stdin exits 1 unchanged.

                Install or remove Programa's Codex notification hooks in
                ~/.codex/hooks.json (or $CODEX_HOME/hooks.json), the
                `programa` agent skill (SKILL.md) into ~/.agents/skills/programa/,
                and the bundled programa-mcp server (via `codex mcp add programa`).

                Examples:
                  programa codex install-integration --yes
                  programa codex uninstall-integration --yes
                """,
                grammar: integrationInstallGrammar,
                execute: nil
            ),
            CommandDescriptor(
                names: ["claude"],
                helpLines: ["claude <install-integration|uninstall-integration> [--yes]"],
                connectionPolicy: .local,
                detailedUsage: """
                Usage: programa claude <install-integration|uninstall-integration> [--yes]

                Install or remove Programa's persistent Claude Code hooks in
                ~/.claude/settings.json (or $CLAUDE_CONFIG_DIR/settings.json),
                and the `programa` agent skill (SKILL.md) into
                ~/.claude/skills/programa/.
                Unlike the runtime wrapper, this makes the integration work from
                any terminal, not just programa's.
                --yes (-y) applies without asking; without it a non-interactive
                stdin exits 1 unchanged.

                Examples:
                  programa claude install-integration --yes
                  programa claude uninstall-integration --yes
                """,
                grammar: integrationInstallGrammar,
                execute: nil
            ),
            CommandDescriptor(
                names: ["opencode"],
                helpLines: ["opencode <install-integration|uninstall-integration> [--yes]"],
                connectionPolicy: .local,
                detailedUsage: """
                Usage: programa opencode <install-integration|uninstall-integration> [--yes]

                Install or remove Programa's OpenCode plugin in
                ~/.config/opencode/plugins/programa.js (or $OPENCODE_CONFIG_DIR/plugins/programa.js),
                and the `programa` agent skill (SKILL.md) into
                ~/.config/opencode/skills/programa/ (or $OPENCODE_CONFIG_DIR/skills/programa/),
                and the bundled programa-mcp server as `mcp.programa` in
                ~/.config/opencode/opencode.json (or $OPENCODE_CONFIG_DIR/opencode.json).
                A JSONC config is never rewritten; the command prints the entry to add.
                OpenCode auto-loads local plugin files, so no npm install is needed.
                The MCP registration is untested against a live OpenCode.
                --yes (-y) applies without asking; without it a non-interactive
                stdin exits 1 unchanged.

                Examples:
                  programa opencode install-integration --yes
                  programa opencode uninstall-integration --yes
                """,
                grammar: integrationInstallGrammar,
                execute: nil
            ),
            CommandDescriptor(
                names: ["apps"],
                helpLines: ["apps status [--json]"],
                connectionPolicy: .local,
                detailedUsage: """
                Usage: programa apps status [--json]

                Read and report installed Darkroom peers, readiness and access.

                Examples:
                  programa apps status
                  programa apps status --json
                """,
                grammar: CLIArgumentGrammar(valueOptions: ["session"], booleanOptions: ["json"], minPositionals: 1, maxPositionals: 2),
                execute: nil
            ),
            CommandDescriptor(
                names: ["browsee"],
                helpLines: ["browsee <status|install-mcp|uninstall-mcp|mcp> [--session <id>] [--yes]"],
                connectionPolicy: .local,
                detailedUsage: """
                Usage: programa browsee <status|install-mcp|uninstall-mcp|mcp> [--session <id>] [--yes]

                Let Claude Code, Codex and Antigravity drive browsee tabs. `install-mcp`
                registers a `browsee` MCP server with each client found on PATH (`claude mcp
                add --scope user`, `codex mcp add`, `agy mcp add`), replacing a `browsee`
                entry that runs anything else; `uninstall-mcp` removes it. `status`
                reports where browsee is, whether it is running and what is registered.
                `--yes`/`-y` skips the confirmation prompt.

                `mcp` is the server the clients run: it starts browsee in the background
                when it is closed, waits up to 8 seconds for it, then runs browsee-mcp.
                Programa's Claude Code and Codex launchers use `programa-<surface id>`,
                so each pane's agent sees only the tabs it opened. The persistent installer
                uses a shared session outside Programa. browsee serves these sessions only
                while "Let other apps control my tabs" is on in its Agents settings. With
                "Trust Programa panes" also on, and Programa's Socket Control set to Programa
                processes only (the default), a pane's own `programa-<surface id>` session
                acts without browsee's prompts, except for purchases, payments, deletes,
                public scripts and your Ask or Block site rules. That trusts anything that
                runs in, or can type into, the pane. A shared session keeps asking.

                Examples:
                  programa browsee status
                  programa browsee install-mcp --yes
                """,
                grammar: CLIArgumentGrammar(valueOptions: ["session"], booleanOptions: ["yes", "y"], minPositionals: 1, maxPositionals: 2, shortFlags: ["-y"], validate: { command, parsed in
                    guard parsed.positional.count == 1 || parsed.positional[1] == "-y" else {
                        throw CLIError(message: "\(command): unexpected arguments: \(parsed.positional[1])")
                    }
                }),
                execute: nil
            ),
        ]
    }
}
