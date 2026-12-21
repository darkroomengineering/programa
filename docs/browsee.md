# browsee: the browser for agents

Programa does not embed a browser. When a coding agent in a Programa pane needs one, for local
previews, smoke tests, screenshots, logged-in sites, private dashboards or CI logs, it uses
**browsee**, Darkroom's agent browser. browsee keeps the sessions and cookies, and Programa
registers its MCP server with Claude Code, Codex and Antigravity so the agent drives browsee
tabs instead of a Chrome extension.

## Setup

In a Programa terminal, the bundled Claude Code and Codex launchers discover and register
the installed production browsee for that invocation. Custom browsee registrations keep
their settings. Open **Programa → Settings → Integrations → Apps**. Look for Browsee
in the list. **Website** opens the product page if the app is missing. After installing
Browsee, choose **Refresh**. Select **Manage Access…** beside Browsee to open
**Permissions**. Turn on **Let other apps control my tabs** to let the terminal’s
agents connect. Programa checks access when you return.

```bash
programa apps status --json      # check Browsee, Mesinyer and NoteTaker availability
programa browsee status          # show the legacy registration for each agent
```

Outside Programa, use `programa browsee install-mcp` to register browsee persistently with
Claude Code, Codex and Antigravity. It previews changes and asks first. `programa browsee uninstall-mcp`
removes the registration. Antigravity's entry goes into its global MCP config,
`~/.gemini/config/mcp_config.json`, through `agy mcp add`; `programa setup` writes the same file. **Settings → Integrations → Advanced Setup → Browsee MCP** opens a read-only
registration report in a new workspace.

## What the agent gets

- **One session per pane.** Programa passes `programa-<surface id>` explicitly to both
  bundled launchers, including when an agent resumes. Each pane has its own browser tabs.
  The tabs show in Browsee as agent tabs.
- **browsee's rules stay on.** These sessions are ask-first, and no setting changes that.
  Purchases, deletes, sign-ins and closing one of your tabs always ask, on the Mac, in
  browsee. With "Let agents see my other tabs" on, the agent also sees your tabs, and closing
  one asks.
- **A closed browsee starts.** When browsee's socket does not answer, the server starts
  the verified app in the background, waits up to 8 seconds for its MCP socket, and connects.
  Launch Services can find the production bundle after a move. If browsee never comes up, the server fails with an error that says
  so, and the agent reports the `browsee` server as failed.

While "Let other apps control my tabs" is on, any process running as you can connect to
browsee, not only Programa's agents.

## Sending links to browsee

To return to a Programa workspace from Browsee, choose **Copy Workspace Link** in the
workspace’s context menu. Paste into the Browsee chat composer to include the workspace
name and its link on separate lines. An unnamed workspace pastes as a link. Choose
**Open Workspace in Programa**. The link keeps working when you restart Programa.

To return to a Browsee conversation from Programa, choose **Copy Chat Link** or
**Copy Chat ID** in Browsee’s chat sharing menu. In Programa, choose **File → Open
Browsee Chat from Clipboard**. These references open items saved on this Mac.

Cmd-clicked terminal links and `open https://...` leave Programa for the macOS default
browser. Make browsee the default browser in System Settings > Desktop & Dock and those
links land in the browser that has your logins.

## Waiting chats in Notifications

When you enable chat status sharing for Programa in Browsee on Mac, a chat that needs approval, an answer
or a sign-in appears once in Programa’s Notifications list. The item shows Browsee and the kind of wait.
It carries no title, prompt or URL. Programa raises no banner. Sharing is off by default and independent
of tab access and Mesinyer’s permission.

Choosing the item rechecks that the same request is still waiting in the same Browsee session before it opens the
chat in Browsee. A request that was answered, withdrawn or replaced, or one kept from before a reconnect, opens
nothing and leaves the list. The item clears when the chat moves on. Losing the connection to Browsee, a revoked
grant, or Browsee quitting clears every Browsee item until Programa reconnects and Browsee sends a fresh snapshot. Updates that arrive late
or out of order cannot bring an item back. A missed update clears every item and asks Browsee for current state.

Browsee chat items stay out of `notification.list` on the socket, since agents in Programa terminals can read it.

Programa listens only to a running, signed copy of Browsee that supports chat status. If the app is missing
or sharing is off, Programa leaves the list alone and never launches Browsee. Windows has no equivalent.
