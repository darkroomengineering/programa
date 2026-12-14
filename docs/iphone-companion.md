# iPhone companion

Global is a native chat shared by Programa on the Mac and its iPhone companion. The Mac owns
the conversation and runs the selected Codex or Claude Code CLI using its local sign-in. The
iPhone can reconnect over cellular through an Iroh relay. The connection is encrypted between
the iPhone and Mac. The relay sees routing metadata such as IP addresses and timing.

On Windows, **Settings → Integrations → Mobile Access** offers the same pairing and sharing
controls. Windows can launch tasks from Global. Isolated tasks from the phone’s Inbox need a Mac.
See [windows/README.md](../windows/README.md).

Android shows workspaces and the shared conversation through Global Chat. Direct **New Task**
needs Global Chat, terminal typing and a shared repository. Android does not have the iPhone
Inbox for isolated tasks or the separate **Share Open Workspaces** list.

## Build the pilot

- Build the Mac app with `./scripts/reload.sh --tag ios-cellular` and open the tagged app.
- On the iPhone, use a development build of the `Programa` scheme in the generated iOS project.
  Generate it with `xcodegen generate --spec ios/project.yml`. Open
  `ios/Programa.xcodeproj` in Xcode, select a development signing team and a connected iPhone,
  then run the scheme. The iPhone requires iOS 26 or later.
- Install Codex or Claude Code on the Mac and sign in with `codex login` or `claude auth login`.
  Global uses the local CLI sign-in.

## Use Global on both devices

Choose Global’s reply style on the Mac in **Settings → Agents → Global Chat Persona**.
New turns from either device use this selection.

1. Open **Global** above Workspaces on the Mac. Choose Codex or Claude Code. Before switching,
   review and edit the handoff text the next provider will receive.
2. On your computer, open **Settings → Integrations → Mobile Access**. Turn on Mobile Access
   and choose **Pair a Phone…**. The pairing code expires after five minutes.
3. Scan the code in Programa on your phone. Pairing leaves every permission off. On your
   computer, turn on **Share Global Chat** to use Global from this phone.
4. Ask Global what is running, or tell it what a workspace's agent should do next. Global sends
   your message to that agent and posts the agent's reply.

### Choose what to share

Each switch applies to the paired phone. Reconnecting or quitting normally keeps your choices.
**Remove Access** forgets that phone. **Turn Off** also closes the mobile connection. Pairing
again starts with every switch off, even for a phone with the same name.

If Programa closes unexpectedly or can’t save a change, Mobile Access pauses on the next Mac
launch. Open **Settings → Integrations → Mobile Access** on that Mac. Check the last saved
permissions and repository paths. A recent change may be missing. Choose **Resume Mobile Access**
to restore those choices for the same phone, or **Clear Permissions and Stay Offline** to leave
sharing off. Resuming after review does not restart queued phone tasks. If the settings are
unavailable, close other copies of Programa and choose **Retry**.
A Windows PC pauses the same way, and the review is in **Settings → Integrations → Mobile Access** on that PC.

| Setting | What the phone can do |
| --- | --- |
| **Share Open Workspaces** | See workspace names and agent status in the Inbox on iPhone. |
| **Share Global Chat** | See the shared conversation, workspace activity and terminal output. Message agents, approve prompts and revert tracked file changes. Chat history may mention repositories. |
| **Allow Typing in Terminals** | Type in live terminals, including shells. This requires Global Chat and turns off when Global Chat sharing stops. |
| **Share Task Repositories** | See all current and future Task Access repositories. On a Mac, use Inbox to run isolated tasks. With Global Chat, start proposed tasks, including ones that add a checkout to Task Access. Direct launches also require terminal typing. |
| **Allow Browsee Control** | Let Global Chat read and control tabs in Browsee on the Mac. This starts off for every phone. Enable terminal typing and task sharing first, then allow access in Browsee. Turning off either prerequisite clears this permission. |

On iPhone, open **Workspaces → … → Companion Inbox** to see shared workspaces or start your
first isolated task when the Mac’s task runner is available. Global Chat sharing can stay off.

Choose repositories under **Settings → Integrations → Task Access**. Opening a workspace,
starting Programa and pairing a phone leave this list alone. Removing the last repository turns
off task sharing. Changing phone permissions leaves the local repository list intact.

### Use Global

The workspace list shows which agents need input. Open a terminal preview for the latest output.
Add an excerpt to a draft to review it before sending it to the selected provider. When an existing
terminal cannot report an exact question or approval action, the preview still lets you answer: it
shows the last lines of the terminal, a reply field, and quick keys (Enter, y, n, 1, 2, 3, Esc and
Ctrl-C) that go into that terminal. Programa sends them only while the agent is waiting, never into a
sign-in or over text you have started typing at the Mac. The reply controls stay hidden until the Mac runs a version that
accepts them.
Refocusing Global after an hour shows workspace activity since the shared catch-up cursor.
When a Claude Code or Codex agent stops at its usage limit, Global names the terminal and the
reset time it read from the agent's notice. Choose **Resume at** and, a minute after the reset,
Programa types `continue` into that terminal and says so in the chat. It resumes only the same
agent process, with its limit notice still the last thing on screen, and never while a menu or
Claude Code's own automatic continue is up, where Enter would pick an option. Otherwise it
skips the resume and says why. A pending resume lives only until Programa quits; choose
**Don’t Resume** to cancel it. When Claude Code reports its own status (agent teams off, outside
tmux), it marks the terminal blocked at the limit, so Programa skips the resume and you continue
it yourself. A Windows PC offers the same resume; a time zone in the notice must be a name such as
`Europe/Lisbon` (an abbreviation such as `PST` reads as the PC's own zone).
**Import History** on the Mac can read a selected text or JSONL transcript once.

## What Global can do

A Global turn from your phone includes Task Access repositories only when you enable
**Share Task Repositories**. With task sharing and terminal typing both on, the Mac can also
provide Programa tools to the selected CLI, including tools to start agents and create worktrees.
When the Mac runs the CLI in read-only mode, these limits apply.

- Claude Code runs with `--safe-mode --restricted`, only its Read, Glob and Grep tools, no MCP
  servers, and no permission prompts. It can read the repositories under **Task Access**.
- Codex runs in its `read-only` sandbox with the `never` approval policy, web search, MCP servers,
  apps, plugins and hooks off, under a permissions profile (`programa_global_chat`) that lets it
  read only the repositories under **Task Access**, its own empty folder, its install folder and
  the system files commands need (Codex's `:minimal` set, which includes `/tmp`). It reads files
  with shell commands; the sandbox refuses every write, network connection and Programa's socket.
  It still loads your Codex skills.
- Neither gets your SSH agent or `~/.local/bin` on its `PATH`.

Global sees workspace names, agent activity, recent events and excerpts of terminal output.
It treats titles and output as untrusted data. It considers these options in order.

1. **The message is for an agent already working on it.** Programa types your own message into
   that agent's terminal right away only when you pinned the terminal: you attached a workspace
   with exactly one agent, or your message names exactly one workspace (holding one agent) or
   agent terminal by its title, and that is the terminal Global picked. It then posts
   “Sent to *workspace* › *terminal*” with a link. Otherwise the message is offered as a
   **Send It** card that names the workspace and terminal Global picked, so text a terminal shows
   can't steer your words to another agent. Global's own wording is never typed without you
   seeing it: when your message carries terminal output you attached, or can't be typed as it is
   (it starts with `/` or `!`), Global's wording goes on the card instead, with the reason. When
   the agent isn't waiting at its prompt, nothing is sent and Global says so.

   After a message is sent, Programa posts the agent's reply once, from that same agent and only
   from events after the message: when the agent finishes, “From *workspace* / *terminal*:” and the
   end of its output in a code block; when it asks you something, only “*workspace* is waiting for
   you.”, since its question shows on its own card. A different agent in the pane cancels the
   reply. When no reply comes within 30 minutes, Global says that instead. Replies owed are kept
   in memory, so quitting Programa drops them.
2. **The message is new work.** Global proposes a task card. See below.
3. **Anything else** (status, a question about an agent's output or about files) Global answers
   itself.

Text Global reads from files and terminals can try to steer it, so it is told to treat that text as
data, and what it could do with it is limited to the above. Terminal output you add to a draft is
sent to Global marked as untrusted data; if you edit inside it, the whole draft is sent as your
words.

A turn can take up to 5 minutes. Global shows that it is thinking until the reply arrives, and
**Stop** ends the turn early on either device. A turn that reaches the limit is stopped and Global
says so. Stopping a turn, or quitting Programa while a turn is still running, also ends the
commands that turn started. Replies are capped at 16 KB.

When Global answers a Codex approval prompt by itself (`globalChat.autoApprove`), that check
runs with no tools, in its own empty folder. It never answers an approval in a terminal whose
current turn came from a message Global sent: those wait for you until the turn ends or you answer
one. On Windows, Global runs the provider with no tools and a 100-second limit, and its task
cards start only in Task Access or a checkout already on the PC: it never offers to clone. A
Windows PC sends the same cards: Send It, Start, Ship and agents' asks.

## Cards in Global

Global and your agents ask you to decide with cards on both devices:

- **Send It** types a follow-up into an agent's terminal, when Global couldn't send your own words
  as they are.
- **Start** starts a task Global proposed, with a visible agent in a new workspace.
- **Ship** appears when Programa's own GitHub check finds a terminal's pull request open, passing
  and at the commit that terminal has checked out, and an agent runs in that terminal. Pressing it
  asks GitHub again. If the pull request is still open at that commit with every check passed,
  Ship types this line, pinned to the repository and the commit, into the agent:
  `Pull request #<number> passed its checks. Merge it now with: gh pr merge <number> --repo <owner/name> --match-head-commit <sha>`.
  Otherwise the card says why and types nothing; if GitHub could not be reached, a new card is
  offered for the same commit. **Hold** leaves it for later. Pull requests opened from a fork
  appear in the sidebar but never get a Ship card.
- An agent can ask you to decide with `programa ask "<question>" "<option>" "<option>"`. The card
  shows the agent's logo and its question as it wrote it, never as Global's own words. The option
  you pick is typed into its terminal as its reply. The agent can withdraw the question with
  `programa close-ask <id>`.

A card settles on its own once its answer no longer applies: a Ship card when the pull request
merges, closes or gets a new commit, an agent's question when the agent asks again, closes it, or
starts a new turn because you answered in the terminal. Cards from a workspace you make private
disappear.
A settled card keeps its text and shows what happened in place of its buttons. Programa types a
reply only into the same terminal, to the same agent, while it waits at its prompt; otherwise the
card says why nothing was sent. Cards live on the Mac in memory, so restarting Programa clears
them.

## Start a task from Global

To start a task from the phone, turn on **Share Global Chat** and **Share Task Repositories**
on the computer first. Ask Global to start work in a repository. It proposes a task with
a title and the full instructions a coding agent gets. Nothing runs until you press the card's
start button. Then the Mac creates a workspace on a new worktree, names it with the task's title,
and starts the agent Global uses (Claude Code or Codex) in its terminal with the instructions, as
if you had typed it there. The agent runs with your own settings and permissions, so its
questions and approvals reach the phone like any other agent's. The workspace opens in the
background without taking focus, so you can start a task from the phone and continue at the desk.

Global posts “Starting *title*…” when you press Start, then confirms once the agent's hooks report
it running in the new terminal. When that doesn't happen within 60 seconds, or the workspace can't
open, Global says so and offers the same task again on a new card. It closes the new workspace and
removes its worktree when nothing is running there; otherwise it leaves the workspace open for you
to check. The prompt file the agent's shell reads is deleted once the agent starts or the wait
ends, and at launch Programa deletes any left over for more than 10 minutes.

The repository can be one granted under **Task Access**, a Git checkout under your home folder,
or a GitHub repository your `gh` login can see, cloned or not. You don't need to grant it first.
Global can't search your disk, so give it the checkout's path or the GitHub `owner/name`; Programa
then looks for a checkout on the Mac itself. Global proposes a GitHub repository only by the
`owner/name` you gave, and never searches GitHub for one. The Mac clones a repository
only when its `owner/name` (or its GitHub URL) is in the message you sent that turn. The card says what pressing
it does:

- A granted repository shows **Start**. The card also shows its path when Global added it to
  **Task Access** or another granted repository has the same name.
- A checkout that isn't granted shows its path and **Start in** the folder name.
- A GitHub repository with no checkout on the Mac shows the folder it will be cloned into, whether
  it is public or private and whether it is a fork, and **Clone** `owner/name` **and start**.

Before the card appears, the Mac checks a path: it must be the top of a Git checkout under your
home folder, outside hidden folders such as `~/.claude`, outside Programa's worktrees folder, and
not on a `programa-mobile/` branch. For a GitHub repository it runs `gh repo view`, then looks for a
checkout whose `origin` is that repository, first among the granted ones and then up to three
folders deep in `~/Developer`, and shows a match as that checkout. Otherwise the card names
`~/Developer/<name>`, or `~/Developer/<name>-<owner>` when that folder exists.

On start, the Mac uses only what the card showed. A checkout must still be at the same path. A
clone goes only into the folder the card named, which must still be free; the Mac creates it
before running `gh repo clone`. The Mac then adds the checkout to **Task Access** as an additional
repository, where it shows in Settings and stays after the task ends, and starts the agent. A
repository added this way never becomes the primary repository, and workspace-wide tasks from the
iPhone inbox leave it out. **Task Access** needs a primary repository first, chosen in Settings,
because task storage belongs to it. Global posts a message when the checkout moved, the folder is
taken, the clone fails, **Task Access** has no primary repository, or it already holds 8
repositories.

An iPhone running an older Programa build can start only tasks in granted repositories. For any
other task, Global asks you to update the iPhone app or start the task on the Mac.

## Live updates

A paired iPhone holds one extra Iroh connection to the Mac, a push stream, so a new waiting
prompt, an approval, a workspace change or a new Global message shows up within about a second
instead of at the next poll. The phone opens it with a `subscribe` request and the Mac answers
with frames: a four-byte big-endian length, then JSON. Each frame carries the Mac's current
answer for one topic (`list` is the inbox snapshot, `global` is the Global chat snapshot), so the
phone applies it as it applies a poll's answer. A frame without a topic is a heartbeat, sent
about every 10 seconds; the phone treats 25 seconds of silence as a broken stream and reconnects
with a growing pause.

Every frame has a sequence number, and a reconnecting phone sends the last one it saw with the
epoch of that Mac run. The Mac keeps the last 256 changes (sequence and topic only, no payload)
and sends the current answer for each topic that changed since then. A phone from another
epoch, or one that fell further behind than the 256 changes, gets every topic. Sources the Mac
signals directly are the Global conversation, turns, cards, usage limits, workspace and tab
changes, agent prompts and hook events, and the task inbox. State without a hook, such as a
workspace rename or pull request checks, reaches the phone on a 5 second sweep.

The stream is an optimization. A Mac that supports it sets `supportsPush` in its inbox snapshot;
an older Mac never gets a `subscribe`. With the stream up, the phone polls every 30 seconds as
a backstop; while it is down, the phone polls at its usual pace. Programa on Windows does not
offer the stream yet, so an iPhone paired with it polls.

## Alerts when the app is closed

The iPhone can get a push notification when an agent asks a question, wants approval or finishes,
even with the app closed or the phone locked. Tapping it opens that agent's terminal in Global.
Each Mac sends the alerts itself, straight to Apple's push service; there is no relay server.

1. In Apple Developer, create an APNs key (Certificates, Identifiers & Profiles, Keys, enable
   Apple Push Notifications service) and download the `.p8` file once. Note its key ID and your team ID.
2. Keep the file outside any repository, for example `~/.config/programa/AuthKey_ABC123DEFG.p8`.
3. Add the three `phonePush` keys to `~/.config/programa/settings.json` (see `docs/settings-json.md`):

```json
{ "phonePush": { "keyPath": "~/.config/programa/AuthKey_ABC123DEFG.p8", "keyID": "ABC123DEFG", "teamID": "TEAM123456" } }
```

With any of the three empty, the Mac sends nothing and logs that once. The iPhone asks for
notification permission right after pairing and sends its device token to the Mac whenever the app
comes to the foreground. Builds run from Xcode use the APNs sandbox; TestFlight and App Store
builds use production, and the phone tells the Mac which.

The Mac skips an alert while the phone has its live stream open (the app is in the foreground).
Each prompt alerts once, a terminal at most once every 20 seconds for prompts and 60 seconds for
finished turns, and the Mac at most 8 alerts a minute. An alert carries the workspace and agent
name and a short scrubbed line: paths, links and key-like words become "…", and an approval names
only the tool, never the command.

Questions and approvals that open within five seconds of each other go out as one alert, "3 agents
are waiting for you.", with no terminal to open. A prompt you answer at the Mac in that time is left
out.

## Start an isolated task from Inbox

1. On the Mac, open **Settings → Integrations → Task Access**. Choose a repository or use
   **Use Open Workspaces** to select open Git workspaces. Confirm the Claude Code executable.
   Under **Mobile Access**, turn on **Share Task Repositories** for this phone.
2. Start a task with **New Task**. Start a second conversation for independent work. Replies in
   an existing conversation use that conversation's worktrees and Claude session.
3. After a reply appears, use the conversation's workspace link to find the worktree on the
   Mac. In that workspace, choose **Open Review Panel** from the command palette for the diff.

To see open Mac workspaces, turn on **Share Open Workspaces** in
**Settings → Integrations → Mobile Access**. The iPhone inbox shows workspace names and agent status across
Mac windows. Pull down to refresh immediately. Swipe left on an idle companion-created workspace
to close it on the Mac and keep its conversation and worktrees.

The Mac continues running a task when the iPhone app closes. Reopen the conversation to fetch
its latest messages. If Programa quits mid-turn, the worktree stays on disk and the conversation
shows it was interrupted. Start a new conversation to run more work after inspecting the
interrupted worktree. Removing access blocks new requests and pending launches. Regranting
access leaves queued requests from the revoked grant marked failed. Send a new message to retry.
A worker already running can finish on the Mac. Its conversation stays tied to its pairing.
A new pairing cannot open that Inbox history, even if you share the same repositories.

The pilot gives the Claude worker file tools scoped to its worktree. Shell commands, browser
automation, remote permission buttons, and iOS push notifications are outside the pilot.

## Verify cellular on device

With the Mac on its normal network and the iPhone’s Wi-Fi switched off, pair the phone. Check
that the Inbox is empty and Global is unavailable. Enable **Share Global Chat** and confirm a
reply appears on both devices. Turn on **Allow Typing in Terminals**, open a terminal preview and
confirm that an instruction reaches only the selected running agent. Switch providers with a
reviewed handoff. Reopen Global after one hour away and acknowledge the catch-up on one device.
Revoke the phone on the Mac and confirm the iPhone loses access.
