import type { On } from 'claude-code'

// /borrow-login and /return-login: `session borrow on|off` for this session,
// typed at the prompt, with no model turn. Like /autocompact-off and
// /autocompact-on, a command the plugin registers and answers itself prints its
// text and stops; run as `!session borrow on`, the move would cost a turn.
//
// Unlike that pair, neither is `immediate`: a move should land between turns,
// so a command typed during one waits for the turn to end instead of changing
// which login the turn's later requests spend from. A session stopped on a
// rate-limit error is not in a turn, and runs a command typed in it at once.
//
// The verb acts on the config directory it inherits: the child this module
// starts sees the session's own CLAUDE_CONFIG_DIR, the borrow link's path as
// the session was launched with it, so no environment or session id is passed.
// The work stays in the CLI (the locks around the move, the refusals, the
// text), run from the plugin's own folder: the copy this module shipped with.
// The timeout covers the verb's four lock waits of up to 15 seconds each.
export const register = (on: On) => {
  on('session.start', { isInteractive: true }, async ($, e, next) => {
    const started = await next(e)
    // Each caught by itself: a registration the engine refuses (a name another
    // plugin holds) must not cost the other command, nor make this hook throw.
    // The engine skips a hook that throws, and under the test engine the other
    // modules' session.start hooks then set nothing up.
    try {
      await $.command.register({
        name: 'borrow-login',
        description: 'Spend from the primary config folder\'s login in this session only, until /return-login or until it closes (no model turn)',
      })
    } catch (err) {
      $.ui.log(`session: /borrow-login could not be registered: ${String(err)}`)
    }
    try {
      await $.command.register({
        name: 'return-login',
        description: 'Bring this session back to its own login (no model turn)',
      })
    } catch (err) {
      $.ui.log(`session: /return-login could not be registered: ${String(err)}`)
    }
    return started
  })

  // The verb words its own refusals; a run that said nothing, or could not be
  // started, points at the status line, whose tag shows which login the session
  // spends from whether or not the move happened. Claude Code puts the plugin's
  // name and a colon before a command's text, and the verb's lines, worded for a
  // terminal, begin with the same word, so the start of the text drops it.
  on('command.run', { command: ['borrow-login', 'return-login'] }, async ($, e) => {
    const word = e.command === 'borrow-login' ? 'on' : 'off'
    const cli = `session borrow ${word}`
    const check = 'the status line\'s tag shows where this session spends from.'
    try {
      const { CLAUDE_PLUGIN_ROOT: root } = await $.process.hookEnv()
      const { exitCode, stdout, stderr } = await $.process.run(
        ['bash', `${root}/session`, 'borrow', word], { timeoutMs: 60_000 })
      const said = [stdout.trim(), stderr.trim()].filter(Boolean).join('\n').replace(/^session( borrow)?: /, '')
      return { text: said || `${cli} printed nothing (exit ${exitCode}): ${check}`, isTextDisplayOnly: true } as const
    } catch (err) {
      return { text: `${cli} could not run (${String(err)}): ${check}`, isTextDisplayOnly: true } as const
    }
  })
}
