# Where tests live

Four directories, because there are four harnesses. They are not versions of
each other, and `tests_v2` is not "the second attempt at `tests`".

| Directory | Language | Needs a running app? | Run by |
|---|---|---|---|
| `tests/` | shell + python | no | `workflow-guard-tests`, CLI steps in `ci.yml` |
| `tests_v2/` | python | **yes** | `socket-integration-tests` (`ci_subset.txt`), lag/perf jobs, the nightly extended-tests workflow (`nightly_subset.txt`) |
| `programaTests/` | Swift (XCTest) | launches its app test host | `unit-tests` (`programa-unit` scheme) |
| `programaUITests/` | Swift (XCUITest) | launches its own | `ui-regressions`, the nightly extended-tests workflow (`scripts/nightly-ui-classes.txt`) |

## What `_v2` means

The v2 **socket API** is the JSON-RPC surface listed in `contracts/v2/methods.json`,
whose methods look like `debug.command_palette.visible` or `snapshot.restore`.
Those tests connect to a running Programa over its control socket and drive the
app through that API. The name is about the protocol, not about a previous
generation of tests. There is no `tests_v1`.

## Which one to write in

**`tests/`** — the thing under test is a script or a build artifact, and no app
is involved. Shell scripts here guard `scripts/*.sh`, the CI workflows, DMG
creation, and release assets. The four python files here (`test_cli_*.py`) drive the `programa` CLI binary
as a subprocess through `PROGRAMA_CLI_BIN`.

**`tests_v2/`** — the thing under test is app behaviour you can observe over the
socket. Everything here talks to a live instance, whether through `tests_v2/programa_client.py` or
by speaking JSON-RPC directly. The lag/perf/CPU harnesses live here for that
reason.

**`programaTests/`** — policy types, decision functions, snapshot encoding,
layout maths, and AppKit integration through the configured app test host.
Cheapest and fastest, so prefer it when a behaviour can be reached this way.
When it cannot, add a small seam so it can, rather than reaching for a socket
test. See the test-quality policy in `CLAUDE.md`.

**`programaUITests/`** — behaviour that only exists through real event
delivery and AppKit: clicks, drags, menus, focus.

## Running them

`tests_v2/programa_client.py` refuses to connect to an app built from different
sources than the checkout it lives in. It compares the app's
`system.identify` `build.source_fingerprint` with `scripts/source-fingerprint.sh`,
which hashes only app inputs, so editing a test does not count. Rebuild with
`reload.sh --tag`, or set `PROGRAMA_ALLOW_STALE_BUILD=1` to run anyway.

`.github/workflows/nightly-extended-tests.yml` runs, once a night and on demand,
the tests that are too slow or too load-sensitive to gate PRs:
`tests_v2/nightly_subset.txt` and `scripts/nightly-ui-classes.txt`. To try a new
test before listing it, dispatch that workflow with `v2_files` or `ui_classes`.
Files in neither a CI list nor the nightly list are not run anywhere.

Per `CLAUDE.md`, tests are **not run locally** — they run on CI or the VM.
`programa-unit` is the local unit-test exception, but it is **app-hosted**:
the project's default `TEST_HOST` points to the untagged Debug app. Use tagged
bundle-name/identifier overrides and isolated derived data with `build-for-testing`,
then inspect a copy of its generated `.xctestrun` before `test-without-building`.
Its `TestHostBundleIdentifier` must match the built tagged app; Xcode can leave
the original identifier in that field. If moving the copy out of `Build/Products`,
resolve its `__TESTROOT__` paths to absolute product paths. Overriding `TEST_HOST`
to the app copied by `reload.sh` fails Xcode's scheme build-graph validation.
Do not run the default untagged test host. XCTest disables WAL/escrow, but the
host can still create windows, start shells, and mutate its own preferences.
`tests_v2` in particular will attach to whatever socket it
finds, which is why running it locally risks driving your real Programa
instance rather than a build under test.

## The iPhone app against the Mac app

`scripts/run-phone-harness.sh` pairs the iPhone app, in a simulator, with the Mac app over the relays both apps
ship with, then uses the phone the way a person would. A stand-in agent (`scripts/phone-harness-agent.c`) takes
Claude Code's place and reports through the real `programa claude-hook`. The phone's side is
`ios/ProgramaUITests/`, the Mac's is `programaUITests/MobileAccessPairingUITests.swift`.

It runs on demand only and refuses to run outside CI. To start it on a branch without the workflow's other tests:

```bash
gh workflow run nightly-extended-tests.yml --ref <branch> \
  -f run_v2=false -f run_ui=false -f run_idle_cpu=false -f run_phone_harness=true
```

The checks take about half an hour after the builds. Their results are in the run's summary and in `result.txt` in
the `phone-harness` artifact, beside the screenshots and logs. A failed check does not stop the ones after it, but
the three comment checks build on each other, so one failure there can bring the next with it. A relay that cannot
be reached fails the first check, and the others then do not run.

| Check, as named in `result.txt` | What it covers |
|---|---|
| the phone and the Mac pair | Turning on Mobile Access, pairing with the copied code, every permission off at first, then View and Control Workspaces turned on |
| Allow on the phone answers the exact command | The card shows the whole command, and Allow sends the agent one `1` and nothing else |
| a file edit is answered from its terminal | The card names the file and offers no Allow; Review opens the terminal, and Allow (Enter) answers it there |
| a question shows its options and takes a pick | The card shows the question and both options, and the second one reaches the agent |
| a menu takes a typed reply and Esc | A menu no hook reports: a reply sent with the keyboard's Send, one with the app's Send, then Esc closes the menu |
| Allow is refused while the person types at the Mac | The phone says so, the prompt stays, and the agent receives only what was typed at the Mac |
| Allow (Enter) is refused while the person types at the Mac | The same for the button in the terminal view |
| a comment waits on the Mac until Review is opened | With default settings nothing opens on the Mac; the Review panel shows the comment once opened, and the phone can delete it |
| a comment from the phone shows on the Mac | The same with the Review panel already open |
| both comments reach the agent as one message | One comment from each side, sent from the phone as one paste and one Return |
| Ask the Agent to Fix names the file | The agent receives one submitted request that names the file |
| a revert of a file that changed is refused | The file changes after the phone showed it; the phone says so and the file keeps its content |
| a confirmed revert restores the file | The confirmation names the file, and the file is back at the last commit |
| the Mac is kept awake while an agent works | `pmset` lists Programa's hold, and the phone says the Mac is kept awake |
| the Mac can sleep two minutes after the agents stop | The hold is gone, and the phone says the Mac can sleep |
| the phone says when the setting is off | Turning the setting off ends the hold while an agent works, and the phone says so |
| removing access clears the phone and the hold | The workspaces leave the phone, it says it has no access, and the hold ends while the agent still works |
| a new pairing starts with everything off | Forgetting the Mac on the phone, pairing again, every permission off, then Mobile Access turned off |

A person still has to check, with the released apps:

- **A real iPhone:** scanning the code with the camera, changing networks, alerts while the app is closed, and
  removing access while the app is closed.
- **A real Claude Code or Codex turn:** what the agent does with an answer, a review or a request to fix.
- **Real idle sleep:** the checks read the hold; no Mac is left alone long enough to sleep.
- **Japanese input and text:** confirming a conversion with the keyboard, dictation, and whether text is cut off.

The pairing code is a live credential for five minutes. It is never printed, screenshots are skipped while it shows,
and a log is uploaded only after it was searched for the code. The result bundles can hold a recording of the screen,
so they are not uploaded and are deleted with the rest of the work folder.
