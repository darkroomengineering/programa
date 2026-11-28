# Programa Slack bot

DM the bot from Slack on your phone to start work on a repository. Each new
top-level message opens a separate worktree in Programa on your Mac. Reply in
the Slack thread to continue with the same Claude Code session. The bot sends
Claude's response back to that thread and includes the workspace address.

## Set up the private app

1. Create a Slack app from this manifest in the workspace you want to use.
   Install it there. In **Basic Information**, generate an app-level token with
   `connections:write`. Get the bot token from **OAuth & Permissions**.

   ```yaml
   display_information:
     name: Programa
   features:
     bot_user:
       display_name: Programa
     app_home:
       messages_tab_enabled: true
       messages_tab_read_only_enabled: false
   oauth_config:
     scopes:
       bot:
         - chat:write
         - im:history
   settings:
     event_subscriptions:
       bot_events:
         - message.im
     socket_mode_enabled: true
   ```

2. Use a Programa macOS build that includes this feature. In **Settings →
   Automation**, select **Password mode**. Keep Programa open. Sign in to
   Claude Code on the same Mac. The bot requires Node.js 24+ and Claude Code
   2.1.332+ with `--restricted` and `--permission-prompts` support.

3. Supply the two tokens as `SLACK_APP_TOKEN` and `SLACK_BOT_TOKEN` in the bot
   process environment. Set the app, workspace, and member IDs to authorize one
   person. Start the bridge from this checkout on the Mac.

   ```sh
   export SLACK_APP_ID=A0123456789
   export SLACK_TEAM_ID=T0123456789
   export SLACK_USER_ID=U0123456789
   export PROGRAMA_BOT_REPO="/absolute/path/to/your/checkout"
   export PROGRAMA_BOT_CLAUDE="$(command -v claude)"
   export PROGRAMA_SOCKET_PATH="$HOME/Library/Application Support/programa/programa.sock"
   node scripts/programa-slack-bot.mjs
   ```

   The bridge reads Programa's saved socket password by default.
   `PROGRAMA_SOCKET_PASSWORD` can override it. For a tagged debug build, set
   `PROGRAMA_SOCKET_PATH` to that build's socket. `PROGRAMA_BOT_BASE` selects
   the initial git ref and defaults to `HEAD`. `PROGRAMA_BOT_STATE` overrides
   the default private directory at
   `~/Library/Application Support/programa/slack-bot`.

   Run one bridge per Slack app and state directory, and keep the Mac awake
   while using it. The worker launch requires a POSIX-compatible login shell
   such as zsh or bash.

## Use it from your phone

1. Open the Slack app's Messages tab and send a task. Send another top-level
   message to start work in a different worktree.
2. Reply within the original message's thread when Claude asks a question or
   you want to give it another task. Replies to unfamiliar threads are ignored.
   Turns queue in order within each thread and can run in parallel across
   threads.
3. On the Mac, open the `programa://workspace/…` address in the Slack reply.
   If Slack displays it as text, copy the address into the macOS browser
   address bar. In Programa, choose **Open Review Panel** from the command
   palette to inspect the changes.

The bot saves a message before acknowledging it to Slack. Queued messages and
Claude session IDs survive a bridge restart. After a Mac restart, start the
bridge again. A turn interrupted during execution may have edited files, so
the bridge reports the interruption and preserves the worktree for inspection.
Slack messages sent while the bridge is offline may need to be sent again.
Slack can receive a duplicate reply if the Mac stops between posting it and
recording delivery.

This pilot gives Claude file tools in the worktree. Commands, browser tools,
GitHub and Linear writes, and remote permission buttons are outside the
pilot. Claude should state when it could not run checks. The local state
database holds pending prompts and results, and Claude Code keeps its own
session transcript. Replies are sent through Slack, so use an approved Slack
workspace for your repository data.

See [Slack Socket Mode](https://docs.slack.dev/apis/events-api/using-socket-mode/)
and the [Claude Code CLI flags](https://code.claude.com/docs/en/cli-reference).
