import type { On } from 'claude-code'

// /autocompact-off and /autocompact-on: `session autocompact off|on` for this
// session, typed at the prompt, with no model turn.
//
// Run from the prompt as `!session autocompact off`, the switch costs a turn:
// Claude Code sends a `!` command's output to the model, which answers it. A
// command a plugin registers and answers itself prints its text and stops, and
// `isTextDisplayOnly` is documented to keep that text out of later requests as
// well. Both commands are `immediate`, so one typed while a turn is streaming
// switches at once, ahead of a compaction that turn's next request could start.
//
// The work stays in the CLI (the marker, its row in the turn log, its
// warnings), run from the plugin's own folder: the copy this module shipped
// with, whether or not a `session` is on PATH. The built-in /autocompact sets
// how full the context gets before automatic compaction, a setting and not a
// switch for one session, so these two take other names.
export const register = (on: On) => {
  on('session.start', { isInteractive: true }, async ($, e, next) => {
    const started = await next(e)
    // Caught: a registration the engine refuses (a name another plugin holds)
    // must not make this hook throw. The engine skips a hook that throws, and
    // under the test engine the other modules' session.start hooks then set
    // nothing up. The refusal is logged instead.
    try {
      await $.command.register({
        name: 'autocompact-off',
        description: 'Switch automatic compaction off for this session only (no model turn)',
        immediate: true,
      })
      await $.command.register({
        name: 'autocompact-on',
        description: 'Switch this session\'s automatic compaction back on (no model turn)',
        immediate: true,
      })
    } catch (err) {
      $.ui.log(`session: /autocompact-off and /autocompact-on could not be registered: ${String(err)}`)
    }
    return started
  })

  on('command.run', { command: ['autocompact-off', 'autocompact-on'] }, async ($, e) => {
    const word = e.command === 'autocompact-on' ? 'on' : 'off'
    const cli = `session autocompact ${word}`
    try {
      const { CLAUDE_PLUGIN_ROOT: root } = await $.process.hookEnv()
      const { exitCode, stdout, stderr } = await $.process.run(
        ['bash', `${root}/session`, 'autocompact', word, '--sid', await $.session.id()])
      const said = `${stdout.trim()}\n${stderr.trim()}`.trim()
      return {
        text: said || `${cli} exited ${exitCode} and printed nothing: automatic compaction is as it was.`,
        isTextDisplayOnly: true,
      } as const
    } catch (err) {
      return { text: `${cli} could not run (${String(err)}): automatic compaction is as it was.`, isTextDisplayOnly: true } as const
    }
  })
}
