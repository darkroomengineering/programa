const assert = require('node:assert/strict')
const { mkdtempSync, rmSync, mkdirSync, writeFileSync } = require('node:fs')
const { createServer } = require('node:net')
const { tmpdir } = require('node:os')
const { join } = require('node:path')
const { spawn } = require('node:child_process')
const { once } = require('node:events')
const test = require('node:test')

const modulePromise = import('./programa-slack-bot.mjs')
const owner = { team: 'T123', user: 'U123', app: 'A123' }
const workspace = '26384b23-e3c2-43af-ad32-750d21f1a43b'
const reference = '5db120e4-0c8d-4fec-8ff1-bead59099b42'
const surface = '300393f8-639c-4490-8f0a-2c0b65d221ce'

function envelope(id, ts, text, extra = {}) {
  return {
    type: 'events_api',
    payload: {
      type: 'event_callback', api_app_id: owner.app, team_id: owner.team, event_id: id,
      event: { type: 'message', user: owner.user, channel_type: 'im', channel: 'D123', ts, text, ...extra },
    },
  }
}

test('Slack ingress accepts genuine event IDs only for the authorized private DM', async () => {
  const { messageFromSlack } = await modulePromise
  const root = envelope('Ev0PV52K21', '123.001', 'Fix the settings bug')
  assert.deepEqual(messageFromSlack(root, owner), {
    id: 'Ev0PV52K21', channel: 'D123', thread: '123.001', root: true, text: 'Fix the settings bug',
  })
  assert.equal(messageFromSlack(root, { ...owner, app: 'A999' }), null)
  assert.equal(messageFromSlack(root, { ...owner, team: 'T999' }), null)
  assert.equal(messageFromSlack(root, { ...owner, user: 'U999' }), null)
  for (const extra of [{ channel: 'C999' }, { channel_type: 'mpim' }, { bot_id: 'B999' }, { subtype: 'message_changed' }]) {
    assert.equal(messageFromSlack(envelope('Ev0PV52K21', '123.001', 'Fix it', extra), owner), null)
  }
})

test('two Slack jobs use separate worktrees and a reply resumes its original Claude session after restart', async (t) => {
  const { bindIdentity, dispatch, enqueue, messageFromSlack, openState, publish } = await modulePromise
  const directory = mkdtempSync(join(tmpdir(), 'psb-'))
  t.after(() => rmSync(directory, { recursive: true, force: true }))
  const socket = join(directory, 'test.sock')
  const claude = join(directory, 'claude')
  writeFileSync(claude, `#!${process.execPath}
const fs = require('node:fs')
const args = process.argv.slice(2)
const mode = args.includes('--resume') ? '--resume' : '--session-id'
const session = args[args.indexOf(mode) + 1]
if (process.env.SLACK_BOT_TOKEN || !args.includes('--restricted')) process.exit(2)
const prompt = fs.readFileSync(0, 'utf8')
console.log(JSON.stringify({ type: 'result', is_error: false, session_id: session, result: [mode, session, prompt].join(' ') }))
`, { mode: 0o700 })
  const worktrees = new Map()
  const launches = []
  const server = createServer((client) => {
    let buffer = ''
    client.setEncoding('utf8')
    client.on('data', (chunk) => {
      buffer += chunk
      let newline
      while ((newline = buffer.indexOf('\n')) >= 0) {
        const { id, method, params } = JSON.parse(buffer.slice(0, newline))
        buffer = buffer.slice(newline + 1)
        let result
        let error
        switch (method) {
          case 'auth.login':
            if (params.password !== 'fixture') error = 'auth_failed'
            break
          case 'system.ping':
            result = { pong: true }
            break
          case 'worktree.create': {
            const path = join(directory, params.branch.split('/').at(-1))
            mkdirSync(path)
            worktrees.set(params.branch, path)
            result = { worktree: { path }, workspace_id: workspace, workspace_reference_id: reference }
            break
          }
          case 'worktree.open': {
            const path = worktrees.get(params.branch)
            if (path) result = { worktree: { path }, workspace_id: workspace, workspace_reference_id: reference }
            else error = 'worktree_not_found'
            break
          }
          case 'surface.create':
            launches.push(params)
            result = { surface_id: surface }
            break
          default:
            error = 'unexpected_method'
        }
        client.write(JSON.stringify({ id, ok: !error, result, error: { code: error } }) + '\n')
      }
    })
  })
  server.listen(socket)
  await once(server, 'listening')
  t.after(() => server.close())
  const posts = []
  t.mock.method(globalThis, 'fetch', async (url, options) => {
    assert.equal(url, 'https://slack.com/api/chat.postMessage')
    posts.push(JSON.parse(options.body))
    return Response.json({ ok: true })
  })
  const config = { directory, socket, claude, repository: directory, base: 'HEAD', password: 'fixture', botToken: 'fixture' }
  const main = messageFromSlack(envelope('EvFirst', '123.001', 'Please check "$(literal)"'), owner)
  const other = messageFromSlack(envelope('EvSecond', '123.002', 'Check a second job'), owner)
  const reply = messageFromSlack(envelope('EvReply', '123.003', 'Continue the first job', { thread_ts: '123.001' }), owner)
  let db = openState(directory)
  t.after(() => db.close())
  bindIdentity(db, owner)
  assert.equal(enqueue(db, { ...reply, thread: '123.000' }), false)
  assert.equal(enqueue(db, main), true)
  assert.equal(enqueue(db, main), false)
  assert.equal(enqueue(db, other), true)
  assert.equal(enqueue(db, reply), true)
  await dispatch(db, config)
  assert.equal(launches.length, 2)
  assert.equal(worktrees.size, 2)
  assert.notEqual(launches[0].cwd, launches[1].cwd)
  assert.ok(launches.every(({ initial_command }) => !initial_command.includes('literal')))
  await dispatch(db, config)
  assert.equal(launches.length, 2)
  async function runWorker({ cwd, initial_command }) {
    const child = spawn('/bin/sh', ['-c', initial_command], {
      cwd, stdio: 'ignore', env: { ...process.env, PROGRAMA_SURFACE_ID: surface, SLACK_BOT_TOKEN: 'fixture' },
    })
    assert.equal((await once(child, 'exit'))[0], 0)
  }
  await Promise.all(launches.map(runWorker))
  await publish(db, config)
  assert.equal(posts.length, 2)
  assert.equal(posts[0].thread_ts, '123.001')
  assert.equal(posts[1].thread_ts, '123.002')
  assert.match(posts[0].text, /--session-id .+ Please check "\$\(literal\)"/)
  assert.match(posts[0].text, new RegExp('programa://workspace/' + reference))
  assert.equal(posts[0].mrkdwn, false)

  db.close()
  db = openState(directory)
  assert.throws(() => bindIdentity(db, { ...owner, user: 'U999' }), /different Slack identity/)
  bindIdentity(db, owner)
  await dispatch(db, config)
  assert.equal(launches.length, 3)
  assert.equal(launches[2].cwd, launches[0].cwd)
  await runWorker(launches[2])
  await publish(db, config)
  assert.equal(posts.length, 3)
  assert.equal(posts[2].thread_ts, '123.001')
  assert.equal(posts[2].text.split(' ')[1], posts[0].text.split(' ')[1])
  assert.match(posts[2].text, /^--resume .+ Continue the first job/)
})
