// Tests for autocompact-command.ts: claude plugin test <clone>
import { expect, mock, test } from 'claude-code/testing'
import type { On } from 'claude-code'

const SID = 'a0000000-0000-0000-0000-000000000001'
const START = { cwd: '/w', surface: 'terminal', isInteractive: true } as const
const SAID = 'automatic compaction is off for this session only.\n'

// The world beneath the module: the commands it registers (the names in `taken`
// refused), the plugin's folder as the engine names it, the session's id (not
// given when `idThrows`), and every program it runs with what that program
// answers (`exit`, `stdout`, `stderr`), or cannot start (`broken`).
function world(on: On) {
  mock.clock(on)
  mock.env(on, { CLAUDE_CONFIG_DIR: '/cfg' })
  const w = {
    registered: [] as { name: string; immediate?: true }[],
    runs: [] as (readonly string[])[],
    exit: 0,
    stdout: SAID,
    stderr: '',
    broken: false,
    taken: [] as string[],
    idThrows: false,
    logs: [] as string[],
  }
  on('fs.stat', () => ({ deny: 'ENOENT' }))
  on('session.start', ($, e) => ({ cwd: e.cwd }))
  on('session.id', () => {
    if (w.idThrows) throw new Error('no id')
    return { value: SID }
  })
  on('ui.log', ($, e) => {
    w.logs.push(e.text)
    return { value: undefined }
  })
  // The plugin's other commands register here too; only this module's are kept.
  on('command.register', ($, e) => {
    if (w.taken.includes(e.name)) throw new Error('name taken')
    if (e.name.startsWith('autocompact-')) {
      w.registered.push({ name: e.name, ...(e.immediate ? { immediate: e.immediate } : {}) })
    }
    return { value: { command: e.name } }
  })
  on('process.hookEnv', () => ({ value: { CLAUDE_PLUGIN_ROOT: '/plugin' } }))
  on('process.run', ($, e) => {
    w.runs.push(e.argv)
    if (w.broken) throw new Error('ENOENT: bash')
    return { value: { exitCode: w.exit, stdout: w.stdout, stderr: w.stderr, isStdoutTruncated: false, isStderrTruncated: false } }
  })
  return w
}

// A command as the person types it at the prompt.
const typed = (command: string) =>
  ({ command, args: '', origin: { kind: 'composer' as const }, presentation: { isFullscreen: false, columns: 80 } })

test('both commands are registered to run at once, a turn under way or not', async ($, on) => {
  const w = world(on)
  await $.session.start(START)
  expect(w.registered).toEqual([
    { name: 'autocompact-off', immediate: true },
    { name: 'autocompact-on', immediate: true },
  ])
})

test('/autocompact-off runs the plugin\'s own CLI for this session and shows what it printed to the person alone', async ($, on) => {
  const w = world(on)
  await $.session.start(START)
  const ran = await $.command.run(typed('autocompact-off'))
  expect(w.runs).toEqual([['bash', '/plugin/session', 'autocompact', 'off', '--sid', SID]])
  expect(ran.text).toBe(SAID.trim())
  expect(ran.isTextDisplayOnly).toBe(true)
  expect(ran.context).toBeUndefined()
})

test('/autocompact-on runs it with on', async ($, on) => {
  const w = world(on)
  await $.session.start(START)
  await $.command.run(typed('autocompact-on'))
  expect(w.runs).toEqual([['bash', '/plugin/session', 'autocompact', 'on', '--sid', SID]])
})

test('a warning the CLI wrote to standard error is shown under its answer', async ($, on) => {
  const w = world(on)
  w.stderr = 'session autocompact: warning: no PreCompact hook\n'
  await $.session.start(START)
  const ran = await $.command.run(typed('autocompact-off'))
  expect(ran.text).toBe(`${SAID.trim()}\nsession autocompact: warning: no PreCompact hook`)
})

test('a CLI that fails says what it printed and that it failed', async ($, on) => {
  const w = world(on)
  Object.assign(w, { exit: 1, stdout: '', stderr: 'session autocompact: cannot write /cfg/.session-compact-off/x\n' })
  await $.session.start(START)
  const ran = await $.command.run(typed('autocompact-off'))
  expect(ran.text).toBe('session autocompact: cannot write /cfg/.session-compact-off/x\nsession autocompact off exited 1: `session autocompact` says whether it is off.')
})

test('a CLI that fails without a word still says that it failed', async ($, on) => {
  const w = world(on)
  Object.assign(w, { exit: 1, stdout: '' })
  await $.session.start(START)
  const ran = await $.command.run(typed('autocompact-off'))
  expect(ran.text).toBe('session autocompact off exited 1: `session autocompact` says whether it is off.')
})

test('a CLI that exits 0 without a word is not reported as having switched', async ($, on) => {
  const w = world(on)
  w.stdout = ''
  await $.session.start(START)
  const ran = await $.command.run(typed('autocompact-on'))
  expect(ran.text).toBe('session autocompact on printed nothing: `session autocompact` says whether it is off.')
})

test('a CLI that cannot start is reported, not thrown', async ($, on) => {
  const w = world(on)
  w.broken = true
  await $.session.start(START)
  const ran = await $.command.run(typed('autocompact-on'))
  expect(ran.text).toMatch(/^session autocompact on could not run \(.+\): `session autocompact` says whether it is off\.$/)
  expect(ran.isTextDisplayOnly).toBe(true)
})

test('a session whose id the engine cannot give runs nothing and says so', async ($, on) => {
  const w = world(on)
  w.idThrows = true
  await $.session.start(START)
  const ran = await $.command.run(typed('autocompact-off'))
  expect(w.runs).toEqual([])
  expect(ran.text).toMatch(/^session autocompact off could not run \(.+\): `session autocompact` says whether it is off\.$/)
})

test('a registration the engine refuses is logged, and the session starts', async ($, on) => {
  const w = world(on)
  w.taken = ['autocompact-off', 'autocompact-on']
  await $.session.start(START)
  expect(w.registered).toEqual([])
  expect(w.logs).toHaveLength(2)
  expect(w.logs[0]).toContain('/autocompact-off could not be registered')
  expect(w.logs[1]).toContain('/autocompact-on could not be registered')
})

test('one name refused leaves the other command registered, and the log names only the refused one', async ($, on) => {
  const w = world(on)
  w.taken = ['autocompact-off']
  await $.session.start(START)
  expect(w.registered).toEqual([{ name: 'autocompact-on', immediate: true }])
  expect(w.logs).toHaveLength(1)
  expect(w.logs[0]).toContain('/autocompact-off could not be registered')
})
