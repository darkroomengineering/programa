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
- **browsee asks first, unless you trust Programa panes.** By default these sessions are
  ask-first: purchases, deletes, sign-ins and closing one of your tabs ask, on the Mac, in
  browsee. With "Let agents see my other tabs" on, the agent also sees your tabs, and closing
  one asks. See [Trusted panes](#trusted-panes) for agents that act without prompts.
- **A closed browsee starts.** When browsee's socket does not answer, the server starts
  the verified app in the background, waits up to 8 seconds for its MCP socket, and connects.
  Launch Services can find the production bundle after a move. If browsee never comes up, the server fails with an error that says
  so, and the agent reports the `browsee` server as failed.

While "Let other apps control my tabs" is on, any process running as you can connect to
browsee, not only Programa's agents. Only a connection that brings a key Programa got for
its pane, and acts as that pane's own session, skips the prompts.

## Trusted panes

An agent in a Programa pane already asks you before it acts, in Claude Code, Codex or
Antigravity. Turn on **Trust Programa panes** in browsee > Settings > Agents (off by default,
and only available while "Let other apps control my tabs" is on) and an agent that runs with
its pane's own session (step 1 below) drives browsee without browsee's prompts too.
Purchases, payments, deletes, public scripts and your own Ask or Block site rules still ask.
browsee's card data protection, the separation between sites and Spaces stay as they are.

The setting trusts the pane, not one agent: any process that runs in a trusted pane, or can
type into it, acts with that pane's trust. That includes scripts the agent starts, any other
program you run there, and anything that sends text or keys to the pane, such as
`programa send`.

Programa vouches for panes only while its socket is set to **Programa processes only** in
Settings > Automation > Socket Control, the default. In the other modes a process that never ran
in a pane can connect to Programa's socket and type into one, so no pane gets a key and its
agent keeps asking.

How a pane gets trusted:

1. The agent's client starts `programa browsee mcp` with the pane's own session,
   `programa-<surface id>`. Programa's Claude Code and Codex launchers pass it, and a Claude
   Code registered by `install-mcp` takes it from `PROGRAMA_SURFACE_ID`. A shared session, such
   as the `programa` session `install-mcp` registers for Codex and Antigravity, gets no key and
   keeps asking.
2. It asks Programa over Programa's socket (`browsee.trust_key`). Programa checks that the
   process that opened the connection runs in that pane: its chain of parent processes reaches
   the process the pane started. Programa notes the caller's start time as it accepts the
   connection, and the pane process's start time when it starts the pane, and saves that one
   with the pane. A pane restored after a relaunch vouches only while the process under its
   saved process id still has that start time, so a process that took the id while Programa
   was closed gets no key. A pane saved by an older Programa has no start time and gets no key;
   a new pane does. Programa checks both start times before and after the walk, so a process
   that gets either process id after Programa noted it cannot pass. A pane whose process has
   exited, or whose agent was interrupted, gets no key.
3. Programa checks the code signature of the browsee it reaches and asks it for a single-use
   key for the pane. browsee checks Programa's code signature in turn and issues keys only to
   Programa's signed app.
4. The CLI writes the key into a pipe and starts browsee-mcp with `--trust-key-fd` and the
   pane's session from Programa's reply, and browsee-mcp reads the key once. browsee trusts the
   connection only when its session is the pane the key was issued for; for a pane restored
   after a relaunch, that is its current id, even when the agent's session still carries the
   old one. The key never goes into a file, an environment variable, a command line, a log or
   the agent's transcript, and it works once, within 60 seconds.

`programa rpc` refuses `browsee.trust_key`, so a key does not end up on a terminal by mistake.
That refusal is a guardrail, not a guarantee: a process in the pane can still send the request
on Programa's socket itself and read the key.

Anything that fails along the way leaves the agent on the normal asking connection: a browsee
too old to issue keys, a browsee-mcp too old to take one, the setting off, Programa's socket in
another mode than Programa processes only, a process outside the pane, Programa not answering
within 1.5 seconds. The server writes one line with the reason to
the client's MCP log, for example
`programa: Browsee will ask before this agent acts (no trusted-pane key: unavailable, disabled).`

Codex filters the environment of the servers it starts, so `install-mcp` registers it with the
shared session, and a Codex is trusted only when Programa's Codex launcher started it, which
passes the pane's session. Antigravity's registration is global and also uses the shared
session, so its agent keeps asking.

browsee lists the connected panes in the same settings, each with **Revoke**. Turning off
Trust Programa panes, or "Let other apps control my tabs", revokes them all. A pane's trust
lasts as long as its connection: closing the pane usually ends the agent and its browsee-mcp,
and the connection with them, but a process that outlives the pane keeps its trust until it
exits or you revoke the pane. Programa has no way to revoke a pane in browsee itself; an unused
key expires after 60 seconds.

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
