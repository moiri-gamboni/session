#!/usr/bin/env bash
# Status line for Claude Code TUI
# Receives JSON on stdin, outputs a single line

# Every path, the umask and the platform layer come from the lib beside this
# script. The walk resolves a symlinked entry point (the usual install puts one
# on PATH) without readlink -f, which is GNU-only. This runs BEFORE stderr is
# closed below, so a broken install says so instead of rendering a line off
# defaults that point at the wrong store.
# CDPATH is cleared first: an exported one makes `cd` resolve a relative
# directory operand against it and PRINT the directory it chose, which would
# make SESSION_HOME a two-line value naming someone else's tree. The bound is
# realpath_of's, for the same reason it has one — a symlink cycle otherwise
# spins here forking four processes an iteration, with nothing ever printed.
CDPATH=
_src="${BASH_SOURCE[0]}"
_n=0
while [ -L "$_src" ] && [ "$_n" -lt 40 ]; do
  _dir=$(cd -P "$(dirname "$_src")" && pwd)
  _src=$(ls -ld "$_src" | sed 's/.*-> //')
  case "$_src" in /*) ;; *) _src="$_dir/$_src";; esac
  _n=$(( _n + 1 ))
done
SESSION_HOME=$(cd -P "$(dirname "$_src")" && pwd)
. "$SESSION_HOME/lib/common.sh" || { echo "statusline: cannot read $SESSION_HOME/lib/common.sh" >&2; exit 1; }

exec 2>/dev/null
input=$(cat)

# Persist the stdin payload for the on-demand `usage` reader.
# The cache is shared across ALL sessions OF THE SAME ACCOUNT — rate-limit
# windows are per-login, so the store is keyed by the login NAME read from the
# session's config dir: the email, plus +<org slug> for a Team or Enterprise
# seat (lib: session_login_read; multi-account via `session account`: one live login;
# the payload itself carries no account field, but the hook inherits the
# session's CLAUDE_CONFIG_DIR). Which account the payload's rate_limits belong
# to is decided by the sidecar attribution below, not by that email alone.
_u="$SESSION_DATA"
# The render creates the data root when nothing else has, so it is the one that
# has to set the root's posture: 700 comes from the lib's umask, and the
# .gitignore keeps a store that lands inside a tracked config dir out of a
# commit. The second guard is on the FILE, not the directory — the rewake
# waiter, the compaction hold and the resume queue create the root without
# writing one, and a directory-keyed guard would then never fire again. `-s`
# rather than the installer's content comparison because this runs every ten
# seconds and a `cat` per render buys nothing: a populated .gitignore someone
# put there is theirs.
[ -d "$_u" ] || mkdir -p "$_u"
[ -s "$_u/.gitignore" ] || printf '*\n' > "$_u/.gitignore"
_cfg="$SESSION_CFG"
_acct=$(session_login)
_cache=$(session_cache_path)

# Credential autosave (`session account`): copy the live login into the vault
# whenever .credentials.json has moved since the vault entry was written. This
# is what makes a bare `/login` non-destructive — the login being REPLACED was
# already captured while it was live, so it stays switchable back to. Guarded
# on mtime so the common render costs two stats and nothing else; the vault
# write itself rotates the old copy into .history/ rather than overwriting.
_vault="$SESSION_ACCOUNTS_DIR"
if [ "$_acct" != unknown ] && [ -s "$_cfg/.credentials.json" ]; then
  _vf="$_vault/$_acct.json"
  if [ ! -e "$_vf" ] || [ "$_cfg/.credentials.json" -nt "$_vf" ]; then
    "$SESSION_HOME/session" account save >/dev/null 2>&1 || true
  fi
fi
_now=$(now_epoch)
_intonly() { local v="${1%%.*}"; case "$v" in ''|*[!0-9]*) printf 0 ;; *) printf '%s' "$v" ;; esac; }
# "-" sentinel for missing string fields (session_id, model, prompt_id): an
# empty field would be eaten by `read` under IFS=tab (tab is IFS whitespace,
# and consecutive tabs merge), shifting fields; numerics all have // defaults
IFS=$'\t' read -r _sid _cost _f5 _w7 _new_fr _new_wr _dur _apidur \
                 _otok _itok _ctx _crd _ccr _cin _cout _ladd _lrm _model _pid _win _proj _cwd < <(
  jq -r '[(.session_id//"-"),(.cost.total_cost_usd//0),
          (.rate_limits.five_hour.used_percentage//-1),
          (.rate_limits.seven_day.used_percentage//-1),
          ((.rate_limits.five_hour.resets_at//0)|floor),
          ((.rate_limits.seven_day.resets_at//0)|floor),
          ((.cost.total_duration_ms//0)|floor),
          ((.cost.total_api_duration_ms//0)|floor),
          (.context_window.total_output_tokens//0),
          (.context_window.total_input_tokens//0),
          (.context_window.used_percentage//-1),
          (.context_window.current_usage.cache_read_input_tokens//0),
          (.context_window.current_usage.cache_creation_input_tokens//0),
          (.context_window.current_usage.input_tokens//0),
          (.context_window.current_usage.output_tokens//0),
          (.cost.total_lines_added//0),
          (.cost.total_lines_removed//0),
          (.model.id//"-"),
          (.prompt_id//"-"),
          (.context_window.context_window_size//0),
          (.workspace.project_dir//.cwd//"-"),
          (.cwd//.workspace.current_dir//"-")]|@tsv' <<<"$input")
_new_fr=$(_intonly "$_new_fr"); _new_wr=$(_intonly "$_new_wr")
# Attribution: the payload's rate_limits belong to whichever account served this
# SESSION's last API response — not necessarily the login now in .claude.json.
# `session account use` (or /login) flips the email instantly, but a session's
# payload keeps replaying the outgoing account's windows until its next request
# completes; keying the write on the email alone let a switch poison the
# incoming login's cache with the outgoing one's data (2026-08-05: wk 91%
# written under a 3% account, and the old resets_at-monotonic guard — built for
# idle sessions replaying elapsed windows — then rejected every genuine write
# for days because the foreign weekly reset later). A per-session sidecar holds
# the last-seen window tuple + the login that owned it: a CHANGED tuple proves
# a response just arrived under the current login (only responses move
# rate_limits, and resets_at collisions across accounts don't happen — 5h
# windows are usage-anchored), so only those renders write the cache. Unchanged
# tuples never write, which retires the old guard: its stale-idle-clobber case
# can no longer occur, and within one account a changed tuple is always the
# newest data there is.
#   The sidecar is keyed per payload STREAM — (sid, pane) — not per session:
# one session id can be live in two processes at once (`claude -r` of a
# still-running session), each replaying a different frozen payload. Under a
# shared sidecar the tuple alternates every render, every alternation passes
# the changed-tuple test, and both stale payloads get stamped with the live
# login (2026-08-26: team shown 5h 19% while really capped at 100%). TMUX_PANE
# is process-stable and distinct across processes (same inheritance as the
# pane map below); outside tmux the key stays the bare sid.
_snapdir="$SESSION_SNAPDIR"
[ -d "$_snapdir" ] || mkdir -p "$_snapdir"
_owner=""; _fresh=0
if [ -n "$_sid" ] && [ "$_sid" != "-" ]; then
  _pane="${TMUX_PANE:-}"; _pane=${_pane//[!0-9A-Za-z]/}
  _lim="$_snapdir/$_sid${_pane:+.p$_pane}.limits"
  _tuple="$_f5 $_w7 $_new_fr $_new_wr"
  if [ -s "$_lim" ]; then
    IFS=$'\t' read -r _p_tuple _p_owner < "$_lim"
    if [ "$_tuple" = "$_p_tuple" ]; then
      _owner="$_p_owner"
    else
      _owner="$_acct"; _fresh=1
      printf '%s\t%s\n' "$_tuple" "$_acct" > "$_lim"
    fi
  else
    # first sighting: the tuple's owner is unknowable (a fresh session's first
    # render can already carry another account's windows) — record it unowned;
    # the session's next response flips it to the live login.
    printf '%s\t%s\n' "$_tuple" "-" > "$_lim"
  fi
fi
_old_f5=-1; _old_w7=-1; _old_fr=0; _old_wr=0
if [ -s "$_cache" ]; then
  IFS=$'\t' read -r _old_f5 _old_w7 _old_fr _old_wr < <(
    jq -r '[(.rate_limits.five_hour.used_percentage//-1),
            (.rate_limits.seven_day.used_percentage//-1),
            ((.rate_limits.five_hour.resets_at//0)|floor),
            ((.rate_limits.seven_day.resets_at//0)|floor)]|@tsv' "$_cache")
  _old_fr=$(_intonly "$_old_fr"); _old_wr=$(_intonly "$_old_wr")
fi
if [ "$_fresh" = 1 ] && { [ "$_new_fr" -gt "$_now" ] || [ "$_new_wr" -gt "$_now" ]; }; then
  # Only what a reader reads back: the two window blocks, the model name, and
  # the Claude Code version `session doctor` reports. The payload also carries
  # cwd, transcript_path, workspace.repo and the prompt id — none of it read by
  # anything, all of it durable on disk once written, so it is dropped here
  # rather than stored against a use nobody has. So is the context window: this
  # cache is the login's, written by whichever of its sessions last saw the
  # windows move; a session's own is published below as sessions/<sid>.ctx.
  # Written through a temp file in the same directory, so a reader never sees a
  # half-written cache — and named per process, because every render of one
  # login writes this same cache and renders overlap (several sessions on one
  # login answering within a second, each re-rendering every ~10s). Under a
  # shared name the second `>` truncates
  # the first writer's temp, the shorter write lands over the longer one, and
  # the longer one's tail survives past the shorter's end: a complete JSON line
  # followed by a stray `"}`, which is what left a non-live login's cache
  # unparseable for a day (2026-09-14; only a render on that login rewrites it).
  # The lib's prune carries the same rule for the same reason.
  jq -c '{rate_limits, model, version}' <<<"$input" > "$_cache.tmp.$$" \
    && mv -f "$_cache.tmp.$$" "$_cache"
elif [ "$_owner" = "$_acct" ] && [ -s "$_cache" ] \
     && [ "$_f5" = "$_old_f5" ] && [ "$_w7" = "$_old_w7" ] \
     && [ "$_new_fr" = "$_old_fr" ] && [ "$_new_wr" = "$_old_wr" ]; then
  # same data, same owner: refresh the cache's age (mtime feeds the account
  # list's AGE column and `session --compact`'s staleness note) without
  # rewriting content
  touch "$_cache"
fi

# Switch before the cap (`session account auto`, lib/account.sh §6): a fresh
# figure for the live login at its window's spent bar (ACCT_SPENT_5H_PCT,
# ACCT_SPENT_WEEK_PCT) asks for a decision, so the box moves while every session
# is still running rather than after a turn has died on the cap. Only a fresh
# figure asks, and only when the figure it replaced was this login's too: the
# first response after a switch can still carry the outgoing login's windows,
# which a decision would then be asked to act on. A session's figures are fresh
# only when one of its windows moved, so it asks per change of its figures, not
# per render; the decision's own cooldown bounds what those asks cost.
# Detached, with every stream closed, because the decision probes each login
# for up to 5 s and nothing here reads its outcome; its lock, cooldown and audit
# row are its own.
#
# Short of that, from the window's compaction figure (ACCT_SOON_5H_PCT,
# ACCT_SOON_WEEK_PCT), the plugin is told a move is coming so it can compact the
# large sessions first (`session --switch-soon`, lib/account.sh;
# hooks/compact-before-switch.ts). This render only compares figures: whether a
# login could take over, and the once-per-window bookkeeping, are the ask's own.
# At a spent bar the decision is asked instead and this is not: the move it
# makes follows within seconds, which is no time to compact in.
if [ "$_fresh" = 1 ] && [ "${_p_owner:-}" = "$_acct" ] && [ "$SESSION_AUTO_SWITCH" = on ]; then
  . "$SESSION_HOME/lib/account.sh"
  _f5i=$(_intonly "$_f5"); _w7i=$(_intonly "$_w7")
  if [ "$_f5i" -ge "$ACCT_SPENT_5H_PCT" ] || [ "$_w7i" -ge "$ACCT_SPENT_WEEK_PCT" ]; then
    ( "$SESSION_HOME/session" account auto --trigger usage --sid "$_sid" </dev/null >/dev/null 2>&1 & )
  elif [ "$SESSION_PRE_SWITCH_COMPACT" != off ]; then
    # The reset of the window that crossed, so one marker covers one window.
    _soon=0
    if [ "$_f5i" -ge "$ACCT_SOON_5H_PCT" ] && [ "$_new_fr" -gt "$_now" ]; then _soon=$_new_fr
    elif [ "$_w7i" -ge "$ACCT_SOON_WEEK_PCT" ] && [ "$_new_wr" -gt "$_now" ]; then _soon=$_new_wr
    fi
    [ "$_soon" -gt 0 ] && ( "$SESSION_HOME/session" --switch-soon "$_acct" "$_soon" </dev/null >/dev/null 2>&1 & )
  fi
fi
# With the compaction or the switcher turned off, a marker left from before
# goes, on any render: sessions that hold it pending would otherwise still
# compact on it, and the plugin, which cannot read the conf, drops a marker
# that is gone.
#
# So does one naming a login that is no longer the live one. The box has moved,
# and where a /login moved it there is no .session-login-switch for the plugin
# to see that by: a session still holding the marker would be stopped and
# compacted on the login it moved to. A login this render cannot name removes
# nothing.
if [ -e "$SESSION_CFG/.session-switch-soon" ]; then
  if [ "$SESSION_PRE_SWITCH_COMPACT" = off ] || [ "$SESSION_AUTO_SWITCH" != on ] \
     || { [ "$_acct" != unknown ] && ! grep -qxF "login=$_acct" "$SESSION_CFG/.session-switch-soon"; }; then
    rm -f "$SESSION_CFG/.session-switch-soon"
  fi
fi

# --- Per-session usage sampling (read by `session usage`) ---
# cost.total_cost_usd is the session's CUMULATIVE API-equivalent spend, delivered
# on every render (~10s while active). Append a sample to session-log.tsv whenever
# it moved (plus a 10-min idle heartbeat), so per-session in-window burn can be
# counted from deltas. A per-session snapshot keeps name/model readable without
# scanning transcripts; the .cost sidecar is the dedup state (content = last
# logged cost, mtime = last sample time).
# TSV columns (readers must tolerate shorter lines from older schema versions):
#   1 ts  2 sid  3 cost_usd  4 five%  5 week%  6 five_reset  7 week_reset
#   8 duration_ms  9 api_duration_ms          (cumulative; 8 is WALL clock —
#     it ticks through idle, so deltas include gaps; turn time comes from the
#     hook-fed turn-log instead)
#   10 total_output_tokens  11 total_input_tokens        (cumulative)
#   12 context%  13 cache_read  14 cache_creation  15 cur_input  16 cur_output
#     (current-request context composition — gauges, not counters)
#   17 lines_added  18 lines_removed             (cumulative)
#   19 model_id  20 prompt_id                    (strings, "-" if absent;
#     prompt_id joins samples to turn-log turns by time-bracket or id)
#   21 account                                   (login email; attribution credits
#     each cost delta to the login of the row that carries it, so it never mixes
#     accounts — windows are per-login)
# Only columns 1-8 and 21 are read by the attribution estimator (8 separates two
# processes rendering under one sid, so deltas stay within a process); the rest are logged
# so the history exists when a view wants them (`session time` v1, cache-
# efficiency, context-growth, per-turn cost). Static payload fields (version,
# cwd, workspace, effort, …) are NOT time-series'd, and the per-session snapshot
# below keeps only the session's title — the one field anything reads back.
_slog="$SESSION_SLOG"
if [ -n "$_sid" ] && [ "$_sid" != "-" ] && _costf=$(LC_ALL=C printf '%.4f' "$_cost" 2>/dev/null); then
  _side="$_snapdir/$_sid.cost"
  _prevf=""; _side_age=999999
  if [ -e "$_side" ]; then
    _prevf=$(cat "$_side")
    _side_age=$(( _now - $(mtime_of "$_side") ))
  fi
  # pane → session map for attended-time (focus) tracking: TMUX_PANE is
  # inherited from the pane shell through claude into this hook. touch keeps a
  # live pane's mtime fresh so the daily prune only sweeps dead panes.
  if [ -n "${TMUX_PANE:-}" ]; then
    _pdir="$SESSION_PANEDIR"; [ -d "$_pdir" ] || mkdir -p "$_pdir"
    _pf="$_pdir/${TMUX_PANE#%}"
    if [ -e "$_pf" ] && [ "$(cat "$_pf")" = "$_sid" ]; then touch "$_pf"
    else printf '%s' "$_sid" > "$_pf"; fi
  fi
  # What the compaction hold reads on every tool batch, and `session` reads for
  # the context fill, so it is written on every render: the context the last
  # request carried, the model's window, and the size at which Claude Code
  # starts compacting (`-` when unknown). Through a temp file, so a reader never
  # sees it half-written.
  . "$SESSION_HOME/lib/compact.sh"
  _ceil=$(compact_ceiling "$_model" "$_win" "$_proj")
  printf '%s %s %s\n' $(( _cin + _ccr + _crd + _cout )) "$_win" "${_ceil:--}" > "$_snapdir/.$_sid.ctx.$$" \
    && mv -f "$_snapdir/.$_sid.ctx.$$" "$_snapdir/$_sid.ctx"
  if [ "$_costf" != "$_prevf" ] || [ "$_side_age" -ge 600 ]; then
    LC_ALL=C printf '%s\t%s\t%s\t%.3f\t%.3f\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
      "$_now" "$_sid" "$_costf" "$_f5" "$_w7" "$_new_fr" "$_new_wr" "$_dur" "$_apidur" \
      "$_otok" "$_itok" "$_ctx" "$_crd" "$_ccr" "$_cin" "$_cout" "$_ladd" "$_lrm" "$_model" "$_pid" "$_acct" >> "$_slog"
    printf '%s' "$_costf" > "$_side"
    jq -c '{session_name}' <<<"$input" > "$_snapdir/.$_sid.tmp.$$" \
      && mv -f "$_snapdir/.$_sid.tmp.$$" "$_snapdir/$_sid.json"
  fi
fi
# Daily prune. The rule, the marker and the archive live in the lib, because
# `session --session-end` prunes through the same function: neither producer has
# to be installed for the logs to stay bounded. Costs two stats on the
# once-a-day check, which is what every render but one pays.
session_prune_daily

# --- Rate-limit segments -----------------------------------------------------
# rate_limits only refresh on an API RESPONSE, so a session that is idle — or
# rate-limited, which is exactly when you check — keeps rendering the last window
# it was told about. Once that resets_at passes, the countdown used to clamp to
# "0h0m", which reads as "the cap is up" when it is not. Corrections:
#   • the payload is trusted as-is only when it is provably fresh (_fresh). A
#     same-account payload (_owner matches) competes per window with the shared
#     cache — whichever resets_at is later wins, valid within one account; pct
#     and reset are carried as a PAIR so they stay coherent. A payload owned by
#     another login or by nobody yet (pre-switch replay, first render) is
#     foreign: show the account's own cache instead of someone else's windows.
#   • never print a bare zero for an expired window. The weekly can be recovered —
#     fixed 7-day cadence off a wall-clock anchor (2026-07-19, -26 and 08-02 all
#     15:00 UTC, exactly 604800 s between them) — so step it forward and mark it ~. The 5h
#     window CANNOT: it is usage-anchored, opening on the first request after an
#     idle gap, so its phase moves (observed boundaries at :00/:10/:20/:40/:50 and
#     inter-window gaps of 5.00h through 27h). Stepping a stale 07-26 14:00 forward
#     gives 10:00 where the live value was 09:10 — so it is flagged, not guessed.
_d_f5=$_f5; _d_fr=$_new_fr; _d_w7=$_w7; _d_wr=$_new_wr
if [ "$_fresh" != 1 ]; then
  if [ "$_owner" = "$_acct" ]; then
    if [ "$_old_fr" -gt "$_d_fr" ]; then _d_f5=$_old_f5; _d_fr=$_old_fr; fi
    if [ "$_old_wr" -gt "$_d_wr" ]; then _d_w7=$_old_w7; _d_wr=$_old_wr; fi
  elif [ "$_old_fr" -gt 0 ] || [ "$_old_wr" -gt 0 ]; then
    _d_f5=$_old_f5; _d_fr=$_old_fr; _d_w7=$_old_w7; _d_wr=$_old_wr
  fi
fi
_hm() { local s=$1; [ "$s" -lt 0 ] && s=0; printf '%dh%dm' $(( s/3600 )) $(( (s%3600)/60 )); }
# Rounded, and h+m below a day. Flooring the hour drops up to 59m, which is what
# turned 58 minutes of weekly headroom into a flat "0d0h".
_dh() { local s=$1 h; [ "$s" -lt 0 ] && s=0
        if [ "$s" -lt 86400 ]; then _hm "$s"; return; fi
        h=$(( (s + 1800) / 3600 )); printf '%dd%dh' $(( h/24 )) $(( h%24 )); }
_seg() {  # $1=label  $2=pct  $3=resets_at  $4=cadence secs (0 = not projectable)
  local p="${2%%.*}" r="$3" w="$4" left
  if [ -z "$p" ] || [ "$p" = "-1" ]; then return; fi
  if [ "$r" -le 0 ]; then printf '│%s %s%%' "$1" "$p"; return; fi
  if [ "$r" -gt "$_now" ]; then
    left=$(( r - _now ))
    if [ "$w" -gt 0 ]; then printf '│%s %s%% %s' "$1" "$p" "$(_dh "$left")"
    else                    printf '│%s %s%% %s' "$1" "$p" "$(_hm "$left")"; fi
  elif [ "$w" -gt 0 ]; then
    left=$(( r + w * ( (_now - r + w - 1) / w ) - _now ))
    printf '│%s %s%%? ~%s' "$1" "$p" "$(_dh "$left")"
  else
    printf '│%s %s%%?' "$1" "$p"
  fi
}
_five_seg=$(_seg 5h "$_d_f5" "$_d_fr" 0)
_week_seg=$(_seg wk "$_d_w7" "$_d_wr" 604800)
# Tag the line with the account-dir name when running under a non-primary
# login, so mixed-account windows are distinguishable at a glance.
#
# A session on a borrow link always has a config dir named `cfg`, which would tag
# every one of them alike, so the tag names the folders instead: the home folder
# while it spends there, `home→current` while it has moved.
_atag=""
if _bdir=$(session_borrow_dir); then
  _bhome=$(realpath_of "$_bdir/home")
  if [ "$_bdir/cfg" -ef "$_bdir/home" ]; then
    session_nondefault_cfg && _atag=" · ${_bhome##*/}"
  else
    _bnow=$(realpath_of "$_bdir/cfg")
    _atag=" · ${_bhome##*/}→${_bnow##*/}"
  fi
else
  session_nondefault_cfg && _atag=" · ${_cfg##*/}"
fi

# --- Task segment ------------------------------------------------------------
# The tasksync task this session is on, its title anchored as an OSC 8
# hyperlink to the Notion row. Claude Code's status line renders OSC 8 (its
# ANSI carry-over regex names the sequence); under tmux the outer terminal must
# carry the `hyperlinks` terminal-feature or tmux strips it, and a terminal with
# no support shows the bare title. Two signals, in order:
#   • the task folder containing the session's working directory — the rule
#     `tasks ls` and `tasks pull` stamp identity.json's last_session by, and the
#     one fact about the session that no later verb changes;
#   • `tasks/.sync/session-task.json`, keyed by session id: the task the
#     session last created, promoted, drafted, beat on or adopted (tasksync's
#     `mark_session_task`), read in the workspace above the cwd and in each one
#     SESSION_TASK_WORKSPACES lists, the latest `at` winning. --fyi beats stamp
#     it like any other, so a drive-by note on another task shows that task
#     until the next beat here. A slug whose folder is gone is skipped, not shown.
# The workspace above the cwd is its nearest ancestor carrying `tasks/.sync`
# (the beat reminder's rule). A session in no workspace and with none listed,
# or that never touched a task, shows nothing. The title is the row's
# (identity.json; a draft has none, so its task.md H1), cut to its headline
# before ": ", " — " or " - " when that headline is a phrase of its own (12+
# characters), then clipped to 40 at a word boundary with an ellipsis.
# Shortening runs in jq, which slices by code point: bash under a C locale would
# cut a multibyte character in half. A draft has no row, so it is unlinked.
_task_seg=""
_wsroot=""
case "$_cwd" in
  /*) _d="$_cwd"
      while [ -n "$_d" ]; do
        if [ -d "$_d/tasks/.sync" ]; then _wsroot="$_d"; break; fi
        _d="${_d%/*}"
      done ;;
esac
_wsabove=$_wsroot   # kept for the runs marker: a pointer below may move _wsroot
_slug=""
if [ -n "$_wsroot" ]; then
  case "$_cwd" in
    "$_wsroot"/tasks/*) _slug=${_cwd#"$_wsroot"/tasks/}; _slug=${_slug%%/*} ;;
  esac
fi
# No task folder around the cwd: this session's pointer in the workspace above
# the cwd and in each one SESSION_TASK_WORKSPACES lists, the latest `at` winning
# and the workspace above the cwd winning a tie. A session that also logs in
# another workspace thus shows where it beat last. The list's entries are left
# unquoted so a glob (`$HOME/work/*`) expands to every folder it matches; a
# match that holds no pointer, like an unmatched pattern, is skipped.
_pick() {  # WORKSPACE
  local mk="$1/tasks/.sync/session-task.json" rec at
  [ -n "$1" ] && [ -s "$mk" ] || return 0
  rec=$(jq -r --arg s "$_sid" '.[$s] | select(.slug) | "\(.at // 0 | floor) \(.slug)"' "$mk")
  at=${rec%% *}
  case "$at" in ''|*[!0-9]*) return 0 ;; esac
  if [ "$at" -gt "$_best" ]; then _best=$at; _slug=${rec#* }; _wsroot=$1; fi
}
if [ -z "$_slug" ] && [ "$_sid" != "-" ]; then
  _best=-1
  _pick "$_wsroot"
  _ifs=$IFS; IFS=:
  for _w in $SESSION_TASK_WORKSPACES; do
    IFS=$_ifs
    _pick "$_w"
  done
  IFS=$_ifs
fi
# A slug is one folder name under tasks/: a pointer carrying a path (tasksync
# never writes one, but the file is plain JSON on disk) must not resolve a
# folder outside the tree, and a vanished folder is not a task.
case "$_slug" in */*|.*) _slug="" ;; esac
[ -n "$_slug" ] && [ ! -d "$_wsroot/tasks/$_slug" ] && _slug=""
if [ -n "$_slug" ]; then
  _short='def short($n):
    (if test(": | — | - ") then split(": | — | - "; "")[0] else . end) as $h
    | (if ($h | length) >= 12 then $h else . end)
    | if length <= $n then .
      else . as $s | $s[:$n]
        | (if ($s[$n:$n+1] | test("\\s")) then . else sub("\\s+\\S*$"; "") end)
        | sub("[\\s,;:—–(\"\u201c\u2018-]+$"; "") + "…"
      end;'
  _tdir="$_wsroot/tasks/$_slug"
  _ttl=""; _url=""
  if [ -s "$_tdir/identity.json" ]; then
    # Two lines, url first. A title is read through the same flattening tasksync
    # applies on the way in (model.normalize_title), so a stray newline can
    # neither retarget the link nor spill a third line.
    { read -r _url; read -r _ttl; } < <(jq -r "$_short"'(.url // ""), (.title // "" | gsub("[\\r\\n\\t]+"; " ") | short(40))' "$_tdir/identity.json")
  elif [ -s "$_tdir/task.md" ]; then
    _h1=$(awk '/^# /{sub(/^# /, ""); print; exit}' "$_tdir/task.md")
    [ -n "$_h1" ] && _ttl=$(jq -rn --arg t "$_h1" "$_short"'$t | short(40)')
  fi
  # The badge ahead of the title: status and priority as emoji, then the days
  # left to the due date, read from task.md's frontmatter, which a synced task
  # and a draft both carry with each value a JSON string. The vocabulary is the
  # Notion Tasks database's; a value outside it shows nothing. The days are
  # whole days from today in the render's time zone, negative once past, taken
  # at the end of a "start → end" range and by the date part of a timed one, and
  # dropped once the task is closed. Every emoji is one that terminals draw two
  # columns wide without a variation selector, so the line's width is the same
  # everywhere.
  _badge=""
  [ -s "$_tdir/task.md" ] && _badge=$(jq -Rrn '
    [inputs] as $l
    | (if $l[0] == "---" then $l[1:] | index("---") as $e | if $e then .[:$e] else [] end
       else [] end) as $fm
    | def fm($k): first($fm[] | capture("^" + $k + ": *\"(?<v>[^\"]*)\"").v) // "";
      (fm("status") | ascii_downcase) as $st
    | [({"not started": "⬜", "in progress": "🚧", "in review": "👀", "blocked": "⛔",
        "paused": "💤", "backlog": "📥", "scheduled": "⏳", "rolling": "🔁",
        "done": "✅", "archived": "📦"}[$st] // "")
    + ({"HIGH": "🔴", "MED-HIGH": "🟠", "MEDIUM": "🟡", "MED-LOW": "🟢", "LOW": "🔵"}
        [fm("priority") | ascii_upcase] // ""),
       (if $st == "done" or $st == "archived" then "" else
         (fm("due_date") | split("→") | last // "" | ltrimstr(" ") | .[:10]) as $d
         | def day: . + "T00:00:00Z" | fromdateiso8601;
           (try ((($d | day) - (now | strflocaltime("%Y-%m-%d") | day)) / 86400 | floor)
            catch null) as $n
         | if $n == null then "" else "\($n)d" end
       end)] | map(select(. != "")) | join(" ")' < "$_tdir/task.md")
  if [ -n "$_ttl" ] && [ -n "$_url" ]; then
    # BEL-terminated, the form Claude Code's own link helpers emit
    _task_seg=$(printf ' · %s\033]8;;%s\a%s ↗\033]8;;\a' "${_badge:+$_badge }" "$_url" "$_ttl")
  elif [ -n "$_ttl" ]; then
    _task_seg=" · ${_badge:+$_badge }$_ttl"
  fi
fi

# `session --compact-gate` leaves this marker when it holds an automatic
# compaction and PostCompact removes it. Claude Code shows nothing itself for a
# blocked compaction, so this is where the hold stays visible. A session whose
# automatic compaction was switched off (`session autocompact off`) says so
# instead: the gate leaves no hold marker for it, and one left from before is
# no longer the news.
_hold_seg=""
[ -e "$_snapdir/$_sid.hold" ] && _hold_seg="⏸ compaction held│"
[ -e "$_cfg/.session-compact-off/$_sid" ] && _hold_seg="⏸ compaction off│"

# The session's `/code-review` runs and tasksync's model runs, headless
# (`claude -p`) and easy to miss: Claude Code shows a background shell only as
# a count in its footer, and tasksync runs its model calls from a detached
# process of its own, which no shell of the session holds. While one is going,
# the line ends, at its right edge, with `review <first argument>` (`⟳ review
# high`) or `tasksync`, each distinct label once; no other headless run is
# shown. Placed at the right edge, the marker shifts nothing else when it comes
# and goes.
#   The tree is walked from this session's own process, the status line's
# nearest ancestor whose argv[0] is Claude Code's: `claude` (`claude.exe` from
# the npm package), or `claude <role>` for the processes it starts itself (read
# from the 2.1.310 binary: `claude bg-spare` is a session the
# background-session daemon hosts, and the daemon runs under whichever session
# started it). Below it, such a process is a run when -p or --print is one of
# its argv words, and either way the walk stops there: a run's own runs are its
# business, and any other is another session. The tree rather than the session
# id decides, since a /clear changes the id under a run that is still going.
#   tasksync's detached processes (`tasks gate` and `tasks push` start one and
# return at once, and init or a subreaper adopts it) are found from the markers
# tasksync keeps beside its verdict caches, tasks/.sync/gate/<key>.running and
# <key>.pushing, each naming the process's pid, in the task workspaces the task
# segment reads. One is this session's when its environment carries the
# session's id in CLAUDE_CODE_SESSION_ID, which it inherits from the session's
# Bash, so a /clear hides one started before it.
#   Linux walks /proc without forking, in about ten milliseconds for a session
# running several MCP servers, where a `ps` of the whole machine costs about
# 50 ms of CPU on every render; argv past argv[0] is read for Claude Code
# processes alone, and a tasksync marker a few reads. A child is listed under
# the thread that started it, so every thread's children file is read: Claude
# Code starts its children from its main thread today, but a release that did
# not, or a script below the session that starts runs from worker threads,
# would otherwise hide them. A kernel built without those files, like a system
# without /proc, gets the tree from one `ps`, which joins argv into one line it
# cannot split back exactly, and does not look for detached runs.
_runs_lab=""; _runpids=""
# ARGV WORDS -> _pr: the prompt, from the first word whose first token is
# `/name` to the end of the argv, or empty. A word naming an existing path is an
# option's value (`--add-dir /tmp`), not a command.
_run_prompt() {
  _pr=""
  while [ $# -gt 0 ]; do
    case "${1%% *}" in
      /|/*/*) ;;
      /*) [ -e "${1%% *}" ] || { _pr=$*; return 0; } ;;
    esac
    shift
  done
}
# _lab added to _runs_lab, once.
_add_label() {
  case " · $_runs_lab · " in
    *" · $_lab · "*) ;;
    *) _runs_lab="${_runs_lab:+$_runs_lab · }$_lab" ;;
  esac
}
# A run's label, added to _runs_lab, from its argv in _w and its parent's in _s:
# `review <first argument>` for /code-review, the first argument left out when
# it is an option, and `tasksync` for a run the tasksync CLI started (`tasks`, a
# Python script run through its shebang, which calls `claude` directly). Any
# other run adds nothing.
_run_label() {
  _lab=""
  _run_prompt "${_w[@]}"
  case "$_pr" in
    /code-review|"/code-review "*)
      read -r _ _arg _ <<< "$_pr"
      case "$_arg" in -*) _arg="" ;; esac
      _lab="review${_arg:+ $_arg}" ;;
    *)
      # The interpreter is `python3` on Linux and `Python` from a macOS
      # framework build.
      case "${_s[0]##*/}" in
        [Pp]ython*) [ "${_s[1]##*/}" = tasks ] && _lab=tasksync ;;
      esac ;;
  esac
  [ -z "$_lab" ] || _add_label
}
if session_have_proc && [ -r "/proc/$$/task/$$/children" ]; then
  _root=""; _p=$$
  while [ "${_p:-0}" -gt 1 ]; do
    _st=""; read -r _st < "/proc/$_p/stat" || break
    _st=${_st##*) }; _st=${_st#* }; _p=${_st%% *}   # the comm may hold spaces and parens
    _x=""; { IFS= read -r -d '' _x; } < "/proc/$_p/cmdline"
    case "${_x##*/}" in claude|claude.exe|"claude "*) _root=$_p; break ;; esac
  done
  _q=$_root
  while [ -n "$_q" ]; do
    _p=${_q%% *}; _q=${_q#"$_p"}; _q=${_q# }
    for _f in /proc/"$_p"/task/*/children; do
      _k=""; read -r _k < "$_f"
      for _c in $_k; do
        _isclaude=0; _w=(); _x=""
        {
          IFS= read -r -d '' _x
          case "${_x##*/}" in
            claude|claude.exe|"claude "*)
              _isclaude=1
              while IFS= read -r -d '' _x; do _w[${#_w[@]}]=$_x; done ;;
          esac
        } < "/proc/$_c/cmdline"
        if [ "$_isclaude" = 0 ]; then _q="${_q:+$_q }$_c"; continue; fi
        for _x in "${_w[@]}"; do
          case "$_x" in -p|--print) _runpids="$_runpids $_c"; break ;; esac
        done
      done
    done
  done
  # tasksync's detached runs, outside the tree: the marker each holds beside
  # its verdict cache names its pid, written by Python's json.dumps, so read
  # here without a fork, and the pid's environment the session it was started
  # from. A marker can outlive its process and the pid be reused, so the pid
  # must still be `tasks`. Read under /proc alone.
  if [ -n "$_sid" ] && [ "$_sid" != - ]; then
    _seen="|"; _ifs=$IFS; IFS=:
    for _ws in "$_wsabove" $SESSION_TASK_WORKSPACES; do
      IFS=$_ifs
      # No workspace above the working directory leaves the first entry empty,
      # and an empty one would glob tasks/.sync/gate/ at the filesystem root.
      [ -n "$_ws" ] || continue
      case "$_seen" in *"|$_ws|"*) continue ;; esac
      _seen="$_seen$_ws|"
      for _f in "$_ws"/tasks/.sync/gate/*.running "$_ws"/tasks/.sync/gate/*.pushing; do
        _x=""; read -r _x < "$_f"
        _c=${_x#*\"pid\": }; _c=${_c%%[!0-9]*}
        if [ -z "$_c" ] || [ ! -r "/proc/$_c/environ" ]; then continue; fi
        _x=""; { IFS= read -r -d '' _x; IFS= read -r -d '' _x; } < "/proc/$_c/cmdline"
        [ "${_x##*/}" = tasks ] || continue
        while IFS= read -r -d '' _x; do
          case "$_x" in
            CLAUDE_CODE_SESSION_ID=*) [ "${_x#*=}" = "$_sid" ] && { _lab=tasksync; _add_label; }; break ;;
          esac
        done < "/proc/$_c/environ"
      done
    done
    IFS=$_ifs
  fi
  for _c in $_runpids; do
    _w=(); while IFS= read -r -d '' _x; do _w[${#_w[@]}]=$_x; done < "/proc/$_c/cmdline"
    _s=(); _st=""
    _p=0
    if read -r _st < "/proc/$_c/stat"; then _st=${_st##*) }; _st=${_st#* }; _p=${_st%% *}; fi
    if [ "${_p:-0}" -gt 1 ]; then
      while IFS= read -r -d '' _x; do _s[${#_s[@]}]=$_x; done < "/proc/$_p/cmdline"
    fi
    _run_label
  done
else
  while IFS=$'\t' read -r _x _y; do
    read -r -a _w <<< "$_x"; read -r -a _s <<< "$_y"; _run_label
  done < <(
    ps -A -ww -o pid= -o ppid= -o command= | awk -v self=$$ '
      function base(c,  w, b, n) { split(c, w, " "); n = split(w[1], b, "/"); return b[n] }
      function claude(c) { return base(c) == "claude" || base(c) == "claude.exe" }
      { pid = $1; ppid = $2; $1 = ""; $2 = ""; sub(/^ +/, ""); gsub(/\t/, " ")
        par[pid] = ppid; cmd[pid] = $0; kids[ppid] = kids[ppid] " " pid }
      END {
        p = self; root = ""
        while (p + 0 > 1 && (p in par)) { p = par[p]; if (claude(cmd[p])) { root = p; break } }
        if (root == "") exit
        n = split(kids[root], q, " "); h = 1
        while (h <= n) {
          c = q[h++]
          if (claude(cmd[c])) {
            if ((" " cmd[c] " ") ~ / (-p|--print) /) print cmd[c] "\t" cmd[par[c]]
            continue
          }
          m = split(kids[c], k, " "); for (i = 1; i <= m; i++) q[++n] = k[i]
        }
      }')
fi

jq -r --arg five_seg "$_five_seg" --arg week_seg "$_week_seg" --arg atag "$_atag" \
      --arg task_seg "$_task_seg" --arg hold_seg "$_hold_seg" \
      --arg runs_lab "$_runs_lab" --arg cols "${COLUMNS:-}" '
  # model + effort come fresh in every render payload, so this tracks
  # mid-session switches (Fable safeguard fallback to Opus, /model, /effort)
  # without any caching
  (.model.display_name // .model.id // "") as $mn |
  (.effort.level // "") as $ef |
  (if $mn == "" and $ef == "" then ""
   elif $ef == "" then $mn + "│"
   elif $mn == "" then $ef + "│"
   else "\($mn) \($ef)│" end) as $model |
  (.context_window.current_usage // {}) as $cu |
  ([$cu.input_tokens, $cu.cache_creation_input_tokens, $cu.cache_read_input_tokens]
    | map(. // 0) | add) as $used |
  def fmt:
    if . >= 1000000 then
      (. / 100000 | floor) as $d |
      "\($d / 10 | floor).\($d % 10)M"
    elif . >= 1000 then
      "\(. / 1000 | floor)k"
    else "\(.)" end;
  "\($hold_seg)\($model)\($used | fmt)\($five_seg)\($week_seg)\($task_seg)\($atag)" as $rest |
  # Display cells, the way a terminal draws them: none for a control, a
  # combining mark, a zero-width or a link escape (OSC 8); two for East Asian
  # wide and fullwidth characters and for emoji drawn as emoji by default; one
  # for the rest, the emoji selector U+FE0F included, which makes the symbol
  # before it an emoji two cells wide. An estimate on the short side lets Claude Code cut the marker
  # short; one on the long side leaves the marker short of the edge.
  def cells:
    gsub("\u001b\\][^\u0007]*\u0007"; "")
    | [explode[] | . as $c
       | if $c < 32 or ($c >= 127 and $c < 160) or ($c >= 768 and $c <= 879)
            or ($c >= 8203 and $c <= 8207) or ($c >= 8400 and $c <= 8447)
            or ($c >= 65024 and $c <= 65038) then 0
         elif ($c >= 4352 and $c <= 4447) or ($c >= 11904 and $c <= 42191)
            or ($c >= 44032 and $c <= 55203) or ($c >= 63744 and $c <= 64255)
            or ($c >= 65040 and $c <= 65049) or ($c >= 65072 and $c <= 65135)
            or ($c >= 65280 and $c <= 65376) or ($c >= 65504 and $c <= 65510)
            or ($c >= 127488 and $c <= 129791) or ($c >= 131072 and $c <= 262141)
            or $c == 126980 or $c == 127183 or $c == 127374 or ($c >= 127377 and $c <= 127386)
            or ($c >= 9800 and $c <= 9811)
            or ([8986, 8987, 9193, 9194, 9195, 9196, 9200, 9203, 9725, 9726, 9748, 9749,
                 9855, 9875, 9889, 9898, 9899, 9917, 9918, 9924, 9925, 9934, 9940, 9962,
                 9970, 9971, 9973, 9978, 9981, 9989, 9994, 9995, 10024, 10060, 10062,
                 10067, 10068, 10069, 10071, 10133, 10134, 10135, 10160, 10175, 11035,
                 11036, 11088, 11093] | any(. == $c)) then 2
         else 1 end]
    | add // 0;
  # The line cut to at most $n cells, plus a one-cell ellipsis where anything
  # was cut; its escapes are kept whole and in place, so a link cut short still
  # closes.
  def clip($n):
    reduce (match("\u001b\\][^\u0007]*\u0007|."; "g").string) as $x ({s: "", w: 0, cut: false};
      if ($x | startswith("\u001b")) then .s += $x
      elif .cut or .w + ($x | cells) > $n then .cut = true
      else .s += $x | .w += ($x | cells) end)
    | .s + (if .cut then "…" else "" end);
  # The runs marker, right-aligned: Claude Code draws the line in COLUMNS - 4
  # cells (an inset of two each side, seen on 2.1.310; a statusLine `padding`
  # narrows it further) and cuts what is longer with an ellipsis, so a rest
  # that leaves the marker no room is cut first, from the end Claude Code would
  # have cut. With COLUMNS unset the marker follows the rest after two spaces.
  # Its labels come out of a process argv: no control or format character in
  # them reaches the terminal, and each is cut to 48 code points on its own, as
  # bash in a C locale cannot, so a long one leaves the next its place.
  if $runs_lab == "" then $rest else
    ($runs_lab | split(" · ")
       | map(gsub("[\\p{Cc}\\p{Cf}]"; "") | if length > 48 then .[:47] + "…" else . end)
       | join(" · ")) as $l
    | "⟳ \($l)" as $m
    | ($cols | tonumber? // 0) as $c
    | if $c <= 0 then $rest + "  " + $m
      else (($c - 4) - ($m | cells) - 2) as $room
        | ($rest | if cells <= $room then . else clip($room - 1) end) as $r
        | $r + " " * ($room - ($r | cells) + 2) + $m
      end
  end
' <<< "$input"
