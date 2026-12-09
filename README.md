# session

`session` tells a Claude Code session, or you, which session it is, how much of the subscription's shared 5-hour and weekly rate limits it has used and when they reset, and how much time went into it. It also paces multi-agent jobs against those limits, switches between several subscription logins in place (by hand, or by itself when a cap hits), wakes a session that a usage cap paused, and reopens every session after a reboot. It is one bash script plus a Claude Code statusline that feeds it, wired into your Claude Code configuration from a git clone by `install.sh`.

```
$ session
── session overview ───────────────────────────────
  id       a1000000-0000-0000-0000-000000000000
  name     Link session ID to usage tracking tool
  account  you@example.com
  5-hour   █░░░░░░░░░  13%   resets to 0% in 1h33m    (pace cap 69%)
  weekly   █████░░░░░  54%   resets to 0% in 5d17h    (pace cap 18%)
  context  ███░░░░░░░  31%   310k of 1M tokens (this session)
  share    ≈3.1% of 5h · ≈1.0% of wk   ($13.30 this 5h window; `session usage --all`)
──────────────────────────────────────────────────
  Fable 5 · cache 2s old
```

Time is measured per turn from Claude Code's hooks, so the idle gaps between turns never count and headless `claude -p` runs are counted like any other. `session time --json` is a stable contract a task logger can book time against ([below](#time---json--the-contract-a-task-logger-reads)), and `session doctor` checks that an install really produces it.

`session --help` is the flag reference and every verb takes `-h`. This file covers installing, what each figure means and how it is made, what is stored on disk, and what is true only on Linux.

## Install

**Requirements:** bash and `jq` 1.6 or later (the installer refuses without `jq`; on 1.5 every login reads as `unknown`); `tmux` too if you want attended time and the reboot/resume features.

**1. Clone the repository** somewhere under your own home; the clone's path is what every hook entry will carry.

```
git clone <this repository> ~/code/session
```

**2. Run the installer from the clone**, with the flags that describe this machine (`install.sh --help` lists them all):

```
~/code/session/install.sh --bindir ~/bin --data-dir ~/.local/share/session
```

Pass `--bindir DIR` when `~/.local/bin` is not on your `PATH` (the installer prints the `export PATH` line when the directory it linked into is not). Pass `--data-dir DIR` when the usage store should live somewhere other than `<config dir>/session-usage`; on a machine that already has a store from an earlier install, point it there and nothing moves. Add `--primary-cfg PATH` when this machine's usual `CLAUDE_CONFIG_DIR` is not `~/.claude`, or every render will be tagged as a secondary login. `--main-guard`, `--attend-grace` and `--attend-tail` are rarely needed; the [Configuration](#configuration) table says what each moves. These flags are recorded in `<config dir>/session.conf`, so a later re-run without them keeps the values.

**3. Install the plugin.** The clone carries the code and the hook entries; the plugin carries the `/session:session` skill that tells a session when to run it, and the hooks module that makes running sessions follow a login switch ([Running sessions after a switch](#running-sessions-after-a-switch)), compacts the large ones ahead of it ([Compacting ahead of a switch](#compacting-ahead-of-a-switch)), keeps Claude Code's usage-limit menu from holding a wake-up ([Auto-resume](#auto-resume---rewake-waiter)) and adds the `/autocompact-off` and `/autocompact-on` commands ([Switching automatic compaction off for one session](#switching-automatic-compaction-off-for-one-session)) and the `/borrow-login` and `/return-login` commands ([Borrowing the primary folder's login](#borrowing-the-primary-folders-login)). Neither step implies the other.

```
claude plugin marketplace add <this repository>
claude plugin install session@session --scope user
```

**4. Restart Claude Code**, then send two prompts. Hooks and the `statusLine` load at session start, and a session's first render records nothing ([why](#verifying-an-install)). `session doctor` then reads `ok` or `pending` on every line; a `FAIL` names what is wired wrong.

Until the first turn has been logged, `session time --json` exits 1 with `session: no turn log yet at <path> (the per-turn hooks append it)`. A task logger should read that as "measurement was never on offer here", not as zero.

**Replacing an older copy of this CLI** on the same machine: point `--data-dir` at its existing store, remove its hook entries from `settings.json` yourself in the same edit (the installer leaves another copy's live entries alone, and two sets of hooks write two rows per turn into one store), and delete its files only once no running session still calls them.

### What the installer changes

The installer refuses to run from a Claude Code plugin cache (`plugins/cache/`) or from a directory you do not own. `settings.json` keeps the path it is given, and a plugin-cache path is replaced on every `claude plugin update`, which would leave every hook pointing at a directory that no longer exists; a plugin cannot set `statusLine` either. That is why the code the hooks and the status line run comes from a clone. The plugin carries the skill and that hooks module, and, because the repository is the plugin, its own copy of the CLI, which `/autocompact-off`, `/autocompact-on`, `/borrow-login` and `/return-login` run: that copy changes with `claude plugin update`, the clone with `git pull`.

```
install.sh [--bindir DIR] [--name NAME] [--force-link] [--dry-run] [--no-rewake]
           [--data-dir DIR] [--main-guard PATH] [--attend-grace SECONDS]
           [--attend-tail SECONDS] [--primary-cfg PATH]
```

Every step prints `ok`, `skip` or `REFUSE <fact> <remedy>`. **A refusal never stops a later step** — a symlink name someone else already holds must not cost you the hook entries — and the exit status is 1 if any step refused. The `session doctor` run at the end is information: its status is deliberately not the installer's, so a fresh install that is correctly `pending` on five checks still exits 0.

What it writes into `$CLAUDE_CONFIG_DIR/settings.json`, all as absolute paths into the clone: ten lifecycle hook entries (`UserPromptSubmit --hook`, `Stop --turn-end`, `StopFailure --turn-fail`, `SessionEnd --session-end`, `SubagentStart --subagent-start`, `SubagentStop --subagent-end`, `PostCompact --compact-mark`, `PreCompact --compact-gate`, `PostToolBatch --post-tool-batch`, and `Notification --perm-mark` under `matcher: "permission_prompt"`), each `bash <clone>/session --<mode> || true` with `timeout: 2`; the auto-resume entry (`StopFailure --rewake-waiter`); and the `statusLine`. Beside the settings file it creates the data root, links the CLI onto `PATH`, and — when any of the five conf-recorded flags is passed — writes `session.conf`. Only two top-level settings keys are ever added: `hooks` and `statusLine`.

**`|| true` on the lifecycle entries is load-bearing and its absence on the rewake entry is too.** A hook command is run through `/bin/sh` (dash on Debian and Ubuntu), so the shell metacharacters are interpreted and `|| true` is POSIX. The rewake entry must not carry it, because **exit 2 is the wake signal**: swallowing it leaves a waiter that sleeps out its whole wait and then wakes nobody.

**`UserPromptSubmit --hook` reads no usage data.** It appends the turn's start row, removes the session's compaction-hold marker, removes an authentication waiter's pidfile ([below](#auto-resume---rewake-waiter)), and, once per session, promotes the auto-title to the presence-registry name that `ListAgents` shows and `SendMessage` addresses, by printing `{"suppressOutput":true,"hookSpecificOutput":{"hookEventName":"UserPromptSubmit","sessionTitle":"…"}}`. A name set by `claude --name` or `/rename` is never overwritten. Otherwise it prints nothing, and it exits 0 whatever the configuration.

**A re-run is a byte-identical no-op**. It identifies its own entries by the clone path inside the command rather than by a naming pattern, so an install from any directory layout replaces rather than duplicates. It removes a `UserPromptSubmit --rewake-waiter` entry of this install, which does nothing (the waiter arms on `StopFailure` alone). It additionally drops entries of this CLI's shape whose script no longer exists — a clone that was moved or deleted otherwise leaves hooks that fail on every turn — and leaves another clone's live entries alone.

**Refusals to expect**: a `statusLine` that is not ours is refused, not replaced, with the exact object to merge by hand printed beneath it; a symlink name already taken is refused unless you pass `--force-link` or `--name`; an unparsable `settings.json` refuses every settings step and is left untouched; an absent one is created as `{}`; and a `settings.json` that changed between the installer's read and its write is refused with the remedy to close Claude Code (which rewrites the file at runtime) and re-run. A `settings.json` that is a symlink — a dotfiles repo, say — is followed: the edit and its backup land at the target, and the link survives.

**`--dry-run` writes nothing at all** (no data root, symlink, `session.conf` or settings file): it prints the `jq -S` diff of the merge, against a virtual `{}` when there is no `settings.json`, and stops before the focus-tracking lines and `doctor`.

**Running Claude Code sessions are unaffected until they restart**, because hook configuration and the `statusLine` are read at session start.

On a shared machine, prefer a clone under your own home. The `statusLine` command is a path this configuration will run on every render; a clone in a world-writable location is a path another user could recreate.

### What each install state delivers

| State | What you get |
|---|---|
| Hook entries only (`statusLine` refused or declined) | `session time` and everything hook-fed: turn counts, active time, waits, subagent spans. No rate-limit figures at all — the 5h/weekly data exists only as statusline stdin, so `session`, `session usage`, `--guard` and `--wait` have no cache to read and exit 1. |
| Hook entries + `statusLine` | The overview, `usage`, `--guard`, `--wait`, `--compact`, `account`. `attended_s` falls back to active time and says so (`attended_basis: active`). |
| The above + the tmux/cron focus lines | Attended time as your one timeline of interactions across every tab and device, bridged at `SESSION_ATTEND_GRACE`; `watched` (active ∩ attended); `attended_basis: focus`. |
| The above + the rewake entry (default) | A session paused by a usage cap wakes itself when the window resets or the login switches; one stopped by an authentication failure, when the login switches or, for a rejected credential, answers again or gets a new token. With two or more vaulted logins, a cap or authentication death also reaches a decision about moving the box to one of them before the waiter sleeps. |

Nothing above is required by anything below it, and `session doctor` names which of them this machine currently has.

## Verifying an install

The full sequence, against scratch directories so nothing touches a real configuration:

```
export CLAUDE_CONFIG_DIR=$(mktemp -d)/claude; mkdir -p "$CLAUDE_CONFIG_DIR"
BINDIR=$(mktemp -d); PATH="$BINDIR:$PATH"

<clone>/install.sh --bindir "$BINDIR"
claude            # /login, then two prompts, then exit
session doctor    # every check ok or pending, nothing FAIL
session ; session usage
```

Everything here has been run except the interactive `claude` line, which needs a login. Without it `doctor` reads `pending` on the cache, the turn log, `time --json` and the switcher — the correct answer for a configuration nothing has run against yet, and the reason the next paragraph matters.

**Two prompts, not one.** A session's first render cannot tell whose rate-limit window it is looking at (a fresh session's first payload can still carry another login's), so it writes no cache; the second render does. After a single prompt `session` correctly reports no cache.

Then `uninstall.sh --bindir "$BINDIR"`, which should leave the scratch `settings.json` as `{}`.

## Commands

| Command | What it answers |
|---|---|
| `session` | the overview above: id, title, the 5-hour and weekly used % with reset countdowns, context fill (the tokens this session's last request carried over its model's whole window, from `sessions/<sid>.ctx`; `--json` gives it as `context_pct`, `null` outside a session or before a request has been measured since it started or last compacted), this session's share |
| `session whoami [--id\|--name\|--json]` | this session's id and title, correct across concurrent tmux panes |
| `session name <id-prefix>` · `session id <title-substring>` | another session's title from its id, or its id from its title |
| `session peers [--json]` | live sessions with the address `ListAgents` shows and `SendMessage` takes, and the git branch each one's working directory has checked out: which session owns a branch |
| `session usage [--all]` | counted `$` burn and estimated share of each window, for this session or every one ([how](#reading-the-figures)) |
| `session time [--all] [--yesterday \| --date D] [--json]` | turns, active, attended and watched time ([`--json`](#time---json--the-contract-a-task-logger-reads)) |
| `session --guard` · `session --wait guard` | pacing gate for multi-agent jobs: exit 0 go, 3 pause; the wait blocks until the guard would pass |
| `session account` · `session account use <row>` | saved logins with their headroom; switch the live login ([Accounts](#accounts), [automatic switching](#automatic-switching)) |
| `session autocompact [off\|on] [--sid ID]` | switch automatic compaction off for this session only, or back on; with no word, say which. At the prompt, the plugin's `/autocompact-off` and `/autocompact-on` do the same with no model turn ([how](#switching-automatic-compaction-off-for-one-session)) |
| `session borrow on\|off` | move this session alone onto the primary config folder's login, or back. At the prompt, the plugin's `/borrow-login` and `/return-login` do the same with no model turn ([how](#borrowing-the-primary-folders-login)) |
| `session reboot` · `session resume` | snapshot every live session and reboot; reopen them ([Reboot and resume](#reboot-and-resume)) |
| `session doctor` | check this install ([below](#session-doctor)) |

**active** is the sum of turn spans, tool time included and the gaps between turns left out. **attended** is the time you spent on the session: from each of your interactions (a keypress or scroll in any tab or page, or a tab gaining focus) to your next one on any client when that comes within `SESSION_ATTEND_GRACE` seconds (600 by default), else `SESSION_ATTEND_TAIL` seconds after it (by default the bridge's value) ([Focus tracking](#focus-tracking)). **watched** is their overlap.

## `session doctor`

Twelve checks, each asking whether the thing works *on this machine* and printing the fact it decided on. Four further lines appear only when they have something to report: `session.conf` when that file is broken or ignored, `hold` when `SESSION_COMPACT_HOLD` holds neither `attended` nor `off` (FAIL: the hooks read anything else as `attended`), `credentials` when the live access token is empty, and `vault` when a vaulted entry holds the access token that is currently installed while filed under another login's name. Three states, because "not yet" and "wired wrong" have different remedies: **ok**, **pending** (nothing has produced it yet — usually "interact once"), **FAIL** (wired wrong, and the line says what). Only a FAIL exits 1.

1. **data root** — exists, writable, mode exactly 700, and the resolved path with where it can have come from: `from SESSION_DATA_DIR`, adding `which <conf> also sets` when the conf names it too (once the conf is sourced the two are indistinguishable), or the default.
2. **on PATH** — what `session` on `PATH` actually resolves to, FAIL when it is not this file. Two copies of this CLI on one machine is the failure mode the whole check exists for.
3. **settings** — `settings.json` parses, probed once before every check that reads it: FAIL when jq rejects it (everything downstream reads it as empty) or when it exists but cannot be read. Beside it, `session.conf` gets its own FAIL line when it is unreadable, skipped by the lib because this user does not own it or its mode is loose (the mode is printed either way), or not valid shell.
4. **cache** — present, parses, carries `rate_limits`, its age, and the Claude Code version it recorded. FAIL when it is over 120 s old inside a live session (the statusline is not rendering), and FAIL when it is absent while the root carries turn rows **and an effective statusLine of ours is configured for this directory** — hooks-only installs are a supported state and read `pending` here, with the note that the limit tiers stay unavailable.
5. **turn log** — FAIL on turn ends with no starts, the shape of a missing `UserPromptSubmit --hook` entry. A newest start days old is `ok`, with its age printed.
6. **time --json** — runs it and checks the contract a task logger reads, rather than reading the code that writes it.
7. **statusLine** — the **effective** one for the current directory, merging `$PWD/.claude/settings.local.json`, `$PWD/.claude/settings.json` and the config dir's `settings.json`, first hit wins. A project settings file in the directory a session runs from silently outranks yours (this also scopes check 4). Ownership is decided on the command's **last word**, resolved through symlinks, so a hand-written `statusLine` must keep the script path last, as the installer's `bash <abs>/statusline.sh` does.
8. **session id** — `whoami --id` is a UUID and equals `CLAUDE_CODE_SESSION_ID`.
9. **auto-resume** — the `--rewake-waiter` entry on `StopFailure`. `ok` when every such entry carries `asyncRewake: true`, FAIL when one does not (it runs synchronously and holds the session) or when `settings.json` exists but cannot be read, `pending` when there is none. A `UserPromptSubmit` entry counts for nothing.
10. **platform** — `perl`, `jq`, `tmux`, `inotifywait`, `flock(1)`, `/proc`, each present or absent with its fallback named. `perl` and `jq` missing is a FAIL; the rest are information. On Darwin it adds a `pending` line for `session account`.
11. **switcher** — whether a cap death here, or the status line seeing a window nearly spent, can move the box onto another vaulted login by itself. `ok` names the mode, the notify target, the vault's size beside how many of its entries carry an access token at all (a token that has since lapsed still counts — the probe is what calls it `lapsed`), the newest audit row with its event, and the newest cap death: a switcher that is triggered and records nothing reads as a gap between those last two; it ends with whether the compaction ahead of a switch is `on` or `off`. FAIL when `SESSION_AUTO_SWITCH` or `SESSION_PRE_SWITCH_COMPACT` holds neither `on` nor `off`, when `SESSION_SWITCH_NOTIFY` names something that is not executable, or when no `--rewake-waiter` entry on **StopFailure** carries `asyncRewake: true` — the event a dying turn reaches, so without it the switcher has no way to meet a cap or authentication death (only the status line's trigger remains). `install.sh --no-rewake` arms no entry: that install reads `pending` on check 9 and, once it has two vaulted logins, **FAIL** here, because the feature is on and nothing can carry a cap death to it. Recording `SESSION_AUTO_SWITCH=off` is what makes the two lines agree. `pending` for: off; no credentials file (a fresh install, or the macOS Keychain shape); fewer than two vaulted logins; no `curl` (decisions still run, on frozen figures). A second line follows when a decision left something to report: a `weekly_scoped` count above one, a usage response no window could be read from, or the decision lock not free.
12. **compaction** — whether a session closed holding a large context is compacted in the background ([below](#compacting-a-closed-session)), independent of the switcher. `ok` names the newest row of `close-compact-log.tsv` with its age, or says nothing has been logged. FAIL when `SESSION_CLOSE_COMPACT` holds neither `on` nor `off`. `pending` for: off; no `--session-end` entry on `SessionEnd` in `settings.json` (nothing starts it, and the installer writes it); no `claude` on `PATH` here (the run needs it on the `PATH` Claude Code's hooks have, which this shell may not share).

A fresh install reads:

```
-- session doctor -------------------------------------------------
  code     <clone>
  ok       data root   <root> (mode 700, the default under the config dir)
  ok       on PATH     <bindir>/session
  ok       settings    <config dir>/settings.json parses
  pending  cache       no <root>/last-status.<login>.json yet — nothing has run against this root; interact once
  pending  turn log    no rows at <root>/turn-log.tsv yet — the lifecycle hooks append it
  pending  time --json no figures yet — nothing has written a turn log to report on
  ok       statusLine  <config dir>/settings.json
  ok       session id  a1000000-0000-0000-0000-000000000000
  ok       auto-resume 1 StopFailure entr(y/ies), asyncRewake armed
  ok       platform    perl present · jq present · tmux present · inotifywait present · flock(1) · /proc
  pending  switcher    no <config dir>/.credentials.json — nothing has logged in here yet, or this Claude Code keeps credentials in the macOS Keychain, which this build cannot swap
  ok       compaction  on · nothing logged yet · <root>/close-compact-log.tsv
-------------------------------------------------------------------
  nothing is wired wrong.
```

## Configuration

Everything is one environment variable with a default, declared once: the `SESSION_*` names in `lib/common.sh`, which every entry point sources, and the unprefixed knobs — the `FIVE_GUARD`/`WEEK_GUARD`/`FIVE_WINDOW`/`WEEK_WINDOW` pace-guard specs — in `session`, their only consumer. A malformed guard spec exits 2 from the commands that read it (`--guard`, `--wait guard`, the overview and `--json`) and stops nothing else.

| Variable | Default | What it moves |
|---|---|---|
| `SESSION_DATA_DIR` | `<config dir>/session-usage` | the data root, and with it every log, cache, snapshot and archive |
| `SESSION_ACCOUNTS_DIR` | `<config dir>/accounts` | the credential vault |
| `SESSION_RESUME_QUEUE` | `<root>/resume-queue.tsv` | the reboot snapshot |
| `SESSION_ATTEND_GRACE` | `600` | the bridge: seconds of silence between two interactions, on any tab or device, still counted as one working stretch; also how recent a tmux client's input must be for [the compaction hold](#the-compaction-hold) to count the session as attended |
| `SESSION_ATTEND_TAIL` | the bridge's value | seconds of attention credited after the last interaction of a stretch, never past the next interaction or the focus-out of the tab it was made in |
| `SESSION_TMUX_MAIN_GUARD` | unset | a script `session resume` runs before it opens windows |
| `SESSION_AUTO_SWITCH` | `on` | whether a cap or authentication death, or the live login nearly spending a window, may move the box to another vaulted login by itself. `on` or `off` and nothing else: any other value is refused rather than guessed at, and every decision refuses until it is corrected |
| `SESSION_PRE_SWITCH_COMPACT` | `on` | whether the live login nearing the end of a window, with another login to move to or to sign in to again, has the plugin compact its large sessions first ([Compacting ahead of a switch](#compacting-ahead-of-a-switch)). `on` or `off` and nothing else, validated like `SESSION_AUTO_SWITCH`; with `off` no marker is ever written, and it does nothing while `SESSION_AUTO_SWITCH` is `off` |
| `SESSION_CLOSE_COMPACT` | `on` | whether a session closed holding a large context is compacted in the background ([Compacting a closed session](#compacting-a-closed-session)). `on` or `off`, read when a session closes and again when the compaction is due, so `off` reaches waiters already asleep; any other value is `off` to the hook and a FAIL in `session doctor`. It does not depend on `SESSION_AUTO_SWITCH` |
| `SESSION_COMPACT_HOLD` | `attended` | whether [the compaction hold](#the-compaction-hold) holds an automatic compaction of an attended session. `attended` holds it; `off` never does, which leaves the `PreCompact` and `PostToolBatch` entries wired for the sessions that [switched automatic compaction off](#switching-automatic-compaction-off-for-one-session) alone. A session's own switch works under both values; any other value is read as `attended` by the hooks and is a FAIL in `session doctor` |
| `SESSION_SWITCH_NOTIFY` | unset | an executable run with one argument — the message — when the box switches login by itself, once per outage when a save refuses a blank live credential, and ahead of a saved login's sign-in end when `account expiry --notify` runs. The same refusal met while switching is recorded and not sent. Empty sends nothing |
| `SESSION_TASK_WORKSPACES` | unset | colon-separated task workspaces, or glob patterns matching them, whose session-task pointer the status line reads beside the one above the working directory ([The status line](#the-status-line)) |
| `SESSION_PRIMARY_CFG` | `$HOME/.claude` | the config dir this machine treats as its primary login, and the one [`session borrow`](#borrowing-the-primary-folders-login) moves a session onto |
| `SESSION_PEER_CFGS` | unset | colon-separated config dirs on this machine whose saved logins `session account` lists together ([Accounts](#accounts)). Every dir's `session.conf` can carry the same list: a session skips its own |
| `SESSION_NOW` | unset | a fixed "now" for the date layer and the stamps of focus rows; tests only |
| `SESSION_LOCK_WAIT` | `15` | seconds the credential swap waits for each of Claude Code's lock directories ([Accounts](#accounts)); tests only |
| `SESSION_LOGIN_SWITCH_MARKER` | `<config dir>/.session-login-switch` | the marker file the plugin's hooks module watches in a session ([Running sessions after a switch](#running-sessions-after-a-switch)); read by the plugin, not the CLI; tests only, because touching the real marker reloads every running session |
| `SESSION_SWITCH_SOON_MARKER` | `<config dir>/.session-switch-soon` | the marker the plugin watches to compact ahead of a switch ([Compacting ahead of a switch](#compacting-ahead-of-a-switch)); read by the plugin, not the CLI; tests only, because touching the real marker acts on every running session |
| `SESSION_PRE_SWITCH_COMPACT_FLOOR` | `200000` | the context size, in tokens, from which the plugin compacts a session ahead of a switch; read by the plugin, not the CLI; tests only |
| `SESSION_CLOSE_COMPACT_FLOOR`, `_DELAY`, `_LATEST`, `_LIMIT` | `200000`, `3000`, `3420`, `600` | the tokens from which a closed session is compacted, the seconds after its last request when the compaction starts and the latest it may start, and the seconds a run may take ([Compacting a closed session](#compacting-a-closed-session)); tests and rehearsals only |

`SESSION_PRIMARY_CFG` is the one that is easy to get wrong. Every other config dir is a secondary login and is tagged as one (the ` · <cfgdir>` segment on the statusline, the `account` line on the overview), so on a machine whose usual `CLAUDE_CONFIG_DIR` is not `~/.claude` the default tags every render. Point it at that machine's own config dir.

**`session.conf`, at `<config dir>/session.conf`, is what reaches the contexts that inherit no shell environment**: tmux `run-shell`, cron, systemd units and Claude Code's own hooks. An export in a shell profile reaches none of them, so a machine whose data lives outside the default root needs the file rather than the variable. `install.sh` writes it from `--data-dir`, `--main-guard`, `--attend-grace`, `--attend-tail` and `--primary-cfg`, one line per flag passed, before it touches `settings.json` — so there is no window in which a producer this run wired resolves the default root. Recorded values survive every re-run — a variable this run's flags do not carry is re-emitted from the existing conf — but the file is rewritten whole, so hand-written comments in it do not; treat it as CLI-owned. No flag writes `SESSION_AUTO_SWITCH`, `SESSION_PRE_SWITCH_COMPACT`, `SESSION_CLOSE_COMPACT`, `SESSION_COMPACT_HOLD`, `SESSION_SWITCH_NOTIFY`, `SESSION_TASK_WORKSPACES` or `SESSION_PEER_CFGS` — add those lines by hand in the same `VAR="${VAR:-value}"` form, and a re-run re-emits them like any other recorded value, so a switcher turned off stays off. Nothing reads a `USAGE_WARN_PCT` line, and a re-run that rewrites the file drops it, as it drops any line the installer does not record. With none of the five passed and no conf on disk, none is created. The lib only trusts a conf **this user owns** and only this user can write: the installer writes it mode 600, and `session doctor` check 3 FAILs a conf the lib is skipping, printing its mode and the rule. Editing it with `sudo` is the way to break that quietly — the owner changes and the lib then skips the **whole file**, every recorded value with it, so a machine whose data lives outside the default root silently starts writing to the default one. Each line is written as `VAR="${VAR:-value}"`, so the environment still wins per variable and setting one never suppresses the others, and a value under the home directory is written as a literal `$HOME` so the file is portable and diffable. The lib reads it **before** filling in the `SESSION_DATA` default.

## The status line

One line: `<model> <effort>│<context>│5h <pct> <left>│wk <pct> <left>`, where `<context>` is the tokens the last request carried and `<left>` the time until the window resets, then two segments that appear only when they have something to say: ` · <task>` and the ` · <cfgdir>` login tag above. A session started through a borrow link, whose config dir is always called `cfg`, is tagged with its home folder's name, or `<home folder>→<current folder>` while it is [borrowing](#borrowing-the-primary-folders-login) another's login. `⏸ compaction held` or `⏸ compaction off` can lead the line, the second taking the place of the first ([the compaction hold](#the-compaction-hold)), and the runs marker below can end it. The rate-limit pair is the login's newest *proven* windows, not whatever the payload happens to replay (the selection rules are in the script's comments); an expired window keeps its percentage and is marked `?`, never zeroed: the weekly's next reset is projected and marked `~`, the five-hour window's cannot be and is left off.

**The task segment** names the task the session is working on, as an OSC 8 hyperlink marked `↗` when the task has a URL. It reads *workspaces*, folders that contain `tasks/.sync/`: the nearest ancestor of the session's working directory that is one, and each one `SESSION_TASK_WORKSPACES` lists (an entry may be a glob such as `$HOME/work/*`; a match that is no workspace is skipped). The task is the folder `tasks/<slug>/` containing the working directory or, failing that, the most recent record for this session's id in those workspaces' `tasks/.sync/session-task.json`: a JSON object keyed by session id, each record `{"slug": …, "at": <epoch seconds>}`, which a task tool can write to point a session at a task. A tie goes to the workspace above the working directory. So a session working in a code repo, or in one workspace while it logs its task in another, shows the task it last pointed at. The title and link come from the folder's `identity.json` (`{"url": …, "title": …}`) or, when that is absent, from the first `# ` heading of its `task.md`, unlinked. Ahead of the title, emoji from the `status`, `priority` and `due_date` lines of `task.md`'s YAML frontmatter, each a double-quoted string: status ⬜ Not Started, 🚧 In Progress, 👀 In Review, ⛔ Blocked, 💤 Paused, 📥 Backlog, ⏳ Scheduled, 🔁 Rolling, ✅ Done, 📦 Archived; priority 🔴 HIGH, 🟠 MED-HIGH, 🟡 MEDIUM, 🟢 MED-LOW, 🔵 LOW; both matched in any case; then, unless the task is Done or Archived, the days left until the due date, as `3d` (`0d` when due today, `-2d` once it is 2 days past), counted in whole days in the local time zone (a `start → end` range is due at its end, a timed date by its date). A value outside the vocabulary shows nothing. A long title is cut to the part before `: `, ` — ` or ` - ` when that part has 12 or more characters, then to 40 characters at a word boundary. A pointer file that cannot be parsed is skipped, and a task whose folder is missing shows nothing.

**The runs marker** shows at the right end of the line while one of the session's `/code-review` runs or tasksync's model runs is going. These are headless `claude -p` runs: the footer shows a background one only as part of its shell count, and a run of tasksync's detached gate or push not at all. It reads `⟳ review <first argument>` for a review (`⟳ review high`; an argument starting with `-` is left out) and `⟳ tasksync` for a run the tasksync CLI (`tasks`) started, each distinct label once (`⟳ review high · tasksync`), the names cut to 48 characters. No other headless run is shown. Spaces push it to the right edge, so nothing else on the line moves when it comes and goes; where the line leaves it no room, the line's end is cut, marked `…`, to make some. Claude Code sets `COLUMNS` for the status line; without it the marker follows the line after two spaces. A run is a Claude Code process (argv[0] `claude`, or `claude <role>` for one Claude Code starts itself) with `-p` or `--print` among its arguments, reached from the session's own Claude Code process before any other Claude Code process, or, on Linux, a detached tasksync run this session started, found in the task workspaces the task segment reads. Runs inside a run, in a session hosted below this one, or in another session are not shown. A `/clear` does not hide the runs below the session's process, but it does hide a detached tasksync run started before it. The marker goes at the first render after the last run ends; an idle session re-renders every `refreshInterval` seconds (10, as the installer sets it).

**Under tmux, links are clickable only once the outer terminal is declared capable**: `set -sa terminal-features 'xterm*:hyperlinks'` for a terminal that renders them, such as VS Code's. tmux does not probe for support and otherwise strips the sequence, leaving the bare title; the declaration reaches clients attached after it is set. Claude Code itself passes OSC 8 through, and a terminal without support ignores it.

## Reading the figures

**Limits.** `rate_limits` refresh only on an API response, so an idle session — or a rate-limited one, which is exactly when someone checks — keeps reporting the window it last heard about. The windows are account-wide and every session on a login writes that login's cache, so the cache is as fresh as the login's most recently answered session. Once a `resets_at` has passed, the % is marked `?` and no `0h00m` countdown is printed; `--guard` and `--wait guard` treat that window as unknown and do not pause on it. The built-in `/usage` fetches live, so it is the tiebreaker when the two disagree.

**Attribution.** Per-session `$` figures are counted: in-window deltas of each session's cumulative API-equivalent cost from `session-log.tsv`. Each delta is credited to the login its own sample was taken under, so a session that changed login ([a borrow](#borrowing-the-primary-folders-login), or `session account use`) is split between them. The estimated % splits the global %-movement observed *while sampling was live* by tracked-`$` share; burn before sampling covered a window stays unattributed. The estimate is an upper bound, and the `$` columns stay exact, when some usage renders no statusline — headless `claude -p` runs, and anything off this machine (claude.ai, another device) — since both inflate the tracked sessions' shares. Cross-model splits assume limit weights track API prices. Right after a reset or a fresh install expect `≈0.0%` until the global % moves; `n/a` means no coverage basis yet. Subagent burn lands in the parent session, which is correct; tmux teammates are tracked individually.

**Time.** An interrupted turn may never get its end event: it shows as *unclosed* and adds no time, so active is a floor. A trailing *open* turn shows its age. Messages queued mid-turn fire extra turn starts and inflate *unclosed* slightly.

## The data root

Mode 700, files 600, and a `.gitignore` containing `*` (written by both the installer and the statusline): the store holds session ids, titles, working directories and costs, which must not end up in a commit if the root sits inside a repository.

| Path | What it is |
|---|---|
| `turn-log.tsv` | turn and lifecycle events, one row per event |
| `session-log.tsv` | per-session cost/token samples, written by the statusline |
| `focus-log.tsv` | focused-tab flanks and activity marks, from the tmux hooks and the cron tick, and a web client's from `--focus-mark web` |
| `switch-log.tsv` | one row per decision about which login the box runs on, and the switcher's own control state |
| `signin-warned.tsv` | `login<TAB>end<TAB>stage` for every sign-in-end warning `account expiry --notify` has sent (`2d`, `6h`), so each is sent once per login and sign-in; delete it to have due warnings sent again |
| `last-status.<login>.json` | the rate-limit cache, one per subscription login |
| `fable.<login>.json` | that login's Fable weekly cap, fetched by `session account` |
| `usage.<login>.json` | that login's 5-hour and weekly windows from the same fetch, in the statusline cache's shape, with `five_hour` null when the endpoint said the plan has no such window; `session account` lists them when they are newer than `last-status.<login>.json` |
| `profile-body.json` | the raw profile-endpoint response of the last save that got a 200 with no account email in it; removed as soon as one reads |
| `probe-body.<login>.json` | the raw usage-endpoint response of the last probe of that login from which no rate-limit window could be read; removed as soon as one can |
| `sessions/<sid>.json` | `{"session_name": …}` — the session's title |
| `sessions/<sid>.ctx` | one line, `TOKENS WINDOW CEILING`: what the last request carried, the model's context window, and the size at which Claude Code starts an automatic compaction (`-` when it never does or the settings cannot be read). Rewritten on every status line render; read by [the compaction hold](#the-compaction-hold) and by the overview's context line |
| `sessions/<sid>.hold` | empty; present while [the compaction hold](#the-compaction-hold) stands, removed by the next `PostCompact` or prompt |
| `<config dir>/.session-compact-off/<sid>` | empty; one per session whose automatic compaction is [switched off](#switching-automatic-compaction-off-for-one-session). It sits in the config dir, not here, because the plugin's hooks module reads only the config dir. Nothing sweeps it: it outlives the process and the reboot, and only `session autocompact on` removes it |
| `sessions/<sid>.cost` | dedup state for the sample log: content is the last logged cost, mtime the last sample time |
| `sessions/<sid>[.p<pane>].limits` | the rate-limit tuple this session last saw, and which login owns it |
| `panes/<pane-id>` | the tmux pane → session id map, so a focus row can name the session |
| `archive/<same names>` | rows older than 8 days, append-only and never expired |
| `resume-queue.tsv` | the snapshot `session reboot` leaves for `session resume` |
| `title-index.tsv` | `sid<TAB>title` for every titled transcript in the store, which `session id <title>` reads once the usage snapshots miss. Built on first use and refreshed per query for transcripts modified since; delete it to force a rebuild |
| `.session-log-pruned` | the once-a-day marker both producers share |
| `<log>.lock` | zero-byte lock files the prune takes; safe to ignore, never to delete while a prune is running |
| `close-compact-log.tsv` | one row per decision to compact a closed session or not, never pruned ([schema](#tsv-schemas)) |
| `sessions/<sid>.closecompact` | the waiter's state for a closed session, one `key=value` per line: `token` (which waiter is current), `login` (at the close), `last` (the last request's time), `model`, `cwd` (the launch folder) and `transcript`; removed when it has decided |
| `switch-soon.asked` | the epoch second of the last ask for a compaction ahead of a switch; the next ask waits 15 minutes from it |
| `switch.lock` | the decision mutex: one decision at a time, box-wide. Zero bytes, and neither locking backend writes to it, so its mtime is the first decision this root ever took rather than the current holder's — which is why `session doctor` reports whether it is free and never how long it has been held |
| `.probe.<pid>/` | the scratch directory a decision removes on its way out, holding the parallel probe's per-login result files. One left behind is a process that died mid-decision; nothing reaps them, and each holds no token |

**Retention.** The three live logs keep 8 days so every reader stays fast; older rows move to `archive/` under the same file name, and history is deliberately permanent. The prune runs at most once per 86,400 s behind `.session-log-pruned`, under a lock, and is callable from **both** producers — the statusline render and `session --session-end` — so the logs stay bounded whether or not the statusline is installed. `sessions/` and `panes/` are swept of files older than 8 days in the same pass, and so is the data root of the temp files (`<file>.tmp.<pid>`) that a write cancelled before it was moved into place leaves behind, once they are an hour old.

`switch-log.tsv` is exempt, and keeps everything: one row per decision, the holds a cooldown turns away included (bar the usage trigger's own, which write none), is too little to need bounding, and each row is the only account of why the box moved off a login, which is a question asked months later or not at all. It is also the switcher's control state — the cooldown and the post-switch probation are both read back out of it — so a prune would be deleting state, not history.

### TSV schemas

**`turn-log.tsv`** — 6 columns, `-` where a field does not apply: `ts` (epoch seconds), `sid`, `ev`, `prompt_id`, `detail`, `agent_id`.

| `ev` | Event | `detail` |
|---|---|---|
| `s` | turn start (`--hook`) | — |
| `e` | turn end (`Stop`; `--post-tool-batch` writes it when it stops the loop, which runs no `Stop` hook) | — |
| `f` | turn failed (`StopFailure`) | the API error type; `rate_limit` marks the moment a cap bit |
| `x` | session end (`SessionEnd`) | the reason |
| `a` / `z` | subagent start / stop | the agent type; `agent_id` pairs them |
| `c` | compaction (`PostCompact`) | `manual` or `auto` |
| `h` | decision of the [compaction hold](#the-compaction-hold) (`PreCompact`) | `stop`, `hold`, `allow-manual`, `allow-unattended`, `allow-subagent`, `allow-unknown`, `allow-hold-off` (`SESSION_COMPACT_HOLD=off`) or `allow-full` (a switched-off session at its model's window); `session autocompact` writes `off` or `on` with the prompt id `-`. A switched-off session's hold writes no row |
| `p` | permission prompt shown (`Notification`) | — |

Turn wall time is `e` minus `s`, tool execution included; the gap from an `e` to the next `s` is time between turns. The payload cannot give either figure (`cost.total_duration_ms` ticks through idle time, `total_api_duration_ms` leaves out tool time), which is why hooks mark the boundaries. Each lifecycle mode appends exactly one row, exits 0 and prints nothing (the two modes of [the compaction hold](#the-compaction-hold) append a row only when they decide something, and print the decision; a switched-off session's hold appends none), with field values `@tsv`-escaped; `--hook` writes the `s` row first, needing no usage data.

**`focus-log.tsv`** — 6 columns: `ts` (epoch seconds with milliseconds), `ev`, tmux client, tmux session, pane, session id. `ev` is `in`, `out` or `act`; a `switch` hook resolves the focused client and logs an `in`. The session id is resolved from the pane map **at log time**, so later pane-id recycling cannot rewrite history. Millisecond precision keeps rapid switches ordered, since the tmux hooks run asynchronously through `run-shell -b`. A web client's rows hold its name as client and as pane, and `-` as tmux session.

**`session-log.tsv`** — 21 columns, and readers must tolerate shorter lines from older rows: `ts`, `sid`, `cost_usd`, `five%`, `week%`, `five_reset`, `week_reset`, `duration_ms`, `api_duration_ms`, `total_output_tokens`, `total_input_tokens`, `context%`, `cache_read`, `cache_creation`, `cur_input`, `cur_output`, `lines_added`, `lines_removed`, `model_id`, `prompt_id`, `account`. The attribution estimator reads columns 1–8; column 8, the process's cumulative wall clock, distinguishes two processes rendering under one session id (a `--resume` beside a live original), so cost deltas are taken within one process. Column 21 separates two subscription logins, since rate-limit windows are per login. Column 12 is Claude Code's own `used_percentage`, which from 2.1.336 is a share of the auto-compact window capped at 100, not the fill the overview prints. The other columns are logged for later views. A row is appended when the session's cumulative cost moves, plus a 10-minute idle heartbeat.

**`switch-log.tsv`** — 8 columns, `-` where a field does not apply and never an empty one: `ts` (epoch seconds), `ev`, `from`, `to`, `trigger`, `reason`, `figures`, `detail`.

| `ev` | Event |
|---|---|
| `switch` | the box moved from one login to another |
| `hold` | a decision ran and moved nothing; `reason` says why |
| `fail` | a swap was attempted and the post-condition did not observe it |
| `refuse` | a save or a decision was declined before anything was written |

`reason` is a closed enum, and a row carries one member of its event's set:

| `ev` | `reason` |
|---|---|
| `switch` | `climbed` — the target stood strictly higher on the capability ladder · `left-excluded` — the live login was one the caller excluded (`--exclude`), and the target is the best other login with room, whatever its tier |
| `hold` | `cooldown` (another decision ran within 900 s) · `live-clean` (the live login came back verified short of its spent bar on every window, so there is nothing to move off: a death was transient, or a usage figure was not borne out) · `no-candidate` (nothing stood higher) · `live-excluded-no-room` (the live login is excluded and no other login can be moved to) |
| `fail` | `swap-write-failed` · `swap-locked` (one of Claude Code's credential locks stayed held for the whole wait, so neither credential file was touched) · `swap-not-observed` (the write returned but what landed is not the target's credential) · `swap-refused` (the entry cannot authenticate — candidate screening excludes such an entry, so a row carrying this means something upstream of the swap changed) |
| `refuse` | a save rather than a decision, with the vault entry left alone: `blank-credential` (the live access token was empty) · `older-credential` (the live credential is an earlier state of the login than the vaulted one) |

The decision verb's own refusals (`off`, `bad-mode`, `no-credentials`, `too-few-logins`), its `not-writable` and `lock-unopenable` holds and its argument errors (`bad-trigger`, `bad-option`) reach its `k=v` output and never this file: each returns before the cooldown gate, `not-writable` is the case where there is nowhere to write, and `lock-unopenable` is one where no decision was taken to record. A cooldown hold on the `usage` trigger is not recorded either: nothing died, and the status line asks again on the next fresh figure.

`trigger` is `cap`, `auth`, `usage` or `manual`. `figures` is `login=5h/wk/fb` per login, joined by `;`, with `*` marking a figure verified against the usage endpoint rather than read from a cache. `detail` is a `k=v;` bag over `sid=`, `http=`, `tier=`, `next_eligible=`, `scoped=`, `notify=` and, when the decision had `--exclude`, `excl=` (the names, comma-joined), and, on an `older-credential` refusal, `live=` and `vault=` (each `<sign-in end>/<access token expiry>` in epoch milliseconds, as the credential carries them). There is no `dead` event and no `recov=` key.

A reader after one of the `detail` keys must take the newest row **that carries it**, not the newest row: a refusal and a cooldown hold carry neither `next_eligible=` nor `scoped=`. Rows must be split with `awk -F'\t'` and never with `read` — tab is IFS whitespace, so `IFS=$'\t' read` strips a leading tab and merges a run of them, and one empty field would shift every field after it, reading one login's windows as another's. That hazard is also why the writer puts `-` in every field a caller left empty.

**`close-compact-log.tsv`** — 5 columns, `-` where a field does not apply: `ts` (epoch seconds), `sid`, `ev`, `reason`, `detail`. A row is written for each session whose last request held the floor: when its compaction is decided, or at once when its last event was already a compaction, its requests asked for another cache lifetime, or its launch folder cannot be found. A session under the floor leaves no row.

| `ev` | Event | `reason` | `detail` |
|---|---|---|---|
| `compacted` | the run finished and the transcript has a new compaction row | `-` | `tokens=<before>-><after>`, `secs=<wall seconds>` and, when the run reported a total and the session's earlier spending is known, `cost=<dollars the run itself cost>` |
| `skipped` | nothing was started | why: `switched off`, `automatic compaction off for this session`, `open again in process <pid>`, `further work since the close`, `last event was a compaction`, `login changed`, `login changed since the last request`, `cache cold: last request <n>s ago`, `cache lifetime <value>`, `folder gone: <path>`, `launch folder unknown`, `claude not on PATH`, `transcript gone` | `-` |
| `failed` | the run ended without compacting | `exit <n>`, or `no compaction recorded` | the last lines of its stderr, joined with ` \| `, else its result text or subtype; then `cost=<dollars>` when the run reported a total and the session's earlier spending is known |
| `stopped` | the run was stopped | `open again in process <pid>` or `over the <n>s limit` | `secs=<n>`; what the run spent is not known, since it printed nothing |

The rows are never pruned: one per qualifying close is too little to bound, and each is the only account of what a compaction did and cost.

**`resume-queue.tsv`** — 3 columns: session id, launch directory, title.

### What is persisted, and what is not

Only what a reader needs is written; the rest of each source is dropped.

**The cache** is `jq -c '{rate_limits, model, version}'` of the statusline payload. The payload's `cwd`, `transcript_path`, `workspace`, `session_id`, `cost`, `context_window` and the rest are not stored, since nothing reads them; a session's context is in its own `sessions/<sid>.ctx`.

**The snapshot** is `jq -c '{session_name}'`, all that `session name` and the peer lookup read.

**The Fable file** is `{"fable":{"used_percentage":N,"resets_at":EPOCH}}`, the usage endpoint's one Fable row with its reset in epoch seconds. A response without that row writes nothing; spend, credit balances and the other meters are dropped.

All three are written to a temp file named with the writer's pid in the same directory and moved into place, so a reader never sees a partial file, even when renders on one login overlap. A malformed payload leaves the previous cache byte-identical.

### `time --json` — the contract a task logger reads

```json
{"sid":"…","date":"2026-08-31","day":"today","turns":0,"active_s":0,"longest_s":0,
 "unclosed":0,"open_turn_s":0,"failed":0,"prompts":0,"subagents":0,"waits_s":0,
 "attended_s":0,"attended_basis":"active","watched_s":0,"ended":0}
```

Four fields are the contract: `date` is a `%F` string, `attended_s` and `active_s` are integers, and **`attended_basis` is `focus` or `active`**. Nothing else is promised, and the rest of the object may change — `day`, for instance, is `today`, `yesterday` or the `%F` date of the audited day, and nothing reads it. `session doctor` check 6 asserts all four by running the command. A consumer should be laxer than the contract — require only `date` and `attended_s`, default `active_s` to 0 and an absent `attended_basis` to `focus` — so a build predating either field still books rather than refusing. Zeros rather than an error when nothing is logged yet, so a caller can always take a delta — but the command still **exits 1 while the turn log has no rows at all**, which is the "measurement was never on offer" state described above.

`attended_basis` is `focus` when the **live** focus log has any rows (the machine is tracking focus) or when the read found focus rows for the window (a past day measured in the archive). Then `attended_s` is the time you spent on the session on [the one timeline of your interactions](#focus-tracking), and a session nobody looked at reads 0: a headless run, or any session before the day's first focused minute. Otherwise nothing measured attention, so rather than report a zero (which reads as "you were not there") the basis says `active` and `attended_s` equals `active_s`, the turn span. That figure is the time the agent worked, not a measurement of attention: a task logger should not book it as attended time.

A machine that had focus tracking but has logged no focus rows for longer than the 8-day retention reports `active` too: its tmux hooks have stopped firing.

### Reads inside the retention window

`session time` reads the live log alone when the requested day is within the last 7 days **and** the live file's first row predates that day's midnight; otherwise it reads `archive/` too, which is about twice as slow on a large store.

## Focus tracking

Attended time needs tmux and five lines the installer does not write for you, since your tmux config and crontab are yours to edit. It prints them at the end of every run, with the absolute path of the linked CLI in place of `session`. Add the four `set-hook` lines to `~/.tmux.conf` and the last line to your crontab:

```
set-hook -g "client-focus-in[0]"        "run-shell -b 'session --focus-mark in  #{hook_client}'"
set-hook -g "client-focus-out[0]"       "run-shell -b 'session --focus-mark out #{hook_client}'"
set-hook -g "client-detached[0]"        "run-shell -b 'session --focus-mark out #{hook_client}'"
set-hook -g "session-window-changed[0]" "run-shell -b 'session --focus-mark switch #{hook_session_name}'"

* * * * * session --focus-mark tick
```

Then `tmux source-file ~/.tmux.conf`. Without them everything else still works, and `attended_basis` says `active`.

The tick logs an activity mark, stamped with the client's actual input time, for every client with input in the last 90 seconds, focused or not; typing and scrolling both count (tmux mouse mode makes wheel events input). Another scheduler works in place of cron: `--focus-mark tick AGE` sets the recency window, which should be one tick interval plus some slack.

**One person, one timeline.** Attended time follows you, not the tabs: each VS Code tab and each phone attachment is its own tmux client, and an activity mark or a focus-in on any of them is one interaction on a single timeline. Two consecutive interactions with no more than `SESSION_ATTEND_GRACE` seconds between them, on whatever clients, are one stretch of attention, and the time between them is credited to the session of the earlier one, up to the moment of the later: you were still with that session's output until you acted somewhere else. A focus-out inside a stretch ends nothing, so going to a browser and back is a pause like any other.

After the last interaction of a stretch attention runs `SESSION_ATTEND_TAIL` more seconds, cut at the next interaction and at the focus-out of the tab it happened in, so a tab left focused on an empty desk stops counting. An interaction whose session cannot be told (no id on its row, none earlier for its pane, none in the live pane map) keeps the stretch going and is credited to no session. With the tail equal to the bridge, each interaction is credited the gap to the next one, at most the bridge.

No instant is credited to two sessions: the attended figures of all sessions add up to the wall-clock time you attended anything (the `you` row of `session time --all`), and `session time --spans` prints non-overlapping `session id`, `start` and `end` intervals in epoch seconds. A day's figure is the part of that timeline inside the day, however the days were asked for (`--date` or `--from`/`--to`).

The tmux forms of `--focus-mark` exit 0 and say nothing on a host without tmux — they run from a tmux hook and a cron line, neither of which has a reader.

`session --focus-mark web in|out|act CLIENT SESSION_ID` logs a web client's attention (a page that stands in for the terminal) as attended time of that session, in the same rows and on the same timeline as a tmux client: an `in` and an `act` are interactions, an `in` that nothing follows is credited `SESSION_ATTEND_TAIL` seconds, and a client that moves to another session sends `in` for it. `CLIENT` is `A-Za-z0-9_-`, up to 32 characters, and `SESSION_ID` a full session UUID; a malformed argument exits 2 with nothing written, a row that cannot be written exits 1, and neither tmux nor the cron tick is needed.

## The compaction hold

Two hooks keep Claude Code from compacting an attended session by itself, so that its first half can be compacted through the rewind menu (`Esc Esc`, pick a message, **Summarize up to here**) or `/compact` instead of the whole conversation being summarised. A session is attended when a tmux client viewing its pane (`$TMUX_PANE`) had input within `SESSION_ATTEND_GRACE` seconds. Attendance is read from tmux at the moment of the decision, not from `focus-log.tsv`, whose activity marks land up to a minute late; a session with no `$TMUX_PANE` (a background session) is never attended, and a `claude -p` run from an attended session's shell inherits the pane. Each decision that is not a plain pass-through appends one `h` row to the turn log, whose detail is the verdict, except the hold of a switched-off session, which writes neither a row nor the marker. A session can also [switch automatic compaction off for itself](#switching-automatic-compaction-off-for-one-session), which the same two hooks enforce whether or not anyone attends it.

The **ceiling** is the context size at which Claude Code starts an automatic compaction: the auto-compact window less 33,000 tokens. The status line works it out on every render and publishes it in `sessions/<sid>.ctx` beside the tokens the last request carried and the model's window. The window is the first that is set of `CLAUDE_CODE_AUTO_COMPACT_WINDOW` (read as `parseInt` reads it), then the project's local settings, the project's settings (found from the project directory, not the working directory) and the user's `autoCompactWindow` (a model's entry under `modelSettings` beating the top-level key in the same file), capped at the model's window and raised to 100,000. With none set, or `auto`, the window is the model's own, except on a model whose window is 1,000,000 or more, where `auto` is 400,000 and the ceiling 367,000 (Claude Code's model-config documentation: "Compaction near 400K on a 1M model"). `DISABLE_AUTO_COMPACT` or `DISABLE_COMPACT` set to `1`, `true`, `yes` or `on`, and `autoCompactEnabled: false` in the first settings file that sets it, leave no ceiling, whatever the variable says about the window. The `--autocompact` launch flag, `CLAUDE_AUTOCOMPACT_PCT_OVERRIDE` and managed settings are not read, and each can set a real ceiling below the published one. A conversation resumed already past 400,000 tokens, a window Claude Code raises for a session and an older model with a 1,000,000 window that compacts at that window are not read either, and for those three the published ceiling is the lower of the two.

**`PostToolBatch --post-tool-batch` stops the turn.** After every batch of tool calls, in an attended session, when the context the next request would carry is within 3,000 tokens of the ceiling, it prints `{"continue": false, "stopReason": "Stopped before auto-compaction (context N%)."}`. Claude Code ends the loop before the next model call and shows the reason in the transcript, leaving the 33,000 tokens that a manual compaction needs. It writes the hold marker and the turn-log rows `h stop` and `e` (Claude Code runs no `Stop` hook after it). The next request's context is the last request's usage in the transcript plus the bytes of the payload's `tool_response` strings at three bytes a token. The rows after that request are not counted, since the batch's results may or may not be in the transcript yet when the hook runs; the `tool_input` is the model's own output, already in the usage. A subagent's batch (the only one whose payload carries `agent_id`) is never stopped, nor is any batch of a session whose automatic compaction is [switched off](#switching-automatic-compaction-off-for-one-session), nor any when `SESSION_COMPACT_HOLD=off`. The mode runs after every batch in every session, so it decides from `sessions/<sid>.ctx` and the payload's size alone, and reads no transcript and runs neither `jq` nor `tmux` until the published figures put the context within 50,000 tokens of the ceiling (they run up to a response behind); with no figures or no ceiling the turn goes on.

**`PreCompact --compact-gate` holds** a compaction that Claude Code still starts in an attended session, which happens when a prompt is sent while the context is already past the ceiling. The verdicts:

| Verdict | When |
|---|---|
| `hold` | the trigger is `auto`, the payload names no agent, and the session is attended; no subagent of the session is running, or one is and the main conversation is within 3,000 tokens of its own ceiling |
| `allow-manual` | the trigger is anything but `auto`: `/compact` and both rewind-menu summaries arrive as `manual` |
| `hold-off` | the session has [switched automatic compaction off](#switching-automatic-compaction-off-for-one-session) and its context is more than 3,000 tokens short of the model's window less 33,000, or the gate cannot tell (no window in `sessions/<sid>.ctx`, or neither a context figure in the transcript nor a published token count); the payload names no agent. It holds attended or not, whatever subagents are open, and writes no row and no `.hold` marker |
| `allow-full` | the session has switched automatic compaction off and its context, from the transcript or, when the transcript's tail holds no request, from the published token count, is within 3,000 tokens of the model's window less 33,000 (the room Claude Code keeps for the summary and its buffer), so that it is compacted before Claude Code would refuse it as too long, whenever the gate can measure the context |
| `allow-hold-off` | `SESSION_COMPACT_HOLD=off` and the session has not switched automatic compaction off |
| `allow-unattended` | the session is not attended |
| `allow-subagent` | the payload carries an `agent_id`: a subagent's own compaction, which Claude Code 2.1.335 sends with its `agent_id` and `agent_type` beside the parent's session id and transcript, whatever the session's state. Or, for an attended session whose payload names no agent (an older Claude Code), a subagent of the session started less than two hours ago and not stopped (the turn log's `a` and `z` rows), and the main conversation is more than 3,000 tokens short of its ceiling |
| `allow-unknown` | an attended session's payload names no agent, a subagent is running, and the ceiling or the transcript cannot be read, so the two cannot be distinguished |

Order of the tests: a manual trigger first; then a payload that names an agent; then the session's own switch, then `SESSION_COMPACT_HOLD`, then attendance; then, for the attended hold alone, the running-subagent test. A switched-off session runs none: without an `agent_id` the compaction is the main conversation's, so on a Claude Code that sends none its subagents are held with it. A switched-off session takes the window from `sessions/<sid>.ctx` and measures the context from the transcript on every decision, as the post-tool-batch stop does, at 3,000 tokens of margin: the published token count is the last response's, so a tool result since then, or a request refused as too long, would leave it behind. The rows since that request count at three bytes a token, a tool result once (the transcript keeps a second copy of it beside the message) and each screenshot as 5,000 tokens whatever its size. The published count stands in only when the transcript's last megabyte holds no request. A hold prints `{"decision":"block","reason":…}`; an allow prints nothing. An attended session that is held is not compacted however full its context is; a request Claude Code then refuses as too long (at the window less 23,000 tokens) fails that turn, and `/compact` and the rewind menu work from there.

Claude Code shows a blocked compaction nowhere, so both modes write `sessions/<sid>.hold`, which the status line renders as a leading `⏸ compaction held` until the next `PostCompact` or the next prompt removes it; a request that is held again writes it again. A switched-off session's hold writes no marker, and the status line leads with `⏸ compaction off` instead. Both always exit 0, the installed entries end in `|| true`, and anything unreadable lets the compaction or the turn go on.

## Switching automatic compaction off for one session

Use this when one conversation should keep its whole context until the model's window is full, whether or not anyone is attending it. The settings Claude Code reads for automatic compaction (`autoCompactEnabled`, `autoCompactWindow`) sit in files that every session of a config dir or project shares, so none of them can do it for one session.

1. Type `/autocompact-off` at the session's prompt. It is the plugin's command: it runs `session autocompact off` for that session at once, during a turn too, prints what the CLI printed and starts no model turn. Without the plugin, or from a script, run `session autocompact off` inside the session; typed at the prompt as `!session autocompact off` it switches too, but Claude Code sends a `!` command's output to the model, which costs a turn. To act on another session of the same config dir, add `--sid <id>`; outside a session the id is required, and the command says so and exits 1 when it has none.
2. If it warns that `settings.json` has no `PreCompact` hook running `--compact-gate` (a config dir with no `settings.json` has none either: the plugin alone does not add it), run `install.sh`: without that entry Claude Code's own compaction runs as usual. The switch is still recorded.
3. If it warns that `sessions/<sid>.ctx` does not exist, the status line has not rendered for that session (or is not ours), and the hold cannot tell when the window is full: it holds at any size until the session has rendered once.
4. Check with `session autocompact`, which says whether the session is on or off, or with the status line, which leads with `⏸ compaction off`.
5. To undo it, type `/autocompact-on` or run `session autocompact on`.

The switch belongs to the conversation's id. `/clear` starts a conversation with a new id, so automatic compaction is on again after it, and the status line stops showing `⏸ compaction off`: switch it off again there if you want it.

What stops, for that session alone:

- Claude Code's own compaction, at its threshold and when the session is idle: [the compaction hold](#the-compaction-hold) blocks it.
- [The compaction ahead of a login switch](#compacting-ahead-of-a-switch) leaves the session out.
- [The compaction after a close](#compacting-a-closed-session) is skipped with the reason `automatic compaction off for this session`.

A subagent's own compaction still runs: Claude Code 2.1.335 marks it with an `agent_id`. On a Claude Code that sends none, a subagent's compaction is held with the session.

The session grows until the model's context window is full and is compacted automatically there: the hold ends at the window less 33,000 tokens and the 3,000-token margin ([`allow-full`](#the-compaction-hold)). `/compact` and the rewind menu's summaries work throughout. The hold holds at any size when it cannot tell: with no `sessions/<sid>.ctx` yet (or a window in it that is not a number), or with neither a context figure in the transcript nor a published token count.

The switch is the empty file `<config dir>/.session-compact-off/<session id>` ([files](#the-data-root)). It outlives the process, a resume and a reboot, and each `off` and `on` appends one `h` row to the turn log.

## Borrowing the primary folder's login

Use this when one session, started on a secondary config folder with a login of its own (its home folder, [Accounts](#accounts)), should spend from the primary config folder's login for a while. Only the session the command is typed in moves, with no timer and no choice of login: it takes the primary folder's current one, following that folder's switches.

1. Type `/borrow-login` at the session's prompt. It is the plugin's command: it runs `session borrow on` for that session and prints what the CLI printed (a refusal changes nothing and says why), with no restart and no model turn. It is not `immediate`: typed during a turn it waits for that turn to end, and in a session waiting on its limit it runs at once (seen on Claude Code 2.1.340). Without the plugin, run `session borrow on` inside the session.
2. The status line's tag now reads `<home folder>→<primary folder>` ([The status line](#the-status-line)) until the session returns or closes. A session waiting on its limit carries on by itself when the [auto-resume](#auto-resume---rewake-waiter) waiter is armed (seen: it woke 1.3 s after the move and a turn ran on the primary login). Without the waiter it needs a prompt, and Claude Code's own continue timer stops after the move with "Automatic continue stopped - your login changed or ended - send a prompt to continue" (seen on scratch folders).
3. Type `/return-login`, or run `session borrow off`, to go back. Closing the session ends the borrow: a resumed conversation starts on its own login, and no [close compaction](#compacting-a-closed-session) runs for a session closed while borrowed. `/clear` and an in-process `/resume` keep it.

**What moves with the login:** requests and the limits they count against, `/status`, `/login`, `/logout` and `session account`, which all act on the primary folder's login, the organisation the conversation is sent under, every process the session started (each inherited the link), and the primary folder's switch markers, so the session can be [compacted ahead of a switch](#compacting-ahead-of-a-switch) of the primary login like any session there. The prompt cache and earlier thinking stay with the login that wrote them, as after any [login switch](#running-sessions-after-a-switch), so the first request after a move may re-send the conversation uncached. **What stays:** the transcript, time tracking, the session's id and title and its launch folder; usage figures credit each sample to the login it was taken under ([Reading the figures](#reading-the-figures)). The status line command and the settings loaded at start stayed in force after a move (seen on scratch folders); whether the primary folder's `settings.json` ever takes effect was not observed.

**Connectors.** A borrowed session's claude.ai connectors are not reloaded while it is away from its home folder (a switch of the primary login reloads nothing in it), and are reloaded once when it comes back. In a check on real logins a connector of the session's own login answered before the move, still answered more than two hours after it, and answered after the return; **which account the connectors act as while away was not observed.** A `/reload-plugins` typed while borrowed attaches the primary login's connectors.

What the launcher and the two folders must provide:

- `session borrow on|off` exits 0 when it moved or was already there, 1 when it refused with nothing changed, 2 for a missing or unknown word. `on` refuses while a token renewal or credential write is under way in the folder being left; the refusal says to try again in a moment.
- Whatever starts Claude Code makes, for each session, a directory `D` on storage that outlives the session and everything it started, holding symbolic links `D/cfg` and `D/home` to the session's home folder, and starts the session with `CLAUDE_CONFIG_DIR=D/cfg`. A session without them cannot borrow, an editor extension's among them: `on` refuses, and it must be closed and resumed from such a launcher. The verb repoints `cfg` and never creates or removes a link; nothing removes one while anything started through it may still run, because Claude Code re-creates a removed path as a real directory with no login.
- That launcher exports `CLAUDE_CODE_PLUGIN_CACHE_DIR`, naming the home folder's `plugins` directory by its real path, or plugin installs record the plugins path as spelled through the link (seen).
- The user settings the session starts with carry `CLAUDE_CODE_DISABLE_ACCOUNT_DIALOG=1` in `env`, so that Claude Code's account dialog does not stop the first request after a move.
- The primary folder holds a file login that is usable and not ended, not a macOS Keychain one; `on` refuses otherwise. Both folders resolve one data root and one primary folder (the environment, or each folder's `session.conf`: [Configuration](#configuration)).
- Each of `projects`, `sessions`, `plugins`, `shell-snapshots`, `session-env`, `file-history`, `paste-cache`, `tasks`, `plans` and `.session-compact-off` exists in the primary folder and is the same directory from the home folder; `on` refuses, naming the ones that are not. `daemon` and `jobs` must not be shared.

Not observed: a token renewal while borrowed, on real logins, and a subagent's requests after a move. Background and daemon-hosted jobs across a move are not designed for.

## Accounts

`session account` lists every vaulted subscription login with its rate-limit headroom and reset countdowns; `use <substring>` swaps the live login in place, atomically, effective on the next request in every session sharing the config dir. Adding a login is just `/login`: the statusline vaults whatever you log into within a render, and the login it replaces was vaulted while it was live, so switching back never re-authenticates. Vault at `SESSION_ACCOUNTS_DIR`, superseded copies under `.history/`. A login whose sign-in has ended (its refresh token and its access token both expired) is marked `out` in the list and refused by `use`: Claude Code cannot renew it, so installing it would sign every session out, and only a fresh `/login` to it brings it back.

The list is a table:

```
         #  LOGIN                                    5H    RESET   WEEK  RESET    FABLE  AGE
  live   1  me@example.com                           62%   4h10m   72%   4d00h    100%   now
         2  me@example.com+example-org               ~0%   ?       45%   2d14h    83%    4h
         3  team@example.com                         -     -       -     -        n/a    -
```

`live` in the first column marks the login every session here is using; `out` marks a saved login whose sign-in has ended, and a line under the table then says what that means.

| Column | Content |
|---|---|
| `5H`, `RESET` | the 5-hour window's used % and time to its reset; `~0%` and `?` once that reset has passed, or once a cache that carried no 5-hour window is older than five hours |
| `WEEK`, `RESET` | the all-models weekly window's used % and time to its reset; `~0%` and a `~` countdown once it has passed |
| `FABLE` | Fable's weekly cap, used %; `~0%` once its reset has passed. It resets with `WEEK`, so it has no countdown column |
| `AGE` | the age of the row's oldest figure: `now` under two minutes, then `Nm`, `Nh`, `Nd` |

`n/a` is a window the source did not carry. `-` is no data at all. `5H` and `WEEK` come from whichever is newer of two readings: the statusline cache, which a login gets once a session has rendered on it and which stops moving when the box switches away from that login, and the same usage fetch that fills `FABLE` (below), which reads every login as it is now. So a login that is not live lists the figures of the last fetch, not the ones it had when the box left it.

**`FABLE` is Fable's own weekly cap**, which the statusline cannot record: the payload carries only the 5-hour and all-models weekly windows. Its source is `GET https://api.anthropic.com/api/oauth/usage`, the endpoint behind `/usage`, whose `limits[]` lists it as a `weekly_scoped` row with `scope.model.display_name` `Fable`. The endpoint is undocumented. `list` and `use` fetch it for every vaulted login whose `claudeAiOauth.expiresAt` is more than a minute away, in parallel, 5 s each, with that login's own access token passed to curl on stdin (`-K -`), never in argv. `use` fetches after the swap, never before it.

- **A lapsed token is not sent and not refreshed.** A refresh goes through Claude Code's undocumented token endpoint and spends a single-use refresh token, so a new pair lost before it reaches the vault loses that login until its next `/login`; on the live login it would rotate the credential every running session holds. The login's last fetch is listed instead, and `AGE` shows how old it is when it is the row's oldest figure. That figure misses anything the same account spent from another device since.
- **Anything short of a Fable row with a numeric percent keeps the previous file.** That covers curl failing, an HTTP error, a 200 whose body has no `limits[]` (the endpoint's in-band error shape), and a well-formed `limits[]` with no usable Fable row. The endpoint is undocumented, so a missing row is not treated as evidence that the figure went away.
- **`n/a` in `FABLE`** means no fetch has ever succeeded for that login.

**Several config dirs on one machine.** When `SESSION_PEER_CFGS` names other config dirs that have a vault (`<dir>/accounts`), their saved logins follow the table, each dir under a line naming it, with the same columns: `live` marks the login that dir is on, and the `#` column holds a dash. They are listed for reading. Their figures are read as the table's are: from this session's data root, which holds the other dir's statusline caches only when the two dirs share it, and from the usage endpoint, asked with the token saved in that dir's vault, which is read and never written. A login saved in both dirs is fetched once, with this dir's token. `use` takes names from this config dir's vault alone and, for a name found only in another dir, says which dir holds it; `auto` ranks this config dir's vault alone; a row number never names one of these logins.

**A login is named by its email, and a seat in a Team or Enterprise organisation by `<email>+<org slug>`** (`me@example.com+example-org`). One email can hold a personal plan and a seat at once, with separate credentials and separate rate-limit windows, so the two must never share a vault entry or a cache. A personal plan (`claude_max`, `claude_pro`, `claude_free`, or neither an organisation type nor a `seatTier` recorded) keeps the bare email. The vault file, the statusline cache and the session log's account column all carry that name. The live login's name comes from `oauthAccount` in `<config dir>/.claude.json`, with two exceptions. First, every swap records the login it installed and that sign-in's `refreshTokenExpiresAt` in `<config dir>/.session-login-installed`, and while the installed credential is that sign-in (its end within 10 s of the recorded one, which renewal never moves, and the same plan) the record names the live login: after a swap a running Claude Code process can write the outgoing identity back into `.claude.json`, by saving its in-memory config or by fetching the profile of the token it started with. A sign-in no swap installed, as after a `/login`, is named once by the account its token belongs to: the first save of it asks `GET https://api.anthropic.com/api/oauth/profile` (the endpoint Claude Code's own startup reads, token on curl's stdin, 5 s), files the credential under that account's login whatever `.claude.json` says by then, and records the sign-in as a swap would, so renewals ask nothing. A credential replaced while the endpoint was asked is not saved under its answer; the next save judges the new one. When that cannot be asked (no curl, a lapsed token, the endpoint failing), the identity's name stands, so an outage never blocks a save. Second, when the installed credential's `subscriptionType` and that identity's `organizationType` are both present and name different plans (`max` against `claude_team`; a session still holding the other organisation's token of the same account writes it back after a swap), the name is that of the one vaulted entry with the same email, an `organizationType` of `claude_<subscriptionType>`, and the installed credential's sign-in: the same access token, or a `refreshTokenExpiresAt` within a minute of the installed one's. With none or several such entries the identity's name stands, and two organisations on one plan type are not distinguished this way. `use` takes a row number, the whole name (which always wins, since a bare email is a prefix of its own seat's name) or a unique case-insensitive substring; rows are numbered in C-collated name order, so a number keeps meaning the same login until an entry is added or removed.

**A vault entry that cannot authenticate is never installed.** Before anything is vaulted or written, `use` refuses an entry whose `claudeAiOauth.accessToken` is empty, `null` or absent, naming the login and pointing at `/login` — the remedy is a fresh login, not a retry. Nothing moves: the live credentials and the identity file are left exactly as they were.

**The swap holds Claude Code's own credential locks.** `use` and the automatic switcher take, in Claude Code's order, `<config dir>/.oauth_refresh.lock`, its twin `<config dir>.lock` beside the config dir (symlinks resolved) and `<config dir>/.storage-write.lock` around the credential write, and release them in reverse. That leaves no token refresh in flight when the outgoing login is vaulted (a refresh that lands after a swap spends the refresh token the vault just copied) and no other writer's read-modify-write of `.credentials.json` straddling the swap. Each lock is a directory made with `mkdir`: held while it exists, abandoned once its mtime is older than 60 s (15 s for `.storage-write.lock`), and then removed by whoever finds it, as Claude Code does. A lock still held after 15 s fails the swap before either credential file is touched: `use` exits 1 naming the lock, and the automatic switcher records a `fail` row with reason `swap-locked`. A twin whose directory cannot be created is skipped, as Claude Code skips it. Claude Code does not document these locks; the comment at `lib/account.sh` section 7 records what was observed in 2.1.301 and how to look again after an upgrade.

**The swap is read back before `use` reports it.** After writing, the installed `claudeAiOauth` is compared with the vault entry's, out of `.credentials.json` rather than out of `.claude.json` — the identity file is a head start for the next statusline render, not the source of truth, and a concurrent session can rewrite it from memory. A mismatch exits 1 with a message naming the file, and neither the confirmation nor the table is printed; the Fable refetch does not run. The comparison is a boolean, so no token value is ever rendered. **`.claude.json` is written before the check**, so after a mismatch it names the login whose credential did not land — `session account list` marks that login `live` until a swap succeeds, unless the installed credential is on another plan and its sign-in is vaulted, when the live name follows the credential (see the naming rule above).

**This is the one platform-bound feature.** It swaps `claudeAiOauth` inside `<config dir>/.credentials.json` and `oauthAccount` inside `<config dir>/.claude.json`, which is where Linux stores them. On macOS they are in the Keychain, the hot-swap property is unverified and probably absent, and building that branch needs a Mac. So on a config dir with no `.credentials.json`, `use` refuses naming the Keychain and pointing here, `save` exits 1 with "nothing to save", and **`session account` still lists the vault with each login's cached headroom**. Nothing here has run on a Mac.

The statusline's autosave calls `<clone>/session account save` whenever the live credentials are newer than the vault entry, and never when the login reads as `unknown`. It is `|| true`-guarded, so a `statusLine` pointing at a clone whose `session` has gone missing silently saves nothing; `session doctor` check 2 catches that.

**A sign-in has a fixed end.** Each credential carries `refreshTokenExpiresAt`, set at `/login`; renewal moves the access token's expiry but never this, and past it Claude Code cannot renew the login, which then stops working until a fresh `/login`. `session account expiry` lists each saved login's end, `ended`, or `unknown` when the entry carries none. With `--notify` it also runs `SESSION_SWITCH_NOTIFY` once two days ahead and once six hours ahead of each end (only the six-hour one for a login first seen inside six hours), recorded in `signin-warned.tsv` by login and end so a fresh `/login` is warned about afresh. Nothing runs it by itself: schedule it, hourly for example, from cron or a timer whose environment carries `CLAUDE_CONFIG_DIR`.

**A live credential that carries no usable access token is never vaulted.** `save` exits 1, writes the reason to stderr and leaves the existing entry byte-identical. The test is `claudeAiOauth.accessToken` alone: a non-empty one vaults whatever else the object holds, `expiresAt` included; an empty, absent or `null` one is refused, whether `expiresAt` reads 0, is absent, or the other six keys are perfectly well-formed. While the live token is blank, `session doctor` prints a `credentials` FAIL: it names the vault entry to restore with `session account use <login>` when that entry carries a token of its own and its sign-in has not ended (below), and otherwise says to re-run `/login`, since a vault entry can itself be blank or past renewal. That restore works on the login still named live: `use` on the live login normally just says it is already on it, but while the live token is blank it reinstalls the saved copy. The refusal writes a `refuse` row to `switch-log.tsv` at most once per login per 15 minutes, and pushes through `SESSION_SWITCH_NOTIFY` once per outage: an outage is a run of that login's refusal rows each within 30 minutes of the one before, and the push goes out on the first row of an outage that has not sent one yet, so an outage a silent row opened is still announced.

**An older state of a login is never saved over a newer one.** `save`, and with it the autosave and the save a swap makes of the login it replaces, compares the live credential with the vault entry of the same name: the sign-in end (`refreshTokenExpiresAt`) first, with ends within a minute of each other counted as one sign-in because renewals of one sign-in record it a second off, then the access token's expiry (`expiresAt`), and refuses (exit 1, the entry byte-identical, nothing rotated into `.history`) when the live one sorts earlier. It exists for the case where a stale writer or a restored backup puts an old credential back under a login whose newer copy is the one still holding a refresh token that works. The refusal writes a `refuse` row with reason `older-credential` and marks the credentials judged, so the status line does not repeat it on every render; the next change to `.credentials.json` is judged afresh. A field either side lacks orders nothing, so a credential without them is saved as before.

**A credential is never vaulted under an identity on another plan.** A swap writes the credential before the identity, so a save between the two would file one login's credential under the other's name. The save reads the identity once and names the entry and stores its profile from that one read. When the credential's `subscriptionType` (`max`, `team`, …) and the identity's `organizationType` (`claude_max`, `claude_team`, …) are both present and disagree, the identity is read from the vaulted entry the naming rule above finds (same email, the credential's plan, the credential's sign-in), and the credential is saved under that entry's name and profile; with none or several such entries the save refuses (exit 1, nothing written), and the status line's autosave retries on every render until the two agree.

### Running sessions after a switch

The token swap reaches every running session on its next request, but a session fetches its claude.ai connectors (Gmail, Calendar, Slack, …) once, when it starts, and each login has its own connector ids. Left alone, a session keeps calling the previous login's, and every connector call fails with `MCP server "claude.ai <name>" session expired` until the session restarts.

So once a swap has been read back, `use` and the [automatic switcher](#automatic-switching) write `<config dir>/.session-login-switch` (never on a refused or failed swap), and the plugin's hooks module, which checks that file every few seconds in each session, runs `/reload-plugins` there when its modification time changes. The session then fetches its connector list again from the live login and moves each connector to the new login's id.

Claude Code draws that command in the transcript with a note for its arguments, one row per switch, above the command's own `Reloaded: …` line:

```
❯ /reload-plugins login switched from a@example.com to b@example.com (5h limit)
  ⎿  Reloaded: N plugins · N skills · N agents · N hooks · N plugin MCP servers · N plugin LSP servers
```

The reason is `session account use` for a manual switch. For an automatic one it is the windows the old login had spent (`5h limit`, `weekly limit`, `Fable limit`, or several, as in `5h, weekly limits`), or `credential rejected` or `credential blank` when its credential was refused or held no token.

- The reload waits until the session is idle, so a turn under way at the switch keeps failing its connector calls until it ends. The module queues it only then: queued during a turn, Claude Code would show it as a pending "Prompt from the session plugin" row under the conversation for as long as the session stays busy. Two switches in one busy stretch reload once, with the later note.
- It is a whole `/reload-plugins`: the session's plugins, skills, agents and hooks are reloaded. Background shells and subagents keep running through it; whether a subagent already running at the switch gets the new connectors is untested.
- A session gets the new login's connectors. One connected at claude.ai only on the previous login stops working in it, and one only the new login has appears, so connecting the same set on every login makes a switch invisible.
- The marker is three lines, `from=<old login>`, `to=<new login>` and `reason=<reason>`, renamed into place so a poll never reads half of it. A marker without them, or one the module cannot read, still reloads, with no note. A session started after the marker was written shows nothing for it.
- It needs the plugin ([Install](#install), step 3). Without it, `/reload-plugins` typed in each session does the same. A session started before the plugin was installed or updated picks the module up at its next start or `/reload-plugins`.

**Earlier thinking stays with the login that wrote it** on Claude Fable 5.2, Sonnet 5.5 and Haiku 5.5 ([preserved thinking](https://platform.claude.com/docs/en/build-with-claude/preserved-thinking)); a Team seat and a personal plan on the same email are two logins for this too. After a switch the API leaves those thinking blocks out of each request, unbilled, and Claude answers without that reasoning. Claude Code says so once in the conversation, as `Claude can't use thinking from another organization`, and says nothing in a subagent. The transcript keeps the blocks, and by that notice a session resumed under the login that wrote them uses them again. Switching back for them moves every session a second time and leaves out the thinking written since. Claude Opus 5.5's thinking is read under every login.

### Automatic switching

```
session account auto [--trigger cap|auth|usage|manual] [--sid SID] [--exclude LOGIN]... [--dry-run [--assume-spent]]
```

One decision, box-wide, taken under `switch.lock` in the data root, about which vaulted login this machine runs on: concurrent invocations produce exactly one swap and the rest report busy. It has two automatic triggers, and no other event reaches it. The status line asks (`--trigger usage`) when a fresh 5-hour figure for the live login reaches 98% or a fresh weekly figure reaches 99%, the points at which those windows count as spent (below), so the box usually moves before any turn dies on the cap (shortly before that it also has the plugin compact large sessions first, [below](#compacting-ahead-of-a-switch)); the decision runs detached, and each session asks when its figures change rather than on every render, never on the first figure after a login switch, which can still be the outgoing login's. On this trigger the box moves only onto a login that serves every model (tier 2, below): the live login, at its spent bar but not yet capped, still serves Fable, so a move onto a login without Fable waits for the cap death, whose wake-up tells a Fable session to continue on another model. The Fable weekly is not in the status line's payload, so a Fable cap, and any cap the status line did not see coming, is met by the other trigger: the `StopFailure` half of the auto-resume pair, where a turn that dies on a usage cap or on an authentication failure reaches a decision before the waiter arms a sleep. Running the verb by hand takes the same decision, recorded with `--trigger manual`. `--sid` names the session the decision is for and is recorded on the row as `sid=`; it changes nothing else.

Four conditions refuse before any network call and before anything is written: `SESSION_AUTO_SWITCH` recorded `off`, `SESSION_AUTO_SWITCH` holding a word that is neither `on` nor `off`, no `.credentials.json` to swap, and fewer than two vaulted logins.

**A switch has to climb a capability ladder.** The 5-hour and weekly windows gate every model; the Fable weekly gates only Fable. So each login sits on one of three rungs, decided by which of its windows are spent: the 5-hour window and the Fable weekly at 98% or more, the weekly at 99% or more. That is close enough to the cap that the box moves off a login before a turn dies there, and not worth moving every session onto (not lower, since a login at 90% of a window still has work in it). The weekly's bar sits a point higher because that window climbs slowly: in the logs these figures were set from, 99% to 100% took at least 4 minutes and a median 36, where the 5-hour window went from 95% to 98% in a median 2.4:

| Tier | Blocked | What that login serves |
|---|---|---|
| 2 | nothing | every model |
| 1 | Fable only | every model except Fable |
| 0 | the 5-hour or the weekly window | nothing, whatever the model |

The box moves only onto a login standing **strictly** higher than the one it is on. Equal tiers never switch, however much more headroom the other login has: percentages alone do not authorise moving every session on the machine, and the ladder is its own hysteresis, because the login just left sits lower by construction.

Unknown windows are read in opposite directions on the two sides, and both directions are deliberate. For a **candidate**, an unreadable 5-hour or weekly window is blocked and an unreadable Fable window caps it at tier 1 — so **a tier-1 target has not necessarily spent its Fable quota**; it may be one nothing could read, which is why the wake-up and the notification state the capability and never a figure. A candidate whose last readable answer from the usage endpoint said outright that it has no 5-hour window, beside a weekly window it carried, is read as a plan with no 5-hour limit and is not blocked on it; a 5-hour figure that is merely missing or unreadable stays unknown. For the **live** login, unknown is not blocked: a live login that is merely unreachable is the network-down case, and reading it as blocked would manufacture a switch out of an unreachable endpoint. A live credential whose access token is empty is not unknown: it is read as blocked on every window, like a rejected one, and its row carries `http=blank`.

Exit codes: **0** switched, **3** held, **4** refused, **5** error. **Never 1** — 1 and 75 are the two locking backends' busy codes, so a caller reads either as "another decision holds the lock" and falls through with no retry and no look at the log, whose newest row describes some earlier decision. A lock file that cannot be **opened** is not busy — busy clears by itself and that does not — so it is reported as a `hold` naming `lock-unopenable` rather than passed back as the backend's own code, which nothing branched on. Every outcome prints the same six lines, then `live=` where the login is known:

```
ev=switch|hold|refuse|fail|dry-run
from=<login>|-
to=<login>|-
reason=<word>
tier=<the tier the box lands on: 0|1|2|->
next_eligible_at=<epoch>|-
live=<login>
```

`live=` is the login the box is on once the decision is over: the target after a `switch`, otherwise the login the decision found. There is no `live=` line when that login is not known: a refusal that read nothing (`off`, `bad-mode`, `no-credentials`) or an argument error, a live login whose identity cannot be read (`from=unknown`) unless the decision switched away from it, and a `fail` with reason `swap-not-observed`, after which the identity file names a login the credential file may not hold. A `--dry-run`'s table, below, has a `live=` row of its own above these lines; the one that holds only a login name, last, is this line.

`--dry-run` prints a table above those lines — a `live=` row and one `cand=` row per login the decision is choosing among, each as `<login>/<tier>/probe|frozen/<5h>/<wk>/<fb>` — and sends no notification and swaps nothing. Like `session account list`, it refreshes the per-login caches it reads. The rows are not in rank order and the winner is named by `to=`, not by its position; a vault entry the screening below rejected has no row at all, which is the thing to know when asking why it will not move to one particular login. Its `ev=` reads `dry-run` and it exits 3, like any hold. The one file it does create is `switch.lock`, because taking the mutex is what serialises it against a real decision. With `--assume-spent` (a dry run only; without `--dry-run` it is an argument error, `bad-option`, exit 5) the live login is ranked as if its 5-hour and weekly windows were spent, so with `--trigger cap` `to=` names the login a cap death would move the box to, or `-` when none stands higher; with `--trigger usage` only a login serving every model is named. The cooldown neither holds that question nor starts one, and it takes no lock, so it never makes a real decision read busy.

**`--exclude LOGIN`**, repeatable, names logins that one decision keeps the box off; nothing persists, so a later decision without it (the status line's, a cap death's) may move the box onto them again. Matching is on the whole login name as `session account` prints it, so `<email>+<org slug>` and `<email>` are two logins, and a name that matches no saved login is ignored. A saved login that is excluded is never a target: it is not screened, probed or ranked, so it has no row in a dry run's table and its token is never sent. The live login is probed whether or not it is excluded. When the live login is not excluded, the decision is the one taken with the excluded logins left out of the candidates, the cooldown included; the `too-few-logins` refusal still counts every saved login. When the live login is excluded, the decision leaves it: it moves to the best other login with room (tier 1 or 2, ranked as above) though that login stands no higher than the live one, `reason=left-excluded` on the row and in the output, and the cooldown does not hold it; a switch's marker gives `login excluded` as the reason a running session is shown, unless the credential was refused or blank. With no login to move to it holds, and an exit 3 with the excluded login still live carries one of `live-excluded-no-room`, `not-writable` or `lock-unopenable`: the first when no other login can be moved to (on the `usage` trigger a move still goes only onto a login serving every model), `next_eligible_at` then naming when one would have room, the other two when the data root or the lock file stops the decision. A dry run answers the same questions under `ev=dry-run`, with the reasons `left-excluded` and `live-excluded-no-room`. A `--exclude` followed by nothing, an empty word or another option is an argument error (`bad-option`, exit 5), and every row of a decision that had exclusions carries them as `excl=` in its detail, comma-joined.

**A hold is a decision that ran and moved nothing**, and past the cooldown gate it leaves a row like any other outcome. Every such hold carries `next_eligible=`, the earliest epoch at which any rejected candidate would climb above the live login's tier; only a candidate that probed `good` can contribute one, because the frozen path renders countdowns and drops Fable's reset outright, so the value is `-` when none did — as it also is on a `live-clean` hold, which never looks.

`cooldown` means a decision ran within 900 s. That window is measured against the newest row this verb itself wrote, which is why neither a refusal of a save nor an earlier cooldown hold starts the clock: refusals arrive one per login per cooldown through exactly the outage the feature exists for, and counting a cooldown hold would slide the window forward on every retry and end it never. A switch — or a swap that wrote the identity file before the credential check failed — puts that target on a 600 s probation that bypasses the cooldown, so a second death on the login just moved to re-decides at once rather than waiting a quarter hour out. A hold on the `usage` trigger starts the clock for that trigger alone: a cap or authentication death after one decides at once, because a session has stopped since, and so does a manual run. The cooldown also belongs to the login that decision left live (a switch's target, the login a hold stayed on): once another login is live, after a `session account use` or a `/login`, the next decision runs at once.

**Each login is probed with the token that serves it**, against the same `GET https://api.anthropic.com/api/oauth/usage` the `FABLE` column uses. The live login goes first, with the live `.credentials.json`, since that is the token actually serving requests; the candidates follow in parallel, 5 s each. A vault entry is screened out before any token of its own is sent when it carries no usable access token, when its `expiresAt` reads 0, when its sign-in has ended (both `expiresAt` and `refreshTokenExpiresAt` are past, so Claude Code cannot renew it and the login needs a fresh `/login`; an absent `refreshTokenExpiresAt` never counts as ended), when it is the live account in the live organisation filed under another name (same `emailAddress` and `organizationUuid`: the same seat, so the same limits, and usually an older copy of the live credential, whose refresh token has since been spent), or when its access token is the one already live. Such an entry is silently not a candidate: `session doctor`'s `switcher` line counts how many vault entries carry a token at all, and its `vault` line names an entry holding the **installed** access token under another login's name, which a half-finished swap leaves behind. While that entry stands, every decision holds on no candidate; the line names the file and the `session account use` that ends it. The probe's state decides whether a login's figures are fresh or frozen, and is classified on the HTTP status alone:

| State | What happened |
|---|---|
| `good` | 200 with at least one readable window. The only state that supplies reset epochs, and the one that refreshes `fable.<login>.json` and `usage.<login>.json` |
| `dead` | **401 or 403 only** — the credential was rejected |
| `unreachable` | 429, 408, 5xx, anything else, or curl failing. A 429 is a 4xx and must never read as `dead`: this endpoint's rate bucket is selected by User-Agent, so a throttle read as a rejection would mark healthy logins dead |
| `noshape` | 200 that no window could be read from. The body is kept as `probe-body.<login>.json`, and a later `good` probe of that login deletes it, so the file always describes the *last* unreadable response |
| `lapsed` | the access token expires within 60 s, or the entry carries none. Nothing was sent, so nothing is known — `dead` would claim the endpoint rejected a token it never saw |
| `nocurl` | no `curl` on `PATH` |

A candidate the endpoint answered `dead` for is never ranked on its cached figures — a credential just rejected can look excellent in a cache, and that is exactly how a dead one goes live. A live login answered `dead`, or whose access token is empty (`http=blank`), is read as blocked on every window, which is the authentication-failure path. Every other non-`good` state falls back to that login's frozen figures.

**Announcing the move.** `SESSION_SWITCH_NOTIFY`, when it names an executable, is run with one argument — for a switch, a sentence naming both logins and what the new one serves — on a switch and on the first blank-credential refusal of an outage, never on a hold: holds are the normal outcome, several a day in a Fable-capped week. It runs detached and only after the decision lock is released, so a notifier that hangs delays nothing and blocks no later decision.

**A blank credential met while switching is recorded, not pushed.** The statusline's autosave, where nobody is watching, pushes its refusal once per outage; the save a swap makes of the login being replaced — on `session account use` as on an automatic decision — writes the row and sends nothing, and on `use` that row is the whole record. The row starts the refusal's 900 s cooldown either way, so an autosave refusing the same login inside it writes nothing and sends nothing.

**Why the box moved.** Every decision past the cooldown gate leaves one row in `switch-log.tsv` under the data root (`session doctor` prints the resolved root), and that file is never pruned, so a switch months old still has its row: both logins, the trigger, the reason, every login's figures at that moment, and `tier=` in the detail bag. The schema is under [TSV schemas](#tsv-schemas). `session doctor`'s `switcher` line prints the newest decision beside the newest cap death, so a cap death with no decision beside it reads as a gap rather than as a hold.

**Turning it off, in order.** `uninstall.sh` is *not* the lever — it removes the rewake entry and takes auto-resume with it.

1. Append `SESSION_AUTO_SWITCH=off` to `<config dir>/session.conf`. The conf is read on every invocation and each decision is a fresh child, so the next cap death and the status line's next render already see it; nothing restarts. A re-run of the installer keeps the line; deleting it is what puts the machine back.
2. To take the code out as well, `git checkout <sha> -- session lib/account.sh statusline.sh` in the clone. The hook command is an absolute path resolved at exec time, so every running session picks that up within seconds too.

Write that line with your own editor, never with `sudo`: it changes the file's owner, the lib then skips the **whole** conf rather than the offending line, and the switcher stays armed while every other recorded value — `SESSION_DATA_DIR` first among them — silently reverts to its default. `session doctor` check 3 is what names a conf the lib is skipping.

**A quiet week is not a fault.** In a week where every login's Fable quota is spent, every login sits at tier 1 or below, nothing climbs, and every decision holds — the policy working, not an install that is broken. The authentication trigger is the one that moves the box out of a blank-credential outage.

**On macOS the decision refuses**, naming the Keychain, for the same reason `use` does: there is no `.credentials.json` to swap. Without `curl` a decision still runs, on the frozen figures in the per-login caches.

### Compacting ahead of a switch

After a switch, every session whose prompt cache is warm rewrites its whole context into the new login's cache on its next request. So when the live login nears the end of a window, the plugin compacts the large sessions first, while they are still cached on the old login.

- **When it is asked.** A fresh figure for the live login at 95% or more of the 5-hour window, or at 98% or more of the weekly, and short of that window's decision figure (98% for the 5-hour window, 99% for the weekly), with `SESSION_AUTO_SWITCH` and `SESSION_PRE_SWITCH_COMPACT` not `off`. The weekly window is asked later because it fills slowly: from 95% the compaction would finish long before the switch. The ask runs `session account auto --dry-run --assume-spent --trigger cap`, and writes the marker when it names a login the box would move to. That includes a login serving everything but Fable, which the box moves onto at the cap death, not before it. When it names none, a saved login whose sign-in has ended (`out` in `session account`) counts instead, because a `/login` to it moves the box as a switch does. It counts unless its last known figures show its 5-hour or weekly window still spent, or it is an older sign-in of the seat the box is on. With neither there is no marker. At most one ask per 15 minutes box-wide, and none while the marker already names this login and window.
- **The marker** is `<config dir>/.session-switch-soon`, three lines: `login=<the live login>`, `to=<the login the box would move to, or the signed-out one a /login would bring back>` and `reset=<the epoch second the window that crossed resets>`. The marker names one login and one window: with both windows past their figures it follows the 5-hour one, and goes back to the weekly one when that resets. Once the live login is no longer the one it names, the next status-line render of any session removes it, which is how a `/login` that moved the box cancels it. `SESSION_PRE_SWITCH_COMPACT=off` is the kill switch: no marker is written, and the next status-line render of any session removes one left from before, which cancels it in every session within a few seconds. `SESSION_AUTO_SWITCH=off` does both too, and removing the file by hand cancels it the same way.
- **What a session does.** Each interactive session compacts once for a marker written while it runs, when its context holds 200,000 tokens or more and its prompt cache is warm: a turn is running, or the last one ended under an hour ago (the 1-hour prompt-cache lifetime). A session that qualifies when the marker is written does so within a few seconds; one that does not keeps the marker and compacts when it qualifies later, if that is before the window resets or the box switches. An idle session compacts at once. One in the middle of a turn stops at its next model request, compacts when the turn has ended, and continues by itself from a prompt saying the turn was paused to compact the conversation ahead of a login switch. Subagents and headless (`-p`) runs are left alone, as is a session that stays under 200,000 tokens or idle. A compaction that fails or that a hook vetoes is shown in the session and not tried again for that marker.
- **When it does not.** A marker whose window has reset, or one the box has already switched past (`.session-login-switch` newer than it), compacts nothing: compacting then would read the whole context uncached on the new login. Nor does a marker that has been removed. A session started after the marker was written ignores it, and so does a session that has [switched automatic compaction off](#switching-automatic-compaction-off-for-one-session): the marker stays pending, and the session compacts for it if the switch is turned back on before the window resets.
- It needs the plugin ([Install](#install), step 3).

## Compacting a closed session

A session that holds a large context and is closed before Claude Code's own idle compaction reaches it costs its whole context in cache writes when it is reopened after its prompt cache has expired. So the session is compacted in the background while the cache is still warm, and nothing is left for anyone to watch.

- **What qualifies.** An interactive session (`CLAUDE_CODE_ENTRYPOINT=cli` in the hook's environment) that ends with the `SessionEnd` reason `prompt_input_exit` (`/exit`, ctrl+c, ctrl+d) or `other` (its window or process closed), and whose last request carried 200,000 tokens or more (input and cache; the output is not counted). Not for the reasons `clear`, `resume` and `logout`, nor for a headless (`claude -p`) run or any other non-interactive session. It needs `perl`, which the platform check already requires.
- **When.** 50 minutes after the session's **last request was sent** (the time Claude Code records for the request, not the end of its answer, which can be minutes later), not after the close: a session idle for 40 minutes and then closed is compacted 10 minutes later, one closed 51 minutes after its last request at once, and one closed more than 57 minutes after it is left alone, because the compaction would read the whole context uncached, which costs several times as much. These figures assume the 1-hour prompt cache (Claude Code's `promptCacheTtl` of `1h`), as the plugin's do for [the compaction ahead of a switch](#compacting-ahead-of-a-switch). Where the session's requests asked for another lifetime (a cache marker with no `ttl` asks for the default 5 minutes) it is skipped at the close with the reason `cache lifetime <value>`; a transcript that records no request rows says nothing about it and is compacted.
- **What cancels it.** Checked when the compaction is due, not before: the session is open again in any process (Claude Code's presence registry, `<config dir>/sessions/`), or has had a request since the close; the box's live login is not the one at the close, or the box switched login after the session's last request (`<config dir>/.session-login-switch` is newer than it), since the cache is the old login's; the session's last event is already a compaction; its launch folder no longer exists (a worktree's can be removed at the close); there is no `claude` on the hook's `PATH`; `SESSION_CLOSE_COMPACT` is `off`; or the session has [switched automatic compaction off](#switching-automatic-compaction-off-for-one-session). A newer close of the same session replaces the waiter of an older one.
- **If the session is reopened while it runs,** the run is stopped: the transcript gets no compaction and the session resumes as it was. A run is also stopped after 10 minutes.
- **The run** is `claude -p --resume <id> --model <the model of the session's last request> --output-format json /compact`, started in the session's **launch folder** (found from the folder the transcript is filed under, since the hook's own folder follows every `cd`). Run from another folder, the resumed session no longer matches the cached prefix and the run reads little from the cache. While it runs it is listed in `session peers` under the session's id. The run is a full `claude` start, so the user's other hooks (SessionStart, PreCompact, PostCompact, SubagentStop, SessionEnd), plugins and MCP servers run for it as for any session; only this tool's own hooks are held back (next item).
- **What reopening shows.** The summary replaces the conversation: `claude --resume` loads the compacted context, a fraction of the size, and the earlier messages are in the transcript file only.
- **It leaves the logs as they were.** The run sets `SESSION_CLOSE_COMPACT_RUN=1`, and with it set every hook entry of `session` exits at once: no turn, compaction, subagent, gate or session-end row reaches the turn log, so `session time` is unchanged, and no second waiter starts. The run renders no status line, so its spend is in no `session usage` figure; the log row has its cost.
- **The log** is `close-compact-log.tsv` in the data root ([schema](#tsv-schemas)), one row for each close that qualifies (see What qualifies) and is not replaced by a newer close of the same session, so what the feature did and what it cost can be read there. `cost` is what the run itself spent: the run reports the session's whole cost so far, and the part the transcript recorded before is subtracted.
- **The switch** is `SESSION_CLOSE_COMPACT=off` in `session.conf` (default `on`); `session doctor` check 12 reports it. Write it with your own editor, never `sudo`, for the reason given under [Configuration](#configuration).

## Reboot and resume

`session reboot` snapshots every live interactive session to the resume queue and reboots (`sudo systemctl reboot`, or `sudo shutdown -r now` where there is no systemctl); `session resume` reopens one tmux window per snapshotted session and clears the queue. `--scan [HOURS]` is the recovery path when no snapshot was taken, reading the transcript store instead. `session reboot -n` writes and prints the snapshot without rebooting, so a shutdown started some other way still comes back with its sessions; `session resume -n` prints what it would reopen and leaves the queue alone.

Both **refuse with a message naming tmux** when tmux is absent. `session peers` works without tmux (it reads Claude Code's presence registry), and the tmux forms of `--focus-mark` are silent no-ops.

`SESSION_TMUX_MAIN_GUARD`, when set to an executable, runs before `resume` opens windows: a host's own pre-resume check. Running `session resume` automatically at boot needs a service unit, which is the host's business and not this installer's.

A boot unit that runs `session resume` must start it in a scope of its own: at boot `resume` is what starts the tmux server, and systemd kills a oneshot unit's leftover processes when it exits, taking every reopened window with it. Use `systemd-run --user --scope … session resume`, which needs the user manager running at boot (lingering) and, from a system unit, `XDG_RUNTIME_DIR=/run/user/<uid>` set. The tmux server `resume` starts keeps the umask `resume` was run under, not the 077 the CLI uses for its own files, so the sessions reopened in it create files with that umask.

## Auto-resume: `--rewake-waiter`

One `asyncRewake` entry, on `StopFailure`, armed by default. When a turn dies on a usage cap, the entry becomes a waiter that wakes the session when the window resets or the login switches; a turn that dies on an authentication failure gets a waiter with no reset to wait for, which watches the credential instead (below). Nothing is injected into a session before a cap bites, and no hook reads usage at a prompt. **Its exit 2 is the wake signal**, delivered through the task-notification channel. `--no-rewake` opts out; `uninstall.sh` removes it. A `UserPromptSubmit --rewake-waiter` entry in `settings.json` does nothing: the command exits at once on any event but `StopFailure`. `install.sh` removes it.

**Claude Code's usage-limit menu would hold the wake-up.** When a turn dies on a limit whose reset is more than a day out (the weekly one, in practice), Claude Code continues nothing by itself and opens its `/rate-limit-options` menu instead, and while that menu is open the session receives nothing that was queued for it: neither the waiter's wake-up nor the plugin's `/reload-plugins` after a switch. So while the `StopFailure` waiter entry is wired, the plugin's hooks module declines that automatic open: the menu does not appear, a line says so, and the wake-up goes through. Typing `/rate-limit-options` opens the menu, straight after a death by typing it a second time. Without the plugin, press Esc on the menu to let the wake-up through; without the waiter entry the menu is left alone, since its own "continue automatically" choice is then the only wake-up there is. Observed on Claude Code 2.1.302.

**Only the wake-up itself writes to that entry's stderr**, because exit 2 hands stderr to the model as a message. So an argument the waiter does not know exits 0 there silently and arms nothing, and no setting can make it refuse: the guard specs are checked only by the commands that read them (`--guard`, `--wait guard`, the overview and `--json`), so a typo there leaves auto-resume armed.

**The version gate fails closed.** The entry is armed only when `claude --version` reports at least 2.1.233, the build the backgrounding behaviour was verified against, compared as dot-separated integer tuples rather than as strings (`2.1.99` is older than `2.1.233`). Below it, and **when there is no `claude` on `PATH` at all**, the entry is refused with a remedy rather than armed blind — a harness that does not background an async hook would run the waiter synchronously, holding the session there until the window reset. An armed entry already in `settings.json` is left as it is, and the lifecycle entries still land in every refusal case. A teammate installing from a shell where `claude` is not on `PATH` will hit this; the remedy is to fix `PATH` or pass `--no-rewake`.

**The entry's `timeout` is not enforced** — an `asyncRewake` entry is backgrounded and runs to completion — so **anything in the waiter that can block is bounded inside the script**, by its own sleep arithmetic and guards.

**`rewakeMessage` and `rewakeSummary` are undocumented-but-observed fields.** They are embedded as literals in `install.sh` and match what live entries carried when they were observed. Re-verify them after a Claude Code upgrade.

**A cap or authentication death decides before it sleeps.** On `StopFailure` the entry first runs `session account auto` — see [Automatic switching](#automatic-switching) — above everything else: above the arming below, which exits outright when the cache names no future reset, and above the one-waiter-per-session dedup. Every spawn reaches that decision rather than only the one that becomes the waiter, so a session whose waiter is already asleep can still rescue the box; the lock and the cooldown reduce the fan-in to one real decision, and a spawn that finds the lock busy falls through to the ordinary waiter with no retry. If the box moved, the deciding session is woken at once with a message naming both logins, and the sessions that were already asleep are woken by the same config-directory check that already picks up a manual `session account use` — within a second or two where `inotifywait` exists, within fifteen where it does not. That message says what the new login serves: on a move to a tier-1 login it says so in a sentence, because a resumed subagent keeps the model it died on, and a Fable session told only that the cap is gone would retry on Fable and die on the same cap again. An **authentication** death that does not switch has no reset to sleep to. If its decision found the live login answering again, the session is woken at once. Otherwise its waiter wakes the session when another login is installed (a later decision, one that was in flight when this one found the lock busy, or `session account use`) or, for a rejected credential, when the same login gets a new token (a fresh `/login`, a renewal); a billing problem, an account on hold or an organisation refusing the login is mended elsewhere, so only a switch wakes those. The waiter leaves without waking anyone at the session's next prompt (`--hook` removes its pidfile) or after a day, and a later cap death in the session takes its place, as an authentication death takes the place of a waiter sleeping to a reset. A **cap** death that does not switch falls through to the target selection below.

**Which reset the waiter sleeps to, when a cap death is all it has to go on.** A window at 90% or more counts as the one that killed the turn. With neither generic window there, the cache cannot say which cap killed the turn, so the target is chosen in three steps. The live login's Fable weekly window comes first: if `fable.<login>.json` puts it at 90% or more with its reset more than a minute out, that reset is the target and the wake-up names the Fable window. Otherwise whichever generic reset is still ahead — the 5-hour one first, the weekly otherwise. No future reset anywhere and the waiter does not arm at all, which is what a login with no usage cache yet gets from a cap death; its decision, and an authentication death's waiter, need no cache.

The Fable step is there because that window gates only Fable and no generic reset lifts it: a waiter armed on the 5-hour reset after a Fable cap wakes, retries and dies again. Its reach is bounded by where the figure comes from. Three things write that file — `session account list`, `session account use`, and every decision whose live probe comes back `good` — and the statusline's autosave is not one of them. On this path the decision has just run, so the figure is current whenever that probe answered `good`; the retarget falls back to a stale one only where the decision never probed at all, which is a refusal, an error, a cooldown hold or a busy lock. A stale *low* figure suppresses the retarget and the waiter behaves exactly as it would with no file at all; a stale *high* one is still true, because Fable rises only while its login is live and otherwise resets weekly. The arming step itself fetches nothing, deliberately: past the decision, a slow endpoint must never stand between a capped session and its wake. What remains is the weekly fall-through — a `rate_limit` death with a stale 5-hour reset and no spent Fable window genuinely can be the weekly cap, and sleeping to a reset up to seven days out is the one path where the waiter can outlive its usefulness by days.

**A hold can shorten that sleep, and waking early is not a reset.** A hold that found no candidate names `next_eligible_at`, the time its best rejected candidate would climb above the live login, and the waiter sleeps to that instead when it is further out than the decision cooldown and nearer than the target. Below the cooldown it is refused rather than clamped: a re-decision taken before the hold that named it has aged out can only hold on the cooldown again, so waking there buys a subprocess and an audit row and nothing else. Waking early, the waiter re-decides **once** — on a switch it wakes the session with the switch message, otherwise it goes back to sleep on its **original** target, and its eventual wake-up still names the window that target came from. The loop's "the window has reset" message belongs to the target alone, and no early wake may take it.

## Platform support

Everything has run on Linux. The CLI and the statusline are written for macOS too — bash 3.2, BSD `date` and `stat`, no `/proc`, no `flock(1)` — but the macOS branches have not run on a Mac.

- **Dates.** Day boundaries go through perl, so 23- and 25-hour DST days come out right. Where a DST transition falls at midnight, that local midnight does not exist and the libc picks the direction (glibc forward, musl back), so on a musl host `session time --date <that day>` starts an hour early in those zones.
- **`--date` accepts** `YYYY-MM-DD` and `yesterday`. Free text (`3 days ago`) is passed to GNU `date` where it exists and **refused with the list of accepted shapes** elsewhere, rather than answered with a wrong day.
- **`session time` refuses a day it cannot resolve** (no perl, say) rather than reporting the whole log as today.
- **Process inspection** reads `/proc` where it exists and falls back to `ps`. On a Mac where that cannot see the session's ancestor, `session whoami` refuses cleanly unless `CLAUDE_CODE_SESSION_ID` is set.
- **Locking** uses `flock(1)` where it exists and perl otherwise. On the perl path (macOS), a `switch.lock` this user cannot write makes `session account auto` hold with `lock-unopenable` rather than decide.
- **`curl` is optional**, used only by `session account`: to fetch the `FABLE` column, and to probe each login's windows for an automatic switch. Without it every login lists its last fetched figure, or `n/a`, and a decision still runs — on those frozen figures rather than on what the endpoint says now.
- **Borrowing a login** needs file logins (`session borrow on` refuses a primary folder whose login is in the macOS Keychain) and a launcher that makes the borrow links, which is the machine's own: nothing here creates one ([Borrowing the primary folder's login](#borrowing-the-primary-folders-login)).
- **The statusline requires `jq`**, and so does the installer.

## Tests

```
bash tests/run.sh             # every suite, side by side
bash tests/run.sh --serial    # one after another, each line as it happens
```

Five suites, run with this machine's bash. They run at once, after `plugin.test.sh` has run alone, and each one's output is printed whole, in alphabetical order; the summary at the end says which passed. The session, statusline and install suites also run their own sections side by side, twice as many at a time as the machine has CPUs: `SESSION_TEST_JOBS=N` sets that number and `1` runs the sections in file order. `--serial` implies `SESSION_TEST_JOBS=1`. `plugin.test.sh` validates the plugin and runs the hooks module's own tests through `claude plugin test`, so it skips where there is no `claude` on `PATH`. That the scripts stay bash 3.2 clean is checked by a lint in the suite, not by a second shell. `CLAUDE.md` has the rest.

## Removal

```
uninstall.sh [--bindir DIR] [--name NAME]
```

Removes every hook entry of this CLI's shape (another clone's included), the `statusLine` when it is ours, and the symlink when the name resolves to this clone; when nothing of ours is at `--bindir` it also checks what the name resolves to on `PATH`. A foreign `statusLine`, a symlink pointing elsewhere and every other setting are left as they are, and a second run changes nothing.

**The data root and `session.conf` stay.** The data root is your recorded history (the `rm -rf` line is printed, not run), and `session.conf` describes the machine, which a reinstall wants.
