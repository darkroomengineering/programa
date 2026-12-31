# Mobile companion

Programa's native iOS and Android companion apps let you manage both **open workspaces** and **new workspaces** on your Mac or Windows PC while you are away from your desk. Connections run over encrypted Iroh QUIC streams and reconnect across Wi-Fi and cellular networks. The relay sees routing metadata such as IP addresses and timing; workspace state, terminal output, and agent sessions stay on your computer.

## Build the apps

- **macOS host:** build a tagged Debug app with `./scripts/reload.sh --tag companion` and launch it.
- **iOS app:** regenerate the project with `xcodegen generate --spec ios/project.yml`, open `ios/Programa.xcodeproj` in Xcode, pick a development signing team and connected iPhone (iOS 26+), and run the `Programa` scheme.
- **Android app:** build with Gradle (`cd android && ./gradlew testDebugUnitTest assembleDebug`) using JDK 17 and Android SDK 35.
- **Windows host:** see [windows/README.md](../windows/README.md) and **Settings → Integrations → Mobile Access**.

## Pair a phone

1. On your computer, open **Settings → Integrations → Mobile Access**, turn on Mobile Access, and choose **Pair a Phone…**. The QR pairing code expires after five minutes and carries a relay-only address with no LAN IPs.
2. Scan the QR code (or paste the pairing code) in Programa on iOS or Android.
3. Every new pairing starts with **all permissions off** so you explicitly grant only what that phone should do.

While an agent works and a phone is paired, Programa stops the Mac from sleeping on its own so the phone can still reach it. The Mac can sleep again two minutes after the last agent goes idle, or as soon as you remove the phone. On iPhone, **Settings → Connected Computer** shows whether the Mac is being kept awake, can sleep, or has this turned off. To turn it off, use **Keep Mac Awake While Agents Run** in **Settings → Agents** on the Mac. A Windows PC does the same; there the setting is **Keep PC Awake While Agents Run**.

## Choose what to share

Each switch applies to the currently paired phone. Reconnecting or quitting normally preserves your choices. **Remove Access** forgets that phone, and **Turn Off** forgets it and closes the mobile connection. An iPhone that is open when you remove it clears the workspaces, prompts and diffs it was showing right away and says it no longer has access; one that is closed does so the next time it reaches the Mac. After **Turn Off**, a phone that was closed hears nothing until Mobile Access is on again. The iPhone also removes the Programa alerts it still shows. When the Mac is only out of reach, the iPhone keeps showing what it last received. A Windows PC tells a removed iPhone the same way. Pairing again starts with every switch off.

If Programa exits unexpectedly or cannot save a configuration change, Mobile Access pauses on the next launch until you review the last saved permissions and repository folders in **Settings → Integrations → Mobile Access** and choose **Resume Mobile Access** or **Clear Permissions and Stay Offline**.

| Setting | What the phone can do |
| --- | --- |
| **View Workspaces** | See open workspaces, folders, Git branches, PR status/checks, listening ports, live terminal output, uncommitted diffs, and receive push alerts. |
| **Control Workspaces** | Requires **View Workspaces**. Answer agent questions and approvals, type into terminals (including full keyboard keys and paste), add/send/revert diff review comments, create/rename/close workspaces and panes, launch agents or shells, clone GitHub repositories, ship ready PRs, and stop listening ports. |
| **Global Chat (Ultron)** | Independent of Workspaces. Share the Ultron conversation and let Ultron coordinate workspaces from your phone. |
| **Allow Browsee Control** *(macOS)* | Requires **Global Chat** and **Control Workspaces** plus permission in Browsee. Lets Ultron inspect and control tabs in Browsee on the Mac. |

### Workspace Scope & Task Access

Under **Settings → Integrations → Task Access**, pick the folders and repositories your phone can create or clone workspaces in (up to 64 configured repositories, with **Use Open Workspaces** to add currently open Git checkouts quickly). Under **Mobile Access → Workspace Scope**, choose between:

- **Allowed Folders:** restrict new workspaces to your configured folders and open workspace checkouts.
- **Open Workspaces + Developer Folder:** also allow discovering and opening Git checkouts under `~/Developer` (or `%USERPROFILE%\Developer` on Windows).

Hidden directories (such as `~/.ssh`, `~/.claude`, and `~/.config`), paths outside your home folder, and workspaces marked private on desktop are always blocked.

## Manage open workspaces on the go

The **Workspaces** screen is the primary home on iOS and Android:

- **Needs Attention strip:** surfaces waiting tool permissions, agent questions (`programa ask`), usage-limit resumes, and green PRs ready to ship. One-tap **Allow** is offered only when the agent's hook reported the whole command. Paths, branches and long names show as typed. Emails and most keys are hidden, though a short password can be missed. A command has no one-tap **Allow** when something in it is hidden, when it has right-to-left letters or a word that mixes alphabets, or when its tool has inputs the card does not show. Without **Allow**, the phone opens the terminal for full inspection, with **Allow (Enter)** under the prompt.
- **Workspace list:** filter (`All`, `Needs You`, `Working`, `Ready`) or search across open workspaces. Each card shows title, folder/branch (and worktree badge), PR status/checks, listening ports, and active panes/agents. Swipe or open the menu to rename, add a pane, or close a workspace (pinned workspaces and the last workspace in a window are protected).
- **Unified Workspace screen:** tapping a workspace opens one view with a horizontal **Surface Strip** (switch panes/tabs, tap `+` to add a tab or split right/down, or close a pane) and three segments:
  - **Terminal:** live streaming output with automatic reconnect and a contextual dock showing waiting prompt actions, a natural reply field, and an expandable inline **Keyboard Bar** (`Esc`, `Tab`, sticky `Ctrl`, arrows, `Ctrl-C`, `⌫`, `⏎`, `Paste`, and send-without-Enter). While a sign-in or a password prompt is up, the phone shows a lock instead of the terminal and can't type there; see [Prompts that still need the computer](#prompts-that-still-need-the-computer) for what the lock misses. On the iPhone, **Settings → Live stream (beta)** draws the terminal from its own output, up to ten times a second, instead of receiving a screen at a time. It is off by default, and the switch is there only while the Mac offers the stream, which release builds don't yet. The lock works the same way. Images, links, notifications and clipboard commands that a program prints do nothing on the phone.
  - **Changes:** uncommitted Git diff viewer with tap-to-comment line reviews, **Send Review**, **Ask to Fix**, and **Revert File** (verified against file revision). Comments work whether or not the Review panel is open on the computer, and commenting opens nothing by default: the terminal keeps the comments, the panel shows them when you open it for that terminal, and closing the terminal drops them. They survive a restart on a Mac, not on Windows. They belong to the Git worktree you made them in: while the terminal is in another repository or worktree they are not shown or sent, and they are back when it returns. See `app.reviewPanel` in [settings.json](settings-json.md).
  - **Info:** folder path, Git branch/worktree status, PR checks and **Ship PR**, listening ports with **Stop**, published artifacts/recaps, workspace link sharing, rename, and close.

Every workspace or pane mutation triggered from your phone runs without stealing desktop focus.

### Prompts that still need the computer

With **Control Workspaces** on, you can answer what an agent asks in its terminal from the phone. These cases remain:

| Prompt | Why |
| --- | --- |
| A sign-in or password in a terminal | On a Mac, the phone's terminal view and Ultra's built-in terminal tools stop reading and typing while a program reports a sign-in or reads a line without showing it, as `sudo` does. Type the password on the Mac. The lock can miss prompts inside `ssh`, `tmux` or a container, and password fields a program draws itself. It prevents accidental input. Anyone allowed to type in another unlocked shell can still run the ordinary `programa` command there, with that shell's local socket access. On Windows the phone lock covers only sign-ins a program reports. |
| A prompt the agent reported, while someone is typing at it on the computer | **Allow**, **Deny**, an option from the card and **Allow (Enter)** are keys, so they would land in that text. The phone says the prompt changed on your computer, sends nothing and keeps the prompt. Answer it there, or clear the text and try again. This covers only prompts the agent reported to Programa. Options the phone read from the screen are sent as plain keys, whatever is typed there. |
| Anything in a private workspace | The phone never sees private workspaces. |
| A Codex approval | Use **Allow** on the full command card to approve once. **Allow (Enter)** and keyboard Enter sent with the prompt cannot safely distinguish the highlighted option. If only **Allow (Enter)** appears, answer on the computer. |
| A milestone approval gate (`gate.open`) | The phone does not list gates. Answer it on the computer or with `gate.resolve`. |
| A Browsee chat that waits for you | Programa on the Mac only points to it. You answer it in Browsee. |
| A dialog from the system, such as a macOS permission, Touch ID or an administrator password | The system draws it outside the terminal, and the phone shows only terminals. |

## Create new workspaces on the go

Tap **`+`** from Workspaces (when **Control Workspaces** is enabled) to launch a new background workspace in three modes:

- **Agent:** start Claude Code or Codex in a new Git worktree (optional branch and base branch) or an existing checkout, with an optional saved layout, title, and initial prompt.
- **Terminal:** open a plain shell workspace in an existing checkout or new worktree, with an optional saved layout and initial command.
- **Clone GitHub:** enter `owner/name` to preview repository visibility, fork status, and target folder via `gh repo view` on macOS or Windows, then confirm to run `gh repo clone` and open it directly as an Agent or Terminal workspace.

## Global Chat (Ultron)

When **Global Chat (Ultron)** is enabled on your computer, a second **Ultron** tab appears alongside **Workspaces**. When Global Chat is disabled on the host, the companion app shows **Workspaces** cleanly as its sole top-level view.

- Choose Global's reply style on desktop in **Settings → Agents → Global Chat Persona** and switch between Codex and Claude Code with a reviewed handoff note.
- Ultron shows a compact `"N waiting in Workspaces"` pill when prompts need attention, supports `@workspace` targeting, Follow-up / Task / Ship / Ask cards, usage-limit auto-resume scheduling, and versioned artifact diffs.

## Live updates & push alerts

- **Live push stream:** while the companion app is in the foreground, it holds a dedicated Iroh `.subscribe` connection receiving length-prefixed JSON frames for the `workspaces` and `global` topics plus 10-second heartbeats. When the stream drops, the phone reconnects with exponential backoff and falls back to periodic polling.
- **Closed-app alerts (iOS APNs):** on macOS, configure `phonePush` (`keyPath`, `keyID`, `teamID`) in `~/.config/programa/settings.json` with an Apple Developer `.p8` key so the Mac sends scrubbed push alerts directly to APNs whenever an agent asks a question, requests approval, or finishes while the phone is backgrounded. Tapping a notification opens that workspace and surface directly.

```json
{ "phonePush": { "keyPath": "~/.config/programa/AuthKey_ABC123DEFG.p8", "keyID": "ABC123DEFG", "teamID": "TEAM123456" } }
```

An alert for an approval names the tool, never the command or a path. Alerts are gated on **View Workspaces**, skipped while the phone's live stream is open, rate-limited per terminal and globally, and batched when multiple prompts arrive within five seconds.

## Verify cellular on device

With your computer on its normal network and your phone on cellular:

1. Pair the phone and confirm **View Workspaces**, **Control Workspaces**, and **Global Chat** all start off.
2. Enable **View Workspaces** only and verify open workspaces, branches, ports, diffs, and live terminal output stream cleanly while mutating controls stay read-only.
3. Enable **Control Workspaces** and verify answering prompts, typing with the inline keyboard bar, adding/closing a pane, creating a new Terminal or Agent worktree workspace, and cloning a GitHub repository work without stealing desktop focus.
4. Enable **Global Chat (Ultron)** to verify the second tab appears and hides cleanly again when toggled off.
5. With the companion open, choose **Remove Access** on the Mac and confirm the iPhone clears shared content right away and says it no longer has access. Pair again, close the companion, remove it, and confirm the same when you open it.
