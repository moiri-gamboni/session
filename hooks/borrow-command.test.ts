// Tests for borrow-command.ts: claude plugin test <clone>
import { expect, mock, test } from 'claude-code/testing'
import type { On } from 'claude-code'

const START = { cwd: '/w', surface: 'terminal', isInteractive: true } as const
const WHERE = 'the status line\'s tag shows where this session spends from.'

// What the verb printed when it moved a session and when it refused one, as
// captured from a run of it on scratch config folders.
const ON = 'session: this session now spends from the primary config folder\'s login (primary-cfg). Limits, /status, /login, /logout and session account act there, and the conversation is sent under that login\'s organisation. Its claude.ai connectors are left as they are (no reload). /return-login brings it back.'
const OFF = 'session: this session spends from its own login again (home-cfg).'
const NO_LINK = 'session borrow: this session was not started through a borrow link, so its login cannot move. Close it and resume it from a launcher that makes one (README, "Borrowing the primary folder\'s login"); a session started by an editor extension cannot borrow'

// The world beneath the module: the commands it registers (the names in `taken`
// refused), the plugin's folder as the engine names it, and every program it
// runs with what that program answers (`exit`, `stdout`, `stderr`), or cannot
// start (`broken`: the engine then reports the call as unanswered).
function world(on: On) {
  mock.clock(on)
  mock.env(on, { CLAUDE_CONFIG_DIR: '/link/cfg' })
  const w = {
    registered: [] as { name: string; description?: string; immediate?: true }[],
    runs: [] as { argv: readonly string[]; timeoutMs?: number }[],
    exit: 0,
    stdout: ON + '\n',
    stderr: '',
    broken: false,
    taken: [] as string[],
    logs: [] as string[],
  }
  on('fs.stat', () => ({ deny: 'ENOENT' }))
  on('session.start', ($, e) => ({ cwd: e.cwd }))
  on('ui.log', ($, e) => {
    w.logs.push(e.text)
    return { value: undefined }
  })
  // The plugin's other commands register here too; only this module's are kept.
  on('command.register', ($, e) => {
    if (w.taken.includes(e.name)) throw new Error('name taken')
    if (e.name.endsWith('-login')) {
      w.registered.push({ name: e.name, description: e.description, ...(e.immediate ? { immediate: e.immediate } : {}) })
    }
    return { value: { command: e.name } }
  })
  on('process.hookEnv', () => ({ value: { CLAUDE_PLUGIN_ROOT: '/plugin' } }))
  on('process.run', ($, e) => {
    w.runs.push({ argv: e.argv, timeoutMs: e.init?.timeoutMs })
    if (w.broken) throw new Error('ENOENT: bash')
    return { value: { exitCode: w.exit, stdout: w.stdout, stderr: w.stderr, isStdoutTruncated: false, isStderrTruncated: false } }
  })
  return w
}

// Claude Code puts the plugin's name and a colon before a command's text, and
// the verb's own lines, worded for a terminal, begin with the same word: shown
// as they are they read "session: session: this session ...". Only the start of
// the text loses it.
const shown = { on: ON.replace('session: ', ''), off: OFF.replace('session: ', ''), noLink: NO_LINK.replace('session borrow: ', '') }

// A command as the person types it at the prompt.
const typed = (command: string) =>
  ({ command, args: '', origin: { kind: 'composer' as const }, presentation: { isFullscreen: false, columns: 80 } })

// A move has to land between two requests, so a command typed mid-turn waits
// for the turn to end: `immediate` would run it at once, mid-stream.
test('both commands are registered, and neither runs at once in a turn under way', async ($, on) => {
  const w = world(on)
  await $.session.start(START)
  expect(w.registered).toEqual([
    { name: 'borrow-login', description: 'Spend from the primary config folder\'s login in this session only, until /return-login or until it closes (no model turn)' },
    { name: 'return-login', description: 'Bring this session back to its own login (no model turn)' },
  ])
})

test('/borrow-login runs the verb for the environment the session has and shows what it printed to the person alone', async ($, on) => {
  const w = world(on)
  await $.session.start(START)
  const ran = await $.command.run(typed('borrow-login'))
  expect(w.runs).toEqual([{ argv: ['bash', '/plugin/session', 'borrow', 'on'], timeoutMs: 60_000 }])
  expect(ran.text).toBe(shown.on)
  expect(ran.isTextDisplayOnly).toBe(true)
  expect(ran.context).toBeUndefined()
})

test('/return-login runs it with off', async ($, on) => {
  const w = world(on)
  w.stdout = OFF + '\n'
  await $.session.start(START)
  const ran = await $.command.run(typed('return-login'))
  expect(w.runs).toEqual([{ argv: ['bash', '/plugin/session', 'borrow', 'off'], timeoutMs: 60_000 }])
  expect(ran.text).toBe(shown.off)
})

test('a refusal shows the verb\'s words and nothing added', async ($, on) => {
  const w = world(on)
  Object.assign(w, { exit: 1, stdout: '', stderr: NO_LINK + '\n' })
  await $.session.start(START)
  const ran = await $.command.run(typed('borrow-login'))
  expect(ran.text).toBe(shown.noLink)
  expect(ran.isTextDisplayOnly).toBe(true)
})

test('what the verb wrote to both streams is shown, standard output first', async ($, on) => {
  const w = world(on)
  w.stderr = 'session borrow: warning: something\n'
  await $.session.start(START)
  const ran = await $.command.run(typed('borrow-login'))
  expect(ran.text).toBe(`${shown.on}\nsession borrow: warning: something`)
})

test('a run that prints nothing says where to look', async ($, on) => {
  const w = world(on)
  Object.assign(w, { exit: 1, stdout: '' })
  await $.session.start(START)
  const ran = await $.command.run(typed('borrow-login'))
  expect(ran.text).toBe(`session borrow on printed nothing (exit 1): ${WHERE}`)
  expect(ran.isTextDisplayOnly).toBe(true)
})

test('a verb that cannot start or is cut short is reported, not thrown', async ($, on) => {
  const w = world(on)
  w.broken = true
  await $.session.start(START)
  const ran = await $.command.run(typed('return-login'))
  expect(ran.text).toMatch(/^session borrow off could not run \(.+\): the status line's tag shows where this session spends from\.$/)
  expect(ran.isTextDisplayOnly).toBe(true)
})

test('a registration the engine refuses is logged, and the session starts', async ($, on) => {
  const w = world(on)
  w.taken = ['borrow-login', 'return-login']
  await $.session.start(START)
  expect(w.registered).toEqual([])
  expect(w.logs).toHaveLength(2)
  expect(w.logs[0]).toContain('/borrow-login could not be registered')
  expect(w.logs[1]).toContain('/return-login could not be registered')
})

test('one name refused leaves the other command registered, and the log names only the refused one', async ($, on) => {
  const w = world(on)
  w.taken = ['borrow-login']
  await $.session.start(START)
  expect(w.registered.map((r) => r.name)).toEqual(['return-login'])
  expect(w.logs).toHaveLength(1)
  expect(w.logs[0]).toContain('/borrow-login could not be registered')
})
