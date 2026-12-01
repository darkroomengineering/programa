# iPhone companion

Global is a native chat shared by Programa on the Mac and its iPhone companion. The Mac owns
the conversation and runs the selected Codex or Claude Code CLI using its local sign-in. The
iPhone can reconnect over cellular through an Iroh relay. The connection is encrypted between
the iPhone and Mac. The relay sees routing metadata such as IP addresses and timing.

Programa on Windows pairs too: **Settings → iPhone Companion** has the same pairing, sharing and
removal controls, and Global behaves as below with “PC” for “Mac”. Starting isolated tasks from
the iPhone inbox needs a Mac for now. See [windows/README.md](../windows/README.md).

## Build the pilot

- Build the Mac app with `./scripts/reload.sh --tag ios-cellular` and open the tagged app.
- On the iPhone, use a development build of the `Programa` scheme in the generated iOS project.
  Generate it with `xcodegen generate --spec ios/project.yml`. Open
  `ios/Programa.xcodeproj` in Xcode, select a development signing team and a connected iPhone,
  then run the scheme. The iPhone requires iOS 26 or later.
- Install Codex or Claude Code on the Mac and sign in with `codex login` or `claude auth login`.
  Global uses the local CLI sign-in.

## Use Global on both devices

Choose Global’s reply style on the Mac in **Settings → Automation → Agents → Global Chat Persona**.
New turns from either device use this selection.

1. Open **Global** above Workspaces on the Mac. Choose Codex or Claude Code. Before switching,
   review and edit the handoff text the next provider will receive.
2. On the Mac, open **Settings → Integrations → iPhone Companion**. Turn on iPhone access and
   generate a pairing code. The code expires after five minutes and enrolls one phone.
3. Scan the QR code on the iPhone. On the Mac, enable **Share Global Chat** to give that phone
   access to the conversation and terminals across your open workspaces. That phone can also have
   Global run commands on this Mac with full access, as you. You can turn sharing
   off or revoke the phone in the same settings.
4. Ask Global what is running or give it an instruction for a specific workspace. Review the
   terminal and text before confirming a suggested follow-up. Programa rechecks the live target
   before delivery.

The workspace list shows which agents need input. Open a terminal preview for the latest output.
Add an excerpt to a draft to review it before sending it to the selected provider. When an existing
terminal cannot report an exact question or approval action, answer it in Programa on the Mac.
Refocusing Global after an hour shows workspace activity since the shared catch-up cursor.
When a Claude Code or Codex agent stops at its usage limit, Global names the terminal and the
reset time it read from the agent's notice. Choose **Resume at** and, a minute after the reset,
Programa types `continue` into that terminal and says so in the chat. It resumes only the same
agent process, with its limit notice still the last thing on screen, and never while a menu or
Claude Code's own automatic continue is up, where Enter would pick an option. Otherwise it
skips the resume and says why. A pending resume lives only until Programa quits; choose
**Don’t Resume** to cancel it. When Claude Code reports its own status (agent teams off, outside
tmux), it marks the terminal blocked at the limit, so Programa skips the resume and you continue
it yourself.
**Import History** on the Mac can read a selected text or JSONL transcript once.

## What Global can do

On the Mac, Global acts for you with your own tools. Each message runs the selected CLI once with
your tools, MCP servers, `gh` and settings, and nothing asks for permission: Claude Code runs
with `--permission-mode bypassPermissions`, and Codex runs with the `danger-full-access` sandbox
and the `never` approval policy. Ask it to check a pull request, run a command, or change a
repository, and it does the work itself and reports what it ran. It starts in an empty folder in
Programa's Application Support directory and reaches your repositories by absolute path.
Messages from a paired iPhone run the same way, with full access on the Mac, so anyone using that
phone while **Share Global Chat** is on can act as you on the Mac.

Global can do anything you can do in a terminal, so text it reads from files, web pages or issues
can try to steer it. Terminal output you add to a draft is sent to Global marked as untrusted
data; if you edit inside it, the whole draft is sent as your words. Global is told to wait for **Send It** before messaging a running agent and
for **Start** before starting a task. Those buttons are an instruction to Global, not a
safeguard: with full access it can type into a terminal or start work itself if it decides to.

A turn can take up to 15 minutes. Global shows that it is thinking until the reply arrives, and
**Stop** ends the turn early on either device. A turn that reaches the limit is stopped and Global
says so. Stopping a turn, or quitting Programa while a turn is still running, also ends the
commands that turn started and that are still attached to it. Quitting does not end background
commands left by a turn that already finished. A process that detached itself (a daemon, or one
started with `setsid`), and anything left running after Programa crashes or is force-quit, can
keep running. Replies are capped at 16 KB.

When Global answers an agent's approval prompt by itself (`globalChat.autoApprove`), that check
runs with no tools, in its own empty folder. On Windows, Global runs the provider with no tools and a 100-second limit, and
has no **Stop** button.

## Cards in Global

Global and your agents ask you to decide with cards on both devices:

- **Send It** types a follow-up Global suggested into an agent's terminal.
- **Start** runs a task Global proposed in a new worktree.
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

Ask Global, on the Mac or the iPhone, to start new work in a repository, and it proposes a task:
a title and the full instructions a coding agent gets. Nothing runs until you press the card's
start button. The task runs in a new worktree on the Mac, so you can start it from the phone
and continue at the desk.

The repository can be one granted under **Task Access**, a Git checkout under your home folder,
or a GitHub repository your `gh` login can see, cloned or not. You don't need to grant it first.
Global looks for a repository you name as a checkout on the Mac. It proposes a GitHub repository
only by the `owner/name` you gave, and never searches GitHub for one. The Mac clones a repository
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
repository, where it shows in Settings and stays after the task ends, and starts the task. A
repository added this way never becomes the primary repository, and workspace-wide tasks from the
iPhone inbox leave it out. **Task Access** needs a primary repository first, chosen in Settings,
because task storage belongs to it. Global posts a message when the checkout moved, the folder is
taken, the clone fails, **Task Access** has no primary repository, or it already holds 8
repositories.

An iPhone running an older Programa build can start only tasks in granted repositories. For any
other task, Global asks you to update the iPhone app or start the task on the Mac.

## Start an isolated task from Inbox

1. On the Mac, open **Settings → Integrations**. Under **iPhone Companion**, choose
   **Use Open Workspaces** to grant access to your open Git workspaces, or choose one repository.
   Confirm the Claude Code executable.
2. Start a task with **New Task**. Start a second conversation for independent work. Replies in
   an existing conversation use that conversation's worktrees and Claude session.
3. After a reply appears, use the conversation's workspace link to find the worktree on the
   Mac. In that workspace, choose **Open Review Panel** from the command palette for the diff.

To see workspaces you already have open on the Mac, turn on **Share Open Workspaces** in
**Settings → Integrations**. The iPhone inbox shows workspace names and agent status across
Mac windows. Pull down to refresh immediately. Swipe left on an idle companion-created workspace
to close it on the Mac and keep its conversation and worktrees.

The Mac continues running a task when the iPhone app closes. Reopen the conversation to fetch
its latest messages. If Programa quits mid-turn, the worktree stays on disk and the conversation
shows it was interrupted. Start a new conversation to run more work after inspecting the
interrupted worktree. Disabling access revokes the phone. Jobs stay visible in their worktrees
on the Mac and remain private to the phone identity that created them.

The pilot gives the Claude worker file tools scoped to its worktree. Shell commands, browser
automation, remote permission buttons, and iOS push notifications are outside the pilot.

## Verify cellular on device

With the Mac on its normal network and the iPhone's Wi-Fi switched off, pair the phone, start
a Global turn, and confirm the reply appears on both devices. Open a terminal preview and
confirm that an instruction reaches only the selected running agent. Switch providers with a
reviewed handoff. Reopen Global after one hour away and acknowledge the catch-up on one device.
Revoke the phone on the Mac and confirm the iPhone loses access.
