import { spawn } from 'node:child_process'
import { randomUUID } from 'node:crypto'
import { lstatSync, mkdirSync, readFileSync, realpathSync, statSync } from 'node:fs'
import { createConnection } from 'node:net'
import { isAbsolute, join, resolve } from 'node:path'
import { DatabaseSync } from 'node:sqlite'
import { setTimeout as delay } from 'node:timers/promises'
import { fileURLToPath } from 'node:url'

const entry = fileURLToPath(import.meta.url)
const turnTimeout = 10 * 60_000
const launchTimeout = 90_000
const slackID = /^[A-Z][A-Z0-9]+$/
const eventID = /^Ev[A-Za-z0-9]+$/
const timestamp = /^\d+\.\d+$/
const uuid = /^[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$/i

export function messageFromSlack(envelope, { team, user, app }) {
  const { api_app_id: appID, event, event_id: id, team_id: teamID, type } = envelope.payload ?? {}
  if (envelope.type !== 'events_api' || type !== 'event_callback' || teamID !== team
    || appID !== app || event?.user !== user || event.type !== 'message' || event.channel_type !== 'im'
    || event.subtype || event.bot_id || typeof id !== 'string' || !eventID.test(id)
    || typeof event.channel !== 'string' || !/^D[A-Z0-9]+$/.test(event.channel)
    || typeof event.ts !== 'string' || !timestamp.test(event.ts)
    || (event.thread_ts !== undefined && (typeof event.thread_ts !== 'string' || !timestamp.test(event.thread_ts)))
    || typeof event.text !== 'string') return null
  const text = event.text.trim()
  if (!text || Buffer.byteLength(text) > 16_384) return null
  return { id, channel: event.channel, thread: event.thread_ts ?? event.ts, root: !event.thread_ts, text }
}

export function openState(directory) {
  process.umask(0o077)
  mkdirSync(directory, { recursive: true, mode: 0o700 })
  const info = lstatSync(directory)
  if (!info.isDirectory() || info.uid !== process.getuid() || (info.mode & 0o077) !== 0) {
    throw new Error('Bot state directory must be private and owned by the current user')
  }
  const filename = join(directory, 'state.sqlite')
  const existing = lstatSync(filename, { throwIfNoEntry: false })
  if (existing && (!existing.isFile() || existing.uid !== process.getuid() || (existing.mode & 0o077) !== 0)) {
    throw new Error('Bot state database must be a private file owned by the current user')
  }
  const db = new DatabaseSync(filename)
  db.exec(`
    PRAGMA busy_timeout = 5000;
    PRAGMA journal_mode = WAL;
    PRAGMA foreign_keys = ON;
    CREATE TABLE IF NOT EXISTS identity (id INTEGER PRIMARY KEY CHECK (id = 1), value TEXT NOT NULL);
    CREATE TABLE IF NOT EXISTS bridge (id INTEGER PRIMARY KEY CHECK (id = 1), pid INTEGER NOT NULL);
    CREATE TABLE IF NOT EXISTS jobs (
      id TEXT PRIMARY KEY,
      channel TEXT NOT NULL,
      thread TEXT NOT NULL,
      path TEXT,
      workspace TEXT,
      started INTEGER NOT NULL DEFAULT 0,
      UNIQUE (channel, thread)
    );
    CREATE TABLE IF NOT EXISTS turns (
      id TEXT PRIMARY KEY,
      job TEXT NOT NULL REFERENCES jobs(id),
      prompt TEXT NOT NULL,
      state TEXT NOT NULL DEFAULT 'queued' CHECK (state IN ('queued', 'launching', 'running', 'ready', 'sent')),
      deadline INTEGER,
      result TEXT,
      surface TEXT
    );
    CREATE INDEX IF NOT EXISTS turns_state ON turns(state);
  `)
  return db
}

export function bindIdentity(db, identity) {
  const value = JSON.stringify(identity)
  db.prepare('INSERT OR IGNORE INTO identity VALUES (1, ?)').run(value)
  if (db.prepare('SELECT value FROM identity WHERE id = 1').get().value !== value) {
    throw new Error('Bot state belongs to a different Slack identity or repository')
  }
}

function claimBridge(db) {
  transaction(db, () => {
    const owner = db.prepare('SELECT pid FROM bridge WHERE id = 1').get()
    if (owner) {
      try {
        process.kill(owner.pid, 0)
        throw new Error('A Slack bot is already running for this state directory')
      } catch (error) {
        if (error.code !== 'ESRCH') throw error
      }
    }
    db.prepare('INSERT OR REPLACE INTO bridge VALUES (1, ?)').run(process.pid)
  })
}

function transaction(db, work) {
  db.exec('BEGIN IMMEDIATE')
  try {
    const value = work()
    db.exec('COMMIT')
    return value
  } catch (error) {
    db.exec('ROLLBACK')
    throw error
  }
}

export function enqueue(db, message) {
  return transaction(db, () => {
    if (message.root) {
      db.prepare('INSERT OR IGNORE INTO jobs (id, channel, thread) VALUES (?, ?, ?)')
        .run(randomUUID(), message.channel, message.thread)
    }
    return db.prepare(`
      INSERT OR IGNORE INTO turns (id, job, prompt)
      SELECT ?, id, ? FROM jobs WHERE channel = ? AND thread = ?
    `).run(message.id, message.text, message.channel, message.thread).changes === 1
  })
}

export function reserveTurns(db, now, limit) {
  return transaction(db, () => {
    const turns = db.prepare(`
      SELECT turns.id, turns.job, jobs.path FROM turns JOIN jobs ON jobs.id = turns.job
      WHERE turns.state = 'queued' AND NOT EXISTS (
        SELECT 1 FROM turns AS other WHERE other.job = turns.job AND
          (other.state IN ('launching', 'running') OR (other.state = 'queued' AND other.rowid < turns.rowid))
      )
      ORDER BY turns.rowid LIMIT ?
    `).all(limit)
    for (const turn of turns) {
      db.prepare("UPDATE turns SET state = 'launching', deadline = ? WHERE id = ?")
        .run(now + launchTimeout, turn.id)
    }
    return turns
  })
}

export function claimTurn(db, id, cwd, surface, now) {
  return transaction(db, () => {
    const turn = db.prepare(`
      SELECT turns.prompt, jobs.id AS session, jobs.path, jobs.started
      FROM turns JOIN jobs ON jobs.id = turns.job
      WHERE turns.id = ? AND turns.state = 'launching' AND turns.deadline > ?
    `).get(id, now)
    if (!turn || turn.path !== cwd) return null
    db.prepare("UPDATE turns SET state = 'running', deadline = ?, surface = ? WHERE id = ?")
      .run(now + turnTimeout + 30_000, surface, id)
    db.prepare('UPDATE jobs SET started = 1 WHERE id = ?').run(turn.session)
    return turn
  })
}

function finishTurn(db, id, state, result) {
  db.prepare("UPDATE turns SET state = 'ready', result = ?, prompt = '' WHERE id = ? AND state = ?")
    .run(result, id, state)
}

class RPCError extends Error {
  constructor(code) {
    super(`Programa RPC failed (${typeof code === 'string' && /^[a-z_]+$/.test(code) ? code : 'unknown'})`)
    this.code = code
  }
}

function rpc({ socket, password }, method, params) {
  const info = lstatSync(socket, { throwIfNoEntry: false })
  if (!info?.isSocket() || info.uid !== process.getuid()) {
    throw new Error('Waiting for a Programa socket owned by the current user')
  }
  return new Promise((resolveCall, reject) => {
    const client = createConnection(socket)
    let input = ''
    const send = (id, name, args) => client.write(JSON.stringify({ id, method: name, params: args }) + '\n')
    client.setEncoding('utf8')
    client.setTimeout(30_000, () => client.destroy(new Error('Programa socket timed out')))
    client.once('error', reject)
    client.once('close', () => reject(new Error('Programa socket closed')))
    client.once('connect', () => send('auth', 'auth.login', { password }))
    client.on('data', (chunk) => {
      input += chunk
      let newline
      while ((newline = input.indexOf('\n')) >= 0) {
        const line = input.slice(0, newline)
        input = input.slice(newline + 1)
        try {
          const response = JSON.parse(line)
          if (response.id !== 'auth' && response.id !== 'call') continue
          if (!response.ok) throw new RPCError(response.error?.code)
          if (response.id === 'auth') send('call', method, params)
          else {
            resolveCall(response.result)
            client.destroy()
          }
        } catch (error) {
          client.destroy(error)
        }
      }
    })
  })
}

function shellWord(value) {
  return "'" + value.replaceAll("'", "'\\''") + "'"
}

async function launchTurn(db, config, turn) {
  const branch = `programa-bot/${turn.job}`
  const request = { repo: config.repository, branch }
  const existing = () => rpc(config, 'worktree.open', request)
  let worktree
  try {
    worktree = await existing()
  } catch (error) {
    if (error.code !== 'worktree_not_found' || turn.path) throw error
    try {
      worktree = await rpc(config, 'worktree.create', { ...request, base: config.base })
    } catch (error) {
      if (error.code !== 'branch_checked_out') throw error
      worktree = await existing()
    }
  }
  const cwd = realpathSync(worktree.worktree.path)
  if (turn.path && turn.path !== cwd) throw new Error('Worktree moved')
  if (!uuid.test(worktree.workspace_reference_id ?? '')) throw new Error('Programa does not support stable workspace links')
  db.prepare('UPDATE jobs SET path = ?, workspace = ? WHERE id = ?')
    .run(cwd, worktree.workspace_reference_id, turn.job)
  const command = [process.execPath, entry, 'worker', config.directory, config.claude, turn.id]
  if (command.some((value) => /[\u0000-\u001f\u007f]/.test(value))) throw new Error('Invalid worker command path')
  await rpc(config, 'surface.create', {
    workspace_id: worktree.workspace_id,
    cwd,
    type: 'terminal',
    initial_command: command.map(shellWord).join(' '),
  })
}

export function runClaude(executable, cwd, { started, session, prompt }) {
  if (!uuid.test(session) || !isAbsolute(executable)) throw new Error('Invalid worker setup')
  const args = [
    '--print', '--output-format', 'json', '--safe-mode', '--restricted',
    '--permission-mode', 'acceptEdits', '--permission-prompts', 'none',
    '--tools', 'Read,Glob,Grep,Edit,Write', '--disallowedTools', 'mcp__*',
    '--strict-mcp-config', '--mcp-config', '{"mcpServers":{}}',
    '--append-system-prompt',
    'Reply with a brief result or ask the user a specific follow-up question. Your reply will be sent to the authorized user in Slack. Keep it under 2,000 characters. Never include secrets, raw tool output, or large diffs. Report checks as unrun when execution is unavailable.',
    started ? '--resume' : '--session-id', session,
  ]
  const env = { ...process.env }
  for (const name of Object.keys(env)) {
    if (name.startsWith('SLACK_') || name.startsWith('PROGRAMA_') || name === 'CLAUDECODE') delete env[name]
  }
  return new Promise((resolveTurn, reject) => {
    const child = spawn(executable, args, { cwd, env, stdio: ['pipe', 'pipe', 'ignore'] })
    let output = ''
    const timer = setTimeout(() => child.kill('SIGKILL'), turnTimeout)
    child.stdout.setEncoding('utf8')
    child.stdout.on('data', (chunk) => {
      output += chunk
      if (output.length > 8_000_000) child.kill('SIGKILL')
    })
    child.stdin.on('error', () => child.kill('SIGKILL'))
    child.once('error', reject)
    child.once('close', (status) => {
      clearTimeout(timer)
      try {
        if (status !== 0) throw new Error('Claude exited before returning a result')
        const result = JSON.parse(output)
        if (result.type !== 'result' || result.is_error !== false || result.session_id !== session
          || typeof result.result !== 'string' || !result.result.trim()) throw new Error('Invalid Claude result')
        resolveTurn(result.result.trim().slice(0, 2_800))
      } catch (error) {
        reject(error)
      }
    })
    child.stdin.end(prompt)
  })
}

async function worker(directory, claude, id) {
  const db = openState(directory)
  const cwd = realpathSync(process.cwd())
  const surface = process.env.PROGRAMA_SURFACE_ID
  if (!uuid.test(surface ?? '')) throw new Error('Worker must run inside a Programa terminal')
  const turn = claimTurn(db, id, cwd, surface, Date.now())
  if (!turn) return
  console.log('Programa Slack bot — Claude is working')
  try {
    const result = await runClaude(claude, cwd, turn)
    finishTurn(db, id, 'running', result)
    // A model response can contain escape sequences. Keep terminal output inert.
    console.log(result.replace(/[^\P{Cc}\n\t]/gu, ''))
  } catch {
    const result = turn.started
      ? 'Claude could not finish or resume this turn. Your workspace and changes are still on the Mac.'
      : 'Claude could not finish its first turn. Check Claude sign-in and the worktree on the Mac. Start a new DM message if the session cannot resume.'
    finishTurn(db, id, 'running', result)
    console.error(result)
  } finally {
    db.close()
  }
}

async function slack(method, token, body) {
  const response = await fetch(`https://slack.com/api/${method}`, {
    method: 'POST',
    headers: { Authorization: `Bearer ${token}`, 'Content-Type': 'application/json' },
    body: JSON.stringify(body),
    signal: AbortSignal.timeout(15_000),
  })
  if (!response.ok) throw new Error(`Slack ${method} returned HTTP ${response.status}`)
  const result = await response.json()
  if (!result.ok) throw new Error(`Slack ${method} refused the request`)
  return result
}

async function runSlack(db, config) {
  const { url } = await slack('apps.connections.open', config.appToken, {})
  const endpoint = new URL(url)
  if (endpoint.protocol !== 'wss:' || !endpoint.hostname.endsWith('.slack.com')) {
    throw new Error('Unexpected Slack WebSocket host')
  }
  const socket = new WebSocket(endpoint)
  await new Promise((closed) => {
    socket.addEventListener('close', closed, { once: true })
    socket.addEventListener('error', () => socket.close(), { once: true })
    socket.addEventListener('message', ({ data }) => {
      try {
        const envelope = JSON.parse(data)
        if (envelope.type === 'disconnect') socket.close()
        else if (typeof envelope.envelope_id === 'string') {
          const message = messageFromSlack(envelope, config)
          if (message) enqueue(db, message)
          socket.send(JSON.stringify({ envelope_id: envelope.envelope_id }))
        }
      } catch {
        console.error('Slack event could not be saved or acknowledged')
        socket.close()
      }
    })
  })
}

export async function dispatch(db, config) {
  const now = Date.now()
  db.prepare(`
    UPDATE turns SET state = 'ready', prompt = '', result =
      CASE state WHEN 'launching' THEN 'Programa could not start the terminal for this turn.'
        ELSE 'The worker was interrupted. Check the worktree before continuing.' END
      WHERE state IN ('launching', 'running') AND deadline <= ?
  `).run(now)
  const active = db.prepare("SELECT count(*) AS count FROM turns WHERE state IN ('launching', 'running')").get().count
  if (active >= 4 || !db.prepare("SELECT 1 FROM turns WHERE state = 'queued' LIMIT 1").get()) return
  await rpc(config, 'system.ping', {})
  const turns = reserveTurns(db, now, Math.max(0, 4 - active))
  await Promise.all(turns.map(async (turn) => {
    try {
      await launchTurn(db, config, turn)
    } catch (error) {
      if (error instanceof RPCError) {
        finishTurn(db, turn.id, 'launching', `Programa could not start this turn. ${error.message}.`)
      }
      console.error('Could not launch a Programa worker')
    }
  }))
}

export async function publish(db, config) {
  const turns = db.prepare(`
    SELECT turns.id, turns.result, turns.surface, jobs.channel, jobs.thread, jobs.workspace
    FROM turns JOIN jobs ON jobs.id = turns.job WHERE turns.state = 'ready' ORDER BY turns.rowid LIMIT 10
  `).all()
  for (const turn of turns) {
    let workspace = ''
    if (uuid.test(turn.workspace ?? '')) {
      workspace = `\n\nOn your Mac, open programa://workspace/${turn.workspace.toLowerCase()}`
      if (uuid.test(turn.surface ?? '')) workspace += ' and choose Open Review Panel from the command palette.'
    }
    await slack('chat.postMessage', config.botToken, {
      channel: turn.channel,
      thread_ts: turn.thread,
      text: turn.result + workspace,
      mrkdwn: false,
      unfurl_links: false,
      unfurl_media: false,
    })
    db.prepare("UPDATE turns SET state = 'sent', result = NULL WHERE id = ?").run(turn.id)
  }
}

function required(name) {
  const value = process.env[name]?.trim()
  if (!value) throw new Error(`Set ${name} before starting the bot`)
  return value
}

async function bot() {
  const config = {
    app: required('SLACK_APP_ID'),
    team: required('SLACK_TEAM_ID'),
    user: required('SLACK_USER_ID'),
    appToken: required('SLACK_APP_TOKEN'),
    botToken: required('SLACK_BOT_TOKEN'),
    repository: realpathSync(required('PROGRAMA_BOT_REPO')),
    claude: required('PROGRAMA_BOT_CLAUDE'),
    base: process.env.PROGRAMA_BOT_BASE ?? 'HEAD',
    socket: required('PROGRAMA_SOCKET_PATH'),
    directory: resolve(process.env.PROGRAMA_BOT_STATE ?? join(required('HOME'), 'Library/Application Support/programa/slack-bot')),
    password: process.env.PROGRAMA_SOCKET_PASSWORD?.trim()
      || readFileSync(join(required('HOME'), 'Library/Application Support/programa/socket-control-password'), 'utf8').trim(),
  }
  if (!slackID.test(config.app) || !slackID.test(config.team) || !slackID.test(config.user) || !isAbsolute(config.claude)
    || !isAbsolute(config.socket) || !config.password || !statSync(config.claude).isFile()) {
    throw new Error('Invalid bot configuration')
  }
  const botIdentity = await slack('auth.test', config.botToken, {})
  if (botIdentity.team_id !== config.team || !slackID.test(botIdentity.user_id ?? '')) {
    throw new Error('Slack bot token does not belong to the configured workspace')
  }
  const db = openState(config.directory)
  bindIdentity(db, [config.app, config.team, config.user, botIdentity.user_id, config.repository, config.base])
  claimBridge(db)
  const cycles = async (work, interval, name) => {
    let wait = interval
    for (;;) {
      try {
        await work(db, config)
        wait = interval
      } catch {
        console.error(`Programa Slack bot — ${name} failed, retrying`)
        wait = Math.min(wait * 2, 60_000)
      }
      await delay(wait)
    }
  }
  console.log('Programa Slack bot started')
  await Promise.all([
    cycles(runSlack, 2_000, 'Slack connection'),
    cycles(dispatch, 2_000, 'dispatch'),
    cycles(publish, 2_000, 'publish'),
  ])
}

if (process.argv[1] && resolve(process.argv[1]) === entry) {
  const [,, mode, directory, claude, id] = process.argv
  try {
    if (mode === 'worker' && directory && claude && eventID.test(id ?? '')) {
      await worker(directory, claude, id)
    } else if (mode === undefined) {
      await bot()
    } else {
      throw new Error('Usage: node programa-slack-bot.mjs')
    }
  } catch (error) {
    console.error(error.message)
    process.exitCode = 1
  }
}
