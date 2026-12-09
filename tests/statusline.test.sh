#!/usr/bin/env bash
# Suite for the statusline: bash tests/statusline.test.sh
# Its sections run side by side (tests/sections.sh); SESSION_TEST_JOBS=1 runs them in file order.
#
# Cases 20-25: the statusline render. Everything here is an effect of one
# real render: a payload goes in on stdin and the case reads what landed under
# the data root. Nothing is asserted through the CLI — the cache and snapshot
# readbacks use the same jq programs `session` uses, quoted here, so this suite
# stays green while `session` itself is being re-rooted in parallel.
#
# The fixture is a COPY of statusline.sh and lib/ under $TMP, because
# SESSION_HOME is resolved from the script's own path: copying makes the fixture
# dir the SESSION_HOME, which is how case 24 gets a recording `session` stub in
# the place the credential autosave calls.
#
# The suite's own umask is forced to 022 so the 700/600 assertions can only be
# satisfied by the umask the lib sets inside the render. Do not source the lib
# here — that would set 077 for the fixtures too, and the mode cases would pass
# for a reason that is not the one under test.
#
# jq is required by every case (the statusline is a jq program with a shell
# around it); without it the whole suite skips.
set -uo pipefail
umask 022

SUITE=$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
SDIR=$(dirname "$SUITE")
SL="$SDIR/statusline.sh"
LIB="$SDIR/lib/common.sh"
[ -r "$SL" ]  || { echo "statusline.sh not found beside this suite" >&2; exit 2; }
[ -r "$LIB" ] || { echo "lib/common.sh not found beside this suite" >&2; exit 2; }

pass=0
fail=0
skipped=0

report() {
    local expect="$1" got="$2" label="$3"
    if [ "$got" = "$expect" ]; then
        pass=$((pass + 1))
        printf 'ok    %s\n' "$label"
    else
        fail=$((fail + 1))
        printf 'FAIL  want=[%s] got=[%s]  %s\n' "$expect" "$got" "$label"
    fi
}
skip() { skipped=$((skipped + 1)); printf 'skip  %s (%s)\n' "$1" "$2"; }
have() { command -v "$1" >/dev/null 2>&1; }
. "$SUITE/sections.sh"
yesno() { if "$@"; then echo yes; else echo no; fi; }
exists() { if [ -e "$1" ]; then echo present; else echo absent; fi; }
endswith() { case "$1" in *"$2") return 0 ;; *) return 1 ;; esac; }
has() { case "$1" in *"$2"*) return 0 ;; *) return 1 ;; esac; }
TAB=$'\t'

# The two displayed rate-limit percentages, pulled out of the rendered line.
# Only the percentages: the countdowns beside them are wall-clock differences
# between fixture time and render time, so asserting those would pin the clock
# rather than the selection. The pattern keeps its leading "│" because a
# weekly countdown such as "4d15h" ends in "5h " too and would match without
# it. Empty output means the line had no 5h/wk pair at all, which is a legible
# failure rather than a silent match.
pcts() { printf '%s\n' "$1" | sed -n 's/.*│5h \([^ ]*\).*│wk \([^ ]*\).*/\1 \2/p'; }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

if ! have jq; then
    skip "cases 20-25: the statusline suite" "no jq — the statusline cannot render without it"
    echo
    echo "$pass passed, $fail failed, $skipped skipped"
    exit 0
fi

# ── fixtures ─────────────────────────────────────────────────────────────────

ACCT="tester@example.com"

# Built under whatever $TMP is when it is called: a section runs on a TMP of its
# own, so what one section writes into these (the stub's record, the vault's
# modes, a marker in the config dir) never reaches another.
fixtures() {
    FH="$TMP/home"; mkdir -p "$FH"

    # SESSION_HOME under test: the shipped statusline and lib, plus a stub `session`
    # that records how the credential autosave called it.
    SHOME="$TMP/shome"
    mkdir -p "$SHOME/lib"
    cp "$SL" "$SHOME/statusline.sh"
    cp "$SDIR"/lib/*.sh "$SHOME/lib/"
    CALLS="$SHOME/.session-calls"
    cat > "$SHOME/session" <<'STUBEOF'
#!/usr/bin/env bash
# Recording stub. The autosave is supposed to reach the `session` beside the
# statusline, so the record lives beside this script too — no environment
# plumbing, which matters because the render runs under `env -i`.
printf '%s\n' "$*" >> "$(dirname "$0")/.session-calls"
STUBEOF
    chmod +x "$SHOME/session"

    CFG="$TMP/cfg"; mkdir -p "$CFG"
    printf '{"oauthAccount":{"emailAddress":"%s"}}\n' "$ACCT" > "$CFG/.claude.json"
    printf '{"claudeAiOauth":{"accessToken":"live-token"}}\n' > "$CFG/.credentials.json"
    VAULT="$TMP/vault"; mkdir -p "$VAULT"

    # A second login's config dir, whose vault entry is newer than its credentials.
    CFG26="$TMP/cfg26"; mkdir -p "$CFG26"
    printf '{"oauthAccount":{"emailAddress":"other@example.com"}}\n' > "$CFG26/.claude.json"
    cp "$CFG/.credentials.json" "$CFG26/.credentials.json"
    touch "$VAULT/other@example.com.json"

    P20a="$TMP/p20a.json"; mkpayload "$SID" 0.1234 41 62 "$FR" "$WR" "case twenty" > "$P20a"
    P20b="$TMP/p20b.json"; mkpayload "$SID" 0.4321 47 63 "$FR" "$WR" "case twenty" > "$P20b"
}

section_setup() { TMP=$(mktemp -d "$TMP/section.XXXXXX"); fixtures; }

SID="11111111-1111-1111-1111-111111111111"
NOW=$(date +%s)
FR=$(( NOW + 3600 ))    # a five-hour window that has not reset yet
WR=$(( NOW + 86400 ))   # ditto the weekly

# A realistic payload: the key set and nesting of a live Claude Code statusline
# payload (structure taken from a real cache file, values invented). cwd,
# transcript_path and workspace are in it precisely because the point of case 20
# is that they do NOT reach the disk.
mkpayload() {  # sid cost five_pct week_pct five_reset week_reset session_name
    cat <<EOF
{
  "session_id": "$1",
  "transcript_path": "$FH/.claude/projects/-fixture/$1.jsonl",
  "cwd": "$FH/work",
  "prompt_id": "prompt-abc",
  "effort": {"level": "high"},
  "session_name": "$7",
  "model": {"id": "claude-fable-5", "display_name": "Fable 5"},
  "workspace": {"current_dir": "$FH/work", "project_dir": "$FH/work",
                "git_worktree": "$FH/work",
                "repo": {"host": "github.com", "owner": "example", "name": "tool"}},
  "version": "2.1.251",
  "output_style": {"name": "default"},
  "cost": {"total_cost_usd": $2, "total_duration_ms": 123456, "total_api_duration_ms": 65432,
           "total_lines_added": 12, "total_lines_removed": 3},
  "context_window": {"total_input_tokens": 57775, "total_output_tokens": 10,
                     "context_window_size": 1000000,
                     "current_usage": {"input_tokens": 2, "output_tokens": 10,
                                       "cache_creation_input_tokens": 36063,
                                       "cache_read_input_tokens": 21710},
                     "used_percentage": 6, "remaining_percentage": 94},
  "exceeds_200k_tokens": false,
  "thinking": {"enabled": true},
  "rate_limits": {"five_hour": {"used_percentage": $3, "resets_at": $5},
                  "seven_day": {"used_percentage": $4, "resets_at": $6}}
}
EOF
}

render() {  # render PAYLOAD_FILE [VAR=VAL ...] -> the status line on stdout
    local pf="$1"; shift
    env -i PATH="$PATH" HOME="$FH" TZ=UTC \
        CLAUDE_CONFIG_DIR="$CFG" SESSION_ACCOUNTS_DIR="$VAULT" \
        ${1+"$@"} bash "$SHOME/statusline.sh" < "$pf"
}

mode_of() { stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1" 2>/dev/null; }

# What every line rendered from a mkpayload payload carries, after any hold
# marker: model, effort, then the context the last request carried (2 + 36063 +
# 21710 tokens, floored to thousands). Cases that only need "a status line came
# out" look for it.
MARK='Fable 5 high│57k'

fixtures
report yes "$(yesno test -x "$SHOME/session")" "fixture: the session stub is executable"
report yes "$(yesno test -s "$SHOME/lib/common.sh")" "fixture: the lib was copied beside the statusline"

sec_case20() {
echo "--- case 20: the cache carries only what is read back ---"

D20="$TMP/data20"           # deliberately absent: the render has to create it
CACHE20="$D20/last-status.$ACCT.json"

# First sighting of this (session, pane): the tuple's owner is unknowable, so the
# render records it unowned and writes no cache. That is the pre-condition of the
# attribution rule, not an aside — without it the second render proves nothing.
line20a=$(render "$P20a" SESSION_DATA_DIR="$D20")
report absent "$(exists "$CACHE20")" "case 20: a first-sighting render writes no cache (the tuple is unowned)"
report yes "$(yesno test -n "$line20a")" "case 20: it still renders a status line"
report 1 "$(printf '%s\n' "$line20a" | wc -l | tr -d ' ')" "case 20: the render is exactly one line"
report yes "$(yesno has "$line20a" "$MARK│5h ")" \
    "case 20: the line reads model, effort, context size, then the 5h window, separated by │"

# Second render, moved windows: a changed tuple proves a response arrived under
# the live login, so this one writes the cache.
line20b=$(render "$P20b" SESSION_DATA_DIR="$D20")
report present "$(exists "$CACHE20")" "case 20: a changed rate-limit tuple writes the cache"
report "model,rate_limits,version" "$(jq -r 'keys|join(",")' "$CACHE20")" \
    "case 20: the cache carries exactly the three allowlisted keys"
report "absent,absent,absent,absent,absent,absent" \
    "$(jq -r '[.cwd, .transcript_path, .workspace, .session_id, .cost, .context_window] | map(if . == null then "absent" else "PRESENT" end) | join(",")' "$CACHE20")" \
    "case 20: cwd, transcript_path, workspace, session_id, cost and the context window do not reach the disk (a session's context is its own sessions/<sid>.ctx)"

# Readback with the jq programs the CLI's overview and --json use, so what is
# asserted is that the cache is still a usable input, not merely that it is small.
report "47${TAB}${FR}${TAB}63${TAB}${WR}${TAB}Fable 5" \
    "$(jq -r '[ (.rate_limits.five_hour.used_percentage // -1),
                (.rate_limits.five_hour.resets_at // 0),
                (.rate_limits.seven_day.used_percentage // -1),
                (.rate_limits.seven_day.resets_at // 0),
                (.model.display_name // .model.id // "?") ] | @tsv' "$CACHE20")" \
    "case 20: the overview's five fields read back off the cache"
report '{"rate_limits":{"five_hour":{"used_percentage":47,"resets_at":'"$FR"'},"seven_day":{"used_percentage":63,"resets_at":'"$WR"'}},"model":"Fable 5"}' \
    "$(jq -c '{rate_limits, model: .model.display_name}' "$CACHE20")" \
    "case 20: the --json projection reads back off the cache"
report "2.1.251" "$(jq -r '.version' "$CACHE20")" "case 20: the version survives (session doctor prints it)"

report 700 "$(mode_of "$D20")"           "case 20: the data root the render created is 700"
report 600 "$(mode_of "$CACHE20")"       "case 20: the cache file is 600"
report 700 "$(mode_of "$D20/sessions")"  "case 20: the snapshot directory is 700"
report "*" "$(cat "$D20/.gitignore" 2>/dev/null)" "case 20: the data root carries a .gitignore of '*'"
report absent "$(if ls "$D20"/last-status.*.tmp* >/dev/null 2>&1; then echo present; else echo absent; fi)" \
    "case 20: no temporary file is left beside the cache"
report yes "$(yesno test -n "$line20b")" "case 20: the writing render also prints its line"

# A render that cannot read its payload must leave the store as it found it.
# Both writes go through a temp file in the same directory and an `&& mv`, so
# there is no state in which a reader sees half a cache or a half snapshot.
cache_before=$(cat "$CACHE20")
printf 'not json at all\n' > "$TMP/garbage"
render "$TMP/garbage" SESSION_DATA_DIR="$D20" >/dev/null 2>&1
report "$cache_before" "$(cat "$CACHE20")" "case 20: a malformed payload leaves the cache exactly as it was"
report absent "$(if ls "$D20"/last-status.*.tmp* >/dev/null 2>&1; then echo present; else echo absent; fi)" \
    "case 20: ... and leaves no half-written temp file"
}

sec_overlap() {
echo "--- overlapping renders of one login: the cache survives them whole ---"

# Every render of one login writes the same cache, and renders overlap: several
# sessions on one login answer within the same second, and each re-renders every
# ~10s. A temp name SHARED between two writers is a truncate-and-overwrite race:
# the second `>` truncates the first writer's temp, the shorter write then lands
# over the longer one, and the longer one's tail survives past the shorter's end.
# Observed 2026-09-14: a complete JSON line followed by a stray `"}`, and
# `session account` printing a jq parse error over it for a day — a non-live
# login's cache is only rewritten by a render on that login.
#
# The overlap is forced, not raced for: a jq shim on PATH delays one write (the
# filter named in .target) by payload — the longer payload lands first, the
# shorter one lands over it — so a shared temp name corrupts every time, and a
# per-writer name leaves both writes whole. One run per write, since delaying
# the cache write has put the two renders out of step by the time they reach
# the snapshot. The control pins that the shim intercepted both writes of a run;
# without it a filter change would turn the case into a coin toss.
SHIM="$TMP/shim"; mkdir -p "$SHIM"
cat > "$SHIM/jq" <<SHIMEOF
#!/usr/bin/env bash
REAL="$(command -v jq)"
if [ "\${2:-}" = "\$(cat "$SHIM/.target")" ]; then
    input=\$(cat)
    printf '%s\n' "\$2" >> "$SHIM/.hits"
    case "\$input" in *'"session_name": "slow'*) sleep 0.6 ;; *) sleep 0.2 ;; esac
    printf '%s\n' "\$input" | exec "\$REAL" "\$@"
fi
exec "\$REAL" "\$@"
SHIMEOF
chmod +x "$SHIM/jq"
PRA="$TMP/pra.json"; mkpayload "$SID" 0.01 5 5 "$FR" "$WR" "primer" > "$PRA"
PRB="$TMP/prb.json"; mkpayload "$SID" 0.02 6 6 "$FR" "$WR" "primer" > "$PRB"
PFAST="$TMP/pfast.json"; mkpayload "$SID" 0.1 100 100 "$FR" "$WR" "fast, and the longer of the two" > "$PFAST"
PSLOW="$TMP/pslow.json"; mkpayload "$SID" 0.2 1 1 "$FR" "$WR" "slow" > "$PSLOW"
race_run() {  # FILTER DATA_ROOT — two overlapping renders of one login, the named write forced to overlap
    printf '%s\n' "$1" > "$SHIM/.target"
    # One sighting per pane first, so both overlapping renders carry a CHANGED
    # tuple and both write (a first sighting is unowned and writes nothing).
    render "$PRA" SESSION_DATA_DIR="$2" TMUX_PANE=%1 >/dev/null
    render "$PRB" SESSION_DATA_DIR="$2" TMUX_PANE=%2 >/dev/null
    : > "$SHIM/.hits"
    render "$PFAST" SESSION_DATA_DIR="$2" TMUX_PANE=%1 PATH="$SHIM:$PATH" >/dev/null &
    render "$PSLOW" SESSION_DATA_DIR="$2" TMUX_PANE=%2 PATH="$SHIM:$PATH" >/dev/null &
    wait
}
isjson() { jq -e . "$1" >/dev/null 2>&1; }
one_of() { [ "$1" = "$2" ] || [ "$1" = "$3" ]; }
report yes "$(yesno test "$(wc -c < "$PFAST")" -gt "$(wc -c < "$PSLOW")")" \
    "race: (control) the payload that lands first is the longer one"

DR1="$TMP/datarace1"
race_run '{rate_limits, model, version}' "$DR1"
report 2 "$(wc -l < "$SHIM/.hits" | tr -d ' ')" "race: (control) the shim intercepted both cache writes"
CACHER="$DR1/last-status.$ACCT.json"
report yes "$(yesno isjson "$CACHER")" "race: the cache is still one JSON value"
report yes "$(yesno one_of "$(cat "$CACHER")" \
              "$(jq -c '{rate_limits, model, version}' "$PFAST")" \
              "$(jq -c '{rate_limits, model, version}' "$PSLOW")")" \
    "race: ... and byte-identical to one of the two renders' caches, never a splice of both"
report absent "$(if ls "$DR1"/last-status.*.tmp* >/dev/null 2>&1; then echo present; else echo absent; fi)" \
    "race: neither render leaves a temp file beside the cache"

DR2="$TMP/datarace2"
race_run '{session_name}' "$DR2"
report 2 "$(wc -l < "$SHIM/.hits" | tr -d ' ')" "race: (control) the shim intercepted both snapshot writes"
SNAPR="$DR2/sessions/$SID.json"
report yes "$(yesno isjson "$SNAPR")" "race: the snapshot is still one JSON value"
report yes "$(yesno one_of "$(cat "$SNAPR")" '{"session_name":"fast, and the longer of the two"}' '{"session_name":"slow"}')" \
    "race: ... and is one of the two renders' snapshots whole"
report absent "$(if ls "$DR2/sessions"/.*.tmp* >/dev/null 2>&1; then echo present; else echo absent; fi)" \
    "race: neither render leaves a temp file in the snapshot directory"
}

sec_case21() {
echo "--- case 21: one session-log row per changed cost ---"

D21="$TMP/data21"
SLOG21="$D21/session-log.tsv"
P21a="$TMP/p21a.json"; mkpayload "$SID" 0.1234 41 62 "$FR" "$WR" "case twentyone" > "$P21a"
P21b="$TMP/p21b.json"; mkpayload "$SID" 0.5678 41 62 "$FR" "$WR" "case twentyone" > "$P21b"

render "$P21a" SESSION_DATA_DIR="$D21" >/dev/null
report 1 "$(wc -l < "$SLOG21" | tr -d ' ')" "case 21: the first render appends one row"
report 21 "$(awk -F'\t' '{print NF}' "$SLOG21" | sort -u | tr -d '\n ')" \
    "case 21: the row has 21 tab-separated columns"
report "${SID}${TAB}0.1234" "$(awk -F'\t' 'NR==1{printf "%s\t%s", $2, $3}' "$SLOG21")" \
    "case 21: columns 2 and 3 are the session id and the cost to four places"
report "$ACCT" "$(awk -F'\t' 'NR==1{print $21}' "$SLOG21")" \
    "case 21: column 21 is the login the sample belongs to"

render "$P21a" SESSION_DATA_DIR="$D21" >/dev/null
report 1 "$(wc -l < "$SLOG21" | tr -d ' ')" "case 21: an identical second render appends nothing"

render "$P21b" SESSION_DATA_DIR="$D21" >/dev/null
report 2 "$(wc -l < "$SLOG21" | tr -d ' ')" "case 21: a moved cost appends the next row"
report "0.5678" "$(awk -F'\t' 'NR==2{print $3}' "$SLOG21")" "case 21: ... carrying the new cost"
}

sec_case22() {
echo "--- case 22: the snapshot and the pane map ---"

D22="$TMP/data22"
P22="$TMP/p22.json"; mkpayload "$SID" 0.9876 41 62 "$FR" "$WR" "Port the statusline" > "$P22"
render "$P22" SESSION_DATA_DIR="$D22" TMUX_PANE=%42 >/dev/null

SNAP22="$D22/sessions/$SID.json"
report present "$(exists "$SNAP22")" "case 22: the per-session snapshot is written"
report "session_name" "$(jq -r 'keys|join(",")' "$SNAP22")" "case 22: the snapshot carries only session_name"
report "Port the statusline" "$(jq -r '.session_name // empty' "$SNAP22")" \
    "case 22: ... and the title reads back off it, which is all snap_name asks for"
report 600 "$(mode_of "$SNAP22")" "case 22: the snapshot is 600"
report absent "$(if ls "$D22/sessions"/.*.tmp* >/dev/null 2>&1; then echo present; else echo absent; fi)" \
    "case 22: no temporary file is left in the snapshot directory"
report "$SID" "$(cat "$D22/panes/42" 2>/dev/null)" \
    "case 22: the pane map records the session under the data root when TMUX_PANE is set"

D22b="$TMP/data22b"
render "$P22" SESSION_DATA_DIR="$D22b" >/dev/null
report absent "$(exists "$D22b/panes")" "case 22: no pane map outside tmux"
}

sec_case23() {
echo "--- case 23: two panes of one session keep separate limit sidecars ---"

D23="$TMP/data23"
P23a="$TMP/p23a.json"; mkpayload "$SID" 0.1 10 20 "$FR" "$WR" "two panes" > "$P23a"
P23b="$TMP/p23b.json"; mkpayload "$SID" 0.2 30 40 "$FR" "$WR" "two panes" > "$P23b"
P23c="$TMP/p23c.json"; mkpayload "$SID" 0.3 50 60 "$FR" "$WR" "two panes" > "$P23c"

render "$P23a" SESSION_DATA_DIR="$D23" TMUX_PANE=%1 >/dev/null
render "$P23b" SESSION_DATA_DIR="$D23" TMUX_PANE=%2 >/dev/null
report "present present" "$(exists "$D23/sessions/$SID.p1.limits") $(exists "$D23/sessions/$SID.p2.limits")" \
    "case 23: each pane of the same session id gets its own .limits sidecar"
report "10 20 $FR ${WR}${TAB}-" "$(cat "$D23/sessions/$SID.p1.limits")" \
    "case 23: pane 1 holds its own tuple, unowned on first sighting"
report "30 40 $FR ${WR}${TAB}-" "$(cat "$D23/sessions/$SID.p2.limits")" \
    "case 23: pane 2 holds a different tuple"

# The point of the split: one pane advancing must not stamp the other pane's
# stale payload with the live login (that is the 5h-19%-while-capped failure).
render "$P23c" SESSION_DATA_DIR="$D23" TMUX_PANE=%1 >/dev/null
report "50 60 $FR ${WR}${TAB}${ACCT}" "$(cat "$D23/sessions/$SID.p1.limits")" \
    "case 23: a moved tuple in pane 1 becomes owned by the live login"
report "30 40 $FR ${WR}${TAB}-" "$(cat "$D23/sessions/$SID.p2.limits")" \
    "case 23: ... and pane 2's sidecar is untouched"

# The sidecar split is the mechanism; what pane 2 then DISPLAYS is the outcome
# it exists for, and the sidecar assertions above never reach it.
#
# Pane 2 here is replaying a frozen payload whose tuple has never moved, so it
# is unowned — and an unowned payload is untrusted by construction. The rule is
# to show the account's own cache, the newest windows any pane has proved, not
# the numbers this pane happens to be holding. Printing its own 30% would be
# the 2026-08-26 shape exactly: a stale payload presented as current.
line23_p2=$(render "$P23b" SESSION_DATA_DIR="$D23" TMUX_PANE=%2)
report "50% 60%" "$(pcts "$line23_p2")" \
    "case 23: pane 2's unowned re-render displays the account's newest proven windows"
report no "$(yesno has "$line23_p2" '5h 30%')" \
    "case 23: ... never the frozen 30% its own payload carries"
report 50 "$(jq -r '.rate_limits.five_hour.used_percentage' "$D23/last-status.$ACCT.json")" \
    "case 23: ... and that render does not write the cache back down to it"

# The other arm, and the one that needs the per-pane split to work at all: once
# pane 2 has had a proven-fresh render of its own, its sidecar is owned by the
# live login and its re-render shows ITS OWN window state — while pane 1 shows
# pane 1's. Two panes of one session id, two independent readings.
D23b="$TMP/data23b"
P23d="$TMP/p23d.json"; mkpayload "$SID" 0.4 35 41 "$FR" "$WR" "two panes" > "$P23d"
render "$P23a" SESSION_DATA_DIR="$D23b" TMUX_PANE=%1 >/dev/null   # pane 1, first sighting
render "$P23b" SESSION_DATA_DIR="$D23b" TMUX_PANE=%2 >/dev/null   # pane 2, first sighting
render "$P23d" SESSION_DATA_DIR="$D23b" TMUX_PANE=%2 >/dev/null   # pane 2 moves: owned, 35/41
render "$P23c" SESSION_DATA_DIR="$D23b" TMUX_PANE=%1 >/dev/null   # pane 1 moves: owned, cache 50/60
report "35% 41%" "$(pcts "$(render "$P23d" SESSION_DATA_DIR="$D23b" TMUX_PANE=%2)")" \
    "case 23: an owned pane 2 keeps displaying its own windows"
report "50% 60%" "$(pcts "$(render "$P23c" SESSION_DATA_DIR="$D23b" TMUX_PANE=%1)")" \
    "case 23: ... while pane 1 displays its own, in the same session id"
}

sec_displayed() {
echo "--- the displayed rate-limit numbers (the fresh/owned/foreign/stale selection) ---"

# Cases 20-24 assert the files a render writes. These assert the line it PRINTS.
# That is the half both dated incidents in statusline.sh's comments were about —
# the number a person reads off the status bar when deciding whether there is
# budget left — and until now nothing in this suite looked at it.

DS="$TMP/dataseg"
PS1="$TMP/ps1.json"; mkpayload "$SID" 0.1 41 62 "$FR" "$WR" "seg" > "$PS1"
PS2="$TMP/ps2.json"; mkpayload "$SID" 0.2 47 63 "$FR" "$WR" "seg" > "$PS2"
render "$PS1" SESSION_DATA_DIR="$DS" >/dev/null
seg_fresh=$(render "$PS2" SESSION_DATA_DIR="$DS")
report "47% 63%" "$(pcts "$seg_fresh")" \
    "seg: a proven-fresh tuple displays the payload's own percentages"
report yes "$(yesno grep -qE '│5h 47% [0-9]+h[0-9]+m│wk 63% [0-9]+[dh][0-9]+[hm]' <<<"$seg_fresh")" \
    "seg: ... each paired with a countdown, the weekly in days"

# The 2026-08-05 shape: a session whose very first render can already be
# carrying the outgoing login's windows. Unowned means untrusted, so the
# account's own cache is displayed instead of the payload's numbers.
SIDF="99999999-9999-9999-9999-999999999999"
PSF="$TMP/psf.json"; mkpayload "$SIDF" 0.3 3 4 "$FR" "$WR" "seg" > "$PSF"
seg_foreign=$(render "$PSF" SESSION_DATA_DIR="$DS")
report "47% 63%" "$(pcts "$seg_foreign")" \
    "seg: an unowned first sighting displays the account's cache, not the payload's windows"
report no "$(yesno has "$seg_foreign" '5h 3%')" "seg: ... so the foreign 5h number never reaches the line"
report no "$(yesno has "$seg_foreign" 'wk 4%')" "seg: ... nor the foreign weekly one"

# An expired window is flagged, never zeroed. The weekly runs on a fixed
# cadence so it can be stepped forward (marked ~ and ?); the 5h is
# usage-anchored, so its next boundary is unknowable and it says so.
DST="$TMP/dataseg-stale"
PFR=$(( NOW - 7200 )); PWR=$(( NOW - 172800 ))
PSS="$TMP/pss.json"; mkpayload "$SID" 0.1 55 60 "$PFR" "$PWR" "seg" > "$PSS"
seg_stale=$(render "$PSS" SESSION_DATA_DIR="$DST")
report "55%? 60%?" "$(pcts "$seg_stale")" \
    "seg: an expired window keeps its percentage and is marked doubtful"
report yes "$(yesno has "$seg_stale" '│5h 55%?│wk')" \
    "seg: the usage-anchored 5h window keeps its ? with no countdown rather than a projected one"
report yes "$(yesno grep -qE 'wk 60%\? ~[0-9]+d[0-9]+h' <<<"$seg_stale")" \
    "seg: the weekly is stepped forward on its fixed cadence and marked ~"
report no "$(yesno has "$seg_stale" '0h0m')" \
    "seg: ... and neither window counts down to a bare zero"

# No reset timestamp at all is a third state: the percentage is current, the
# countdown is unknown, and nothing is invented for it.
DSN="$TMP/dataseg-noreset"
PSN="$TMP/psn.json"; mkpayload "$SID" 0.1 15 25 0 0 "seg" > "$PSN"
seg_nores=$(render "$PSN" SESSION_DATA_DIR="$DSN")
report "15% 25%" "$(pcts "$seg_nores")" "seg: with no reset timestamp the percentage still renders"
report yes "$(yesno has "$seg_nores" '│5h 15%│wk 25% · ')" "seg: ... with no countdown invented for it"
report no "$(yesno has "$seg_nores" '%?')"  "seg: ... and no ? marker either"

# A window the payload omits entirely is skipped, not rendered as 0% or -1%.
DSA="$TMP/dataseg-absent"
PSA="$TMP/psa.json"
mkpayload "$SID" 0.1 41 25 "$FR" "$WR" "seg" | jq 'del(.rate_limits.five_hour.used_percentage)' > "$PSA"
seg_absent=$(render "$PSA" SESSION_DATA_DIR="$DSA")
report no  "$(yesno has "$seg_absent" '│5h ')"     "seg: a window the payload omits is not rendered at all"
report yes "$(yesno has "$seg_absent" 'wk 25%')" "seg: ... and the other window still is"

# Owned but not proven fresh: per window, the later reset wins, and each
# percentage travels with its own reset so the pair stays coherent. This is the
# idle pane — replaying an elapsed 5h window while the account has since opened
# a new one — and it must show the new window, not the one it is holding.
DSL="$TMP/dataseg-later"
LFR=$(( NOW + 9000 ))
PL1="$TMP/pl1.json"; mkpayload "$SID" 0.1 10 20 "$FR"  "$WR" "seg" > "$PL1"
PL2="$TMP/pl2.json"; mkpayload "$SID" 0.2 30 40 "$FR"  "$WR" "seg" > "$PL2"
PL3="$TMP/pl3.json"; mkpayload "$SID" 0.3 70 80 "$LFR" "$WR" "seg" > "$PL3"
PL4="$TMP/pl4.json"; mkpayload "$SID" 0.4 71 81 "$LFR" "$WR" "seg" > "$PL4"
render "$PL1" SESSION_DATA_DIR="$DSL" TMUX_PANE=%1 >/dev/null    # pane 1, first sighting
render "$PL2" SESSION_DATA_DIR="$DSL" TMUX_PANE=%1 >/dev/null    # pane 1 owned; cache 30/40 @ FR
render "$PL3" SESSION_DATA_DIR="$DSL" TMUX_PANE=%2 >/dev/null    # pane 2 sees a new 5h window
render "$PL4" SESSION_DATA_DIR="$DSL" TMUX_PANE=%2 >/dev/null    # pane 2 fresh; cache 71/81 @ LFR
report 71 "$(jq -r '.rate_limits.five_hour.used_percentage' "$DSL/last-status.$ACCT.json")" \
    "seg: (fixture) the cache now holds the later 5h window"
report "71% 40%" "$(pcts "$(render "$PL2" SESSION_DATA_DIR="$DSL" TMUX_PANE=%1)")" \
    "seg: an owned pane takes the newer 5h window from the cache and keeps its own weekly"
}

sec_case24() {
echo "--- case 24: the credential autosave calls the session beside the statusline ---"

D24="$TMP/data24"
P24="$TMP/p24.json"; mkpayload "$SID" 0.11 41 62 "$FR" "$WR" "autosave" > "$P24"

: > "$CALLS"
render "$P24" SESSION_DATA_DIR="$D24" >/dev/null
report "account save" "$(cat "$CALLS")" \
    "case 24: with no vault entry, the render calls the session beside it with 'account save'"

# A vault entry newer than the live credentials means there is nothing to capture.
: > "$CALLS"
touch "$VAULT/$ACCT.json"
render "$P24" SESSION_DATA_DIR="$D24" >/dev/null
report "" "$(cat "$CALLS")" "case 24: a vault entry newer than .credentials.json calls nothing"

# ... and a login that has since been replaced (a bare /login) is captured again.
: > "$CALLS"
touch -t 202001010000 "$VAULT/$ACCT.json"
render "$P24" SESSION_DATA_DIR="$D24" >/dev/null
report "account save" "$(cat "$CALLS")" "case 24: credentials newer than the vault entry are captured"

# An unknown login has no vault name to write under, so the autosave must not fire.
CFG_UNK="$TMP/cfg-unknown"; mkdir -p "$CFG_UNK"
printf '{}\n' > "$CFG_UNK/.claude.json"
printf '{"claudeAiOauth":{"accessToken":"live-token"}}\n' > "$CFG_UNK/.credentials.json"
: > "$CALLS"
env -i PATH="$PATH" HOME="$FH" TZ=UTC CLAUDE_CONFIG_DIR="$CFG_UNK" \
    SESSION_ACCOUNTS_DIR="$VAULT" SESSION_DATA_DIR="$TMP/data24b" \
    bash "$SHOME/statusline.sh" < "$P24" >/dev/null
report "" "$(cat "$CALLS")" "case 24: an unknown login never calls account save"
report present "$(exists "$TMP/data24b/session-log.tsv")" \
    "case 24: ... and the render still does the rest of its work"
}

# The decision runs detached, so the stub's record is polled for rather than
# read straight after the render returns.
callwait() {  # -> the stub's record once it has a line, or after ~5 s
    local n=0
    while [ ! -s "$CALLS" ] && [ "$n" -lt 25 ]; do sleep 0.2; n=$(( n + 1 )); done
    cat "$CALLS"
}

sec_case26() {
echo "--- case 26: a fresh figure at a window's switch threshold asks for a decision ---"

D26="$TMP/data26"
touch "$VAULT/$ACCT.json"   # newer than the credentials: no autosave call in the record
P26a="$TMP/p26a.json"; mkpayload "$SID" 0.1 90 50 "$FR" "$WR" "switch" > "$P26a"
P26b="$TMP/p26b.json"; mkpayload "$SID" 0.2 91 50 "$FR" "$WR" "switch" > "$P26b"
P26c="$TMP/p26c.json"; mkpayload "$SID" 0.3 91 99 "$FR" "$WR" "switch" > "$P26c"
render "$P26a" SESSION_DATA_DIR="$D26" >/dev/null    # first sighting: unowned, never fresh
: > "$CALLS"
render "$P26b" SESSION_DATA_DIR="$D26" >/dev/null
sleep 1
report "" "$(cat "$CALLS")" "case 26: a fresh figure well below both thresholds asks for nothing"
render "$P26c" SESSION_DATA_DIR="$D26" >/dev/null
report "account auto --trigger usage --sid $SID" "$(callwait)" \
    "case 26: a fresh weekly figure at 99% asks for a decision on the usage trigger"
: > "$CALLS"
render "$P26c" SESSION_DATA_DIR="$D26" >/dev/null
sleep 1
report "" "$(cat "$CALLS")" "case 26: ... and the same figure rendered again asks nothing more"

# Right after a switch, a response that was already in flight still carries the
# outgoing login's windows while the identity names the incoming one. Its
# figure must not ask: the previous figure was owned by another login.
D26s="$TMP/data26s"
render "$P26a" SESSION_DATA_DIR="$D26s" >/dev/null
render "$P26b" SESSION_DATA_DIR="$D26s" >/dev/null    # owned by the first login
: > "$CALLS"
render "$P26c" SESSION_DATA_DIR="$D26s" CLAUDE_CONFIG_DIR="$CFG26" >/dev/null
sleep 1
report "" "$(cat "$CALLS")" \
    "case 26: the first fresh figure after a login switch asks nothing, since the login before owned the one it replaced"

D26o="$TMP/data26o"
render "$P26a" SESSION_DATA_DIR="$D26o" >/dev/null
: > "$CALLS"
render "$P26c" SESSION_DATA_DIR="$D26o" SESSION_AUTO_SWITCH=off >/dev/null
sleep 1
report "" "$(cat "$CALLS")" "case 26: with the switcher off, nothing is asked"
}

sec_case27() {
echo "--- case 27: a fresh figure at 95% of the 5-hour window or 98% of the weekly asks for a compaction ahead of the switch ---"

# Same shape as case 26: a first sighting is never fresh, and the ask runs
# detached, so the stub's record is polled for.
touch "$VAULT/$ACCT.json"
p27() {  # COST FIVE WEEK -> a payload file
    mkpayload "$SID" "$1" "$2" "$3" "$FR" "$WR" "soon" > "$TMP/p27.$1.json"
    printf '%s\n' "$TMP/p27.$1.json"
}
P27a=$(p27 0.1 90 50); P27b=$(p27 0.2 94 50); P27c=$(p27 0.3 95 50)
P27d=$(p27 0.4 50 97); P27e=$(p27 0.5 97 50); P27f=$(p27 0.6 98 50)
P27w98=$(p27 0.9 50 98); P27w99=$(p27 0.95 50 99)

D27="$TMP/data27"
render "$P27a" SESSION_DATA_DIR="$D27" >/dev/null    # first sighting: unowned, never fresh
: > "$CALLS"
render "$P27b" SESSION_DATA_DIR="$D27" >/dev/null
sleep 1
report "" "$(cat "$CALLS")" "case 27: a fresh five-hour figure at 94% asks for nothing"
render "$P27c" SESSION_DATA_DIR="$D27" >/dev/null
report "--switch-soon $ACCT $FR" "$(callwait)" \
    "case 27: a fresh five-hour figure at 95% asks, naming the login and the window's reset"
: > "$CALLS"
render "$P27c" SESSION_DATA_DIR="$D27" >/dev/null
sleep 1
report "" "$(cat "$CALLS")" "case 27: ... and the same figure rendered again asks nothing more"
# The weekly window has its own, higher figures (compaction from 98%, decision
# at 99%): it fills slowly enough that a compaction started at 95% would finish
# long before the switch.
: > "$CALLS"
render "$P27d" SESSION_DATA_DIR="$D27" >/dev/null
sleep 1
report "" "$(cat "$CALLS")" "case 27: a fresh weekly figure at 97% asks for nothing"
render "$P27w98" SESSION_DATA_DIR="$D27" >/dev/null
report "--switch-soon $ACCT $WR" "$(callwait)" \
    "case 27: a fresh weekly figure at 98% asks for a compaction, with the weekly window's reset"
sleep 1
report 1 "$(grep -c . "$CALLS")" "case 27: ... and not for the decision"
: > "$CALLS"
render "$P27e" SESSION_DATA_DIR="$D27" >/dev/null
report "--switch-soon $ACCT $FR" "$(callwait)" \
    "case 27: a five-hour figure between 95% and 98% still asks"

# At 98% of the 5-hour window or 99% of the weekly the decision itself is asked,
# and that is all: its move follows within seconds.
: > "$CALLS"
render "$P27f" SESSION_DATA_DIR="$D27" >/dev/null
report "account auto --trigger usage --sid $SID" "$(callwait)" \
    "case 27: a five-hour figure at 98% asks the decision and not the compaction"
sleep 1
report 1 "$(grep -c . "$CALLS")" "case 27: ... and nothing else"
: > "$CALLS"
render "$P27w99" SESSION_DATA_DIR="$D27" >/dev/null
report "account auto --trigger usage --sid $SID" "$(callwait)" \
    "case 27: a weekly figure at 99% asks the decision and not the compaction"
sleep 1
report 1 "$(grep -c . "$CALLS")" "case 27: ... and nothing else"

# Both windows in their compaction band: the five-hour one's reset names the
# marker; and a window whose reset has already passed names nothing to cover.
D27b="$TMP/data27b"
P27g=$(p27 0.7 95 98)
render "$P27a" SESSION_DATA_DIR="$D27b" >/dev/null
render "$P27b" SESSION_DATA_DIR="$D27b" >/dev/null    # now owned by this login
: > "$CALLS"
render "$P27g" SESSION_DATA_DIR="$D27b" >/dev/null
report "--switch-soon $ACCT $FR" "$(callwait)" "case 27: both windows in their band (5-hour 95%, weekly 98%) name the five-hour window's reset"
D27r="$TMP/data27r"
P27h="$TMP/p27h.json"; mkpayload "$SID" 0.8 96 50 "$(( NOW - 60 ))" "$WR" "soon" > "$P27h"
render "$P27a" SESSION_DATA_DIR="$D27r" >/dev/null
render "$P27b" SESSION_DATA_DIR="$D27r" >/dev/null    # now owned by this login
: > "$CALLS"
render "$P27h" SESSION_DATA_DIR="$D27r" >/dev/null
sleep 1
report "" "$(cat "$CALLS")" "case 27: a window whose reset has already passed asks nothing"

D27o="$TMP/data27o"
render "$P27a" SESSION_DATA_DIR="$D27o" >/dev/null
render "$P27b" SESSION_DATA_DIR="$D27o" >/dev/null    # now owned by this login
: > "$CALLS"
render "$P27c" SESSION_DATA_DIR="$D27o" SESSION_PRE_SWITCH_COMPACT=off >/dev/null
sleep 1
report "" "$(cat "$CALLS")" "case 27: with SESSION_PRE_SWITCH_COMPACT off, nothing is asked"
# A marker written before it was turned off would still compact the sessions
# holding it, so the first fresh figure after that takes it away.
D27m="$TMP/data27m"
render "$P27a" SESSION_DATA_DIR="$D27m" >/dev/null
render "$P27b" SESSION_DATA_DIR="$D27m" >/dev/null    # now owned by this login
printf 'login=%s\nto=other@example.com\nreset=%s\n' "$ACCT" "$FR" > "$CFG/.session-switch-soon"
render "$P27c" SESSION_DATA_DIR="$D27m" >/dev/null
report present "$([ -e "$CFG/.session-switch-soon" ] && echo present || echo absent)" \
    "case 27: a render with the compaction on leaves a marker where it is"
D27n="$TMP/data27n"
render "$P27a" SESSION_DATA_DIR="$D27n" >/dev/null
render "$P27b" SESSION_DATA_DIR="$D27n" >/dev/null    # now owned by this login
render "$P27c" SESSION_DATA_DIR="$D27n" SESSION_PRE_SWITCH_COMPACT=off >/dev/null
report absent "$([ -e "$CFG/.session-switch-soon" ] && echo present || echo absent)" \
    "case 27: ... and with it off, a marker left from before is removed"
# Any render does it, a first sighting that is never fresh included, and the
# switcher turned off does it too: no move is coming for the marker to announce.
printf 'login=%s\nto=other@example.com\nreset=%s\n' "$ACCT" "$FR" > "$CFG/.session-switch-soon"
render "$P27a" SESSION_DATA_DIR="$TMP/data27u" SESSION_AUTO_SWITCH=off >/dev/null
report absent "$([ -e "$CFG/.session-switch-soon" ] && echo present || echo absent)" \
    "case 27: ... as it is with the switcher off, on a render that asks for nothing"
# A marker names the login the box is about to leave. One naming another login
# is a move already made, and a /login writes no .session-login-switch to say
# so: the sessions still holding it would compact on the login they moved to.
printf 'login=other@example.com\nto=%s\nreset=%s\n' "$ACCT" "$FR" > "$CFG/.session-switch-soon"
render "$P27a" SESSION_DATA_DIR="$TMP/data27x" >/dev/null
report absent "$([ -e "$CFG/.session-switch-soon" ] && echo present || echo absent)" \
    "case 27: a marker naming a login that is no longer the live one is removed, with everything on"
rm -f "$CFG/.session-switch-soon"
D27p="$TMP/data27p"
render "$P27a" SESSION_DATA_DIR="$D27p" >/dev/null
render "$P27b" SESSION_DATA_DIR="$D27p" >/dev/null    # now owned by this login
: > "$CALLS"
render "$P27c" SESSION_DATA_DIR="$D27p" SESSION_AUTO_SWITCH=off >/dev/null
sleep 1
report "" "$(cat "$CALLS")" "case 27: with the switcher off, nothing is asked"
D27q="$TMP/data27q"
render "$P27a" SESSION_DATA_DIR="$D27q" >/dev/null
render "$P27b" SESSION_DATA_DIR="$D27q" >/dev/null    # now owned by this login
: > "$CALLS"
render "$P27f" SESSION_DATA_DIR="$D27q" SESSION_PRE_SWITCH_COMPACT=off >/dev/null
report "account auto --trigger usage --sid $SID" "$(callwait)" \
    "case 27: ... and turning the compaction off leaves the decision alone"
D27v="$TMP/data27v"
render "$P27a" SESSION_DATA_DIR="$D27v" >/dev/null
render "$P27b" SESSION_DATA_DIR="$D27v" >/dev/null    # now owned by this login
: > "$CALLS"
render "$P27w98" SESSION_DATA_DIR="$D27v" SESSION_PRE_SWITCH_COMPACT=off >/dev/null
sleep 1
report "" "$(cat "$CALLS")" "case 27: ... and a weekly figure at 98%, short of its decision, asks nothing with the compaction off"

D27s="$TMP/data27s"
render "$P27a" SESSION_DATA_DIR="$D27s" >/dev/null
render "$P27b" SESSION_DATA_DIR="$D27s" >/dev/null    # owned by the first login
: > "$CALLS"
render "$P27c" SESSION_DATA_DIR="$D27s" CLAUDE_CONFIG_DIR="$CFG26" >/dev/null
sleep 1
report "" "$(cat "$CALLS")" \
    "case 27: the first fresh figure after a login switch asks nothing, as for the decision"
}

sec_case25() {
echo "--- case 25: an unreadable lib is a refusal, not a wrong status line ---"

NOLIB="$TMP/shome-nolib"
mkdir -p "$NOLIB/lib"
cp "$SL" "$NOLIB/statusline.sh"
out25=$(env -i PATH="$PATH" HOME="$FH" TZ=UTC CLAUDE_CONFIG_DIR="$CFG" \
        SESSION_DATA_DIR="$TMP/data25" bash "$NOLIB/statusline.sh" < "$P20a" 2>"$TMP/err25")
rc25=$?
report 1 "$rc25" "case 25: a missing lib exits 1"
report "" "$out25" "case 25: ... prints no status line"
report yes "$(yesno test -s "$TMP/err25")" "case 25: ... and says so on stderr"
report yes "$(yesno grep -q 'lib/common.sh' "$TMP/err25")" "case 25: ... naming the file it could not read"
report absent "$(exists "$TMP/data25")" "case 25: ... and writes nothing under the data root"

# The unreadable-file half of the same guard. Root can read a mode-000 file, so
# the case says why it did not run rather than passing for the wrong reason.
UNREAD="$TMP/shome-unreadable"
mkdir -p "$UNREAD/lib"
cp "$SL" "$UNREAD/statusline.sh"
cp "$LIB" "$UNREAD/lib/common.sh"
chmod 000 "$UNREAD/lib/common.sh"
if [ -r "$UNREAD/lib/common.sh" ]; then
    skip "case 25: an unreadable lib" "this user can read a mode-000 file (root?)"
else
    out25b=$(env -i PATH="$PATH" HOME="$FH" TZ=UTC CLAUDE_CONFIG_DIR="$CFG" \
             SESSION_DATA_DIR="$TMP/data25b" bash "$UNREAD/statusline.sh" < "$P20a" 2>"$TMP/err25b")
    rc25b=$?
    report 1 "$rc25b" "case 25: a lib that cannot be read exits 1 as well"
    report "" "$out25b" "case 25: ... printing no status line"
fi
chmod 644 "$UNREAD/lib/common.sh"
}

sec_gitignore() {
echo "--- the data root's .gitignore ---"

# The guard has to be keyed on the FILE, not the directory. Other paths create
# the data root without writing one — the rewake waiter and the compaction hold
# both mkdir the snapshot dir, and the resume queue mkdirs its parent — and a
# directory-keyed guard then never fires again, so a root that first came into
# existence through a hook stays unignored for good.
DG="$TMP/datagi"
mkdir -p "$DG/sessions"                       # a root as another producer leaves it
report absent "$(exists "$DG/.gitignore")" "gitignore: the fixture starts without one (control)"
render "$P20a" SESSION_DATA_DIR="$DG" >/dev/null
report "*" "$(cat "$DG/.gitignore" 2>/dev/null)" \
    "gitignore: a render writes one into a root another producer created"

# Keyed on non-empty, so a truncated file heals on the next render...
: > "$DG/.gitignore"
render "$P20a" SESSION_DATA_DIR="$DG" >/dev/null
report "*" "$(cat "$DG/.gitignore" 2>/dev/null)" "gitignore: an empty one is rewritten"

# ...but an existing one is left alone rather than rewritten every ten seconds.
printf '*\nSTAMP\n' > "$DG/.gitignore"
render "$P20a" SESSION_DATA_DIR="$DG" >/dev/null
report yes "$(yesno grep -q STAMP "$DG/.gitignore")" \
    "gitignore: a populated one is not rewritten on every render"
}

sec_walk() {
echo "--- the entry walk: bounded, and immune to an inherited CDPATH ---"

# A cyclic symlink cannot be exec'd — the kernel refuses to open the chain — so
# the loop is exercised on the shipped bytes directly: extracted by its own
# anchors, seeded with a cyclic path, run under a timeout. The control is the
# same extraction with the bound removed, which must hang; without that, this
# case would pass for any reason at all.
if have timeout; then
    walk=$(sed -n '/while \[ -L "\$_src" \]/,/^done$/p' "$SL")
    report yes "$(yesno has "$walk" 'ls -ld')" "walk: the loop was extracted from the shipped file"
    mkdir -p "$TMP/cyc"
    ln -sfn "$TMP/cyc/b" "$TMP/cyc/a"
    ln -sfn "$TMP/cyc/a" "$TMP/cyc/b"
    { printf 'CDPATH=\n_src=%s\n' "$TMP/cyc/a"; printf '%s\n' "$walk"; } > "$TMP/walk-bounded.sh"
    { printf 'CDPATH=\n_src=%s\n' "$TMP/cyc/a"
      printf '%s\n' "$walk" | sed 's/ && \[ "\$_n" -lt 40 \]//'; } > "$TMP/walk-unbounded.sh"
    timeout 3 bash "$TMP/walk-bounded.sh" >/dev/null 2>&1; rcb=$?
    timeout 3 bash "$TMP/walk-unbounded.sh" >/dev/null 2>&1; rcu=$?
    report no  "$(yesno test "$rcb" = 124)" "walk: a cyclic symlink terminates the walk instead of spinning"
    report yes "$(yesno test "$rcu" = 124)" "walk: ... and without the bound the same input hangs (the control)"
else
    skip "walk: the cycle bound" "no timeout(1) to bound the control with"
fi

# An exported CDPATH makes `cd` resolve a relative directory operand against it
# — and, whenever it uses a CDPATH entry, print the directory it picked. So
# SESSION_HOME becomes a two-line value naming a foreign tree, no lib is found
# at it, and the render dies with no line at all. Loud in the sense that it
# fails rather than lying, but the failure lands on a closed stderr and the
# person just sees a blank status bar. The decoy carries a working lib so the
# case can also assert the foreign one is never the one sourced.
CDR="$TMP/cdroot"
mkdir -p "$CDR/real/shome/lib" "$CDR/decoy/shome/lib"
cp "$SL" "$CDR/real/shome/statusline.sh";  cp "$SDIR"/lib/*.sh "$CDR/real/shome/lib/"
cp "$SL" "$CDR/decoy/shome/statusline.sh"; cp "$SDIR"/lib/*.sh "$CDR/decoy/shome/lib/"
printf '\ntouch "%s/decoy-was-sourced"\n' "$TMP" >> "$CDR/decoy/shome/lib/common.sh"
rm -f "$TMP/decoy-was-sourced"
cd_line=$(cd "$CDR/real" && env -i PATH="$PATH" HOME="$FH" TZ=UTC CDPATH="$CDR/decoy" \
          CLAUDE_CONFIG_DIR="$CFG" SESSION_ACCOUNTS_DIR="$VAULT" SESSION_DATA_DIR="$TMP/datacd" \
          bash shome/statusline.sh < "$P20b")
report absent "$(exists "$TMP/decoy-was-sourced")" \
    "CDPATH: an inherited CDPATH does not resolve SESSION_HOME into a foreign tree"
report yes "$(yesno has "$cd_line" "$MARK")" "CDPATH: ... and the render still produces its line"
}

sec_tag() {
echo "--- the multi-login tag ---"

# The tag exists to say "these windows are not your usual login's". It is
# meaningful only against the machine's primary config dir: compared with a
# hardcoded ~/.claude it would be permanently on for anyone whose config lives
# elsewhere, which is every session on this box.
D26="$TMP/data26"
tag_line=$(render "$P20b" SESSION_DATA_DIR="$D26")
report yes "$(yesno endswith "$tag_line" " · ${CFG##*/}")" \
    "tag: a config dir that is not the primary one is tagged with its directory name"
notag_line=$(render "$P20b" SESSION_DATA_DIR="$D26" SESSION_PRIMARY_CFG="$CFG")
report no "$(yesno endswith "$notag_line" " · ${CFG##*/}")" \
    "tag: the primary config dir renders no tag"
report yes "$(yesno grep -q "$MARK" <<<"$notag_line")" "tag: the untagged line is still a status line"

# A session launched through a borrow link (cfg beside home, both symbolic
# links) names its config dir `cfg` whichever folder it spends from, so the
# link's own name would tag every such session alike: the tag names the folders.
cp -a "$CFG" "$TMP/tag-home"
cp -a "$CFG" "$TMP/tag-primary"
mkdir "$TMP/tag-link"
ln -s "$TMP/tag-home" "$TMP/tag-link/home"
ln -s "$TMP/tag-home" "$TMP/tag-link/cfg"
Dlink="$TMP/data-tag-link"
link_line=$(render "$P20b" SESSION_DATA_DIR="$Dlink" CLAUDE_CONFIG_DIR="$TMP/tag-link/cfg" SESSION_PRIMARY_CFG="$TMP/tag-primary")
report yes "$(yesno endswith "$link_line" " · tag-home")" \
    "tag: a borrow link at home is tagged with its home folder's name"
ln -sfn "$TMP/tag-primary" "$TMP/tag-link/cfg"
moved_line=$(render "$P20b" SESSION_DATA_DIR="$Dlink" CLAUDE_CONFIG_DIR="$TMP/tag-link/cfg" SESSION_PRIMARY_CFG="$TMP/tag-primary")
report yes "$(yesno endswith "$moved_line" " · tag-home→tag-primary")" \
    "tag: a borrowed session shows home→current"

# A symbolic link that is not a borrow link keeps today's tag.
ln -s "$TMP/tag-home" "$TMP/tag-plain"
plain_line=$(render "$P20b" SESSION_DATA_DIR="$Dlink" CLAUDE_CONFIG_DIR="$TMP/tag-plain" SESSION_PRIMARY_CFG="$TMP/tag-primary")
report yes "$(yesno endswith "$plain_line" " · tag-plain")" \
    "tag: a plain symlinked config dir is tagged as before"
}

sec_hold() {
echo "--- the compaction hold ---"

# `session --compact-gate` leaves sessions/<sid>.hold when it holds an automatic
# compaction. Claude Code shows nothing for a blocked compaction, so the line is
# where the hold stays visible until the compaction happens.
DH="$TMP/datahold"; mkdir -p "$DH/sessions"
PH="$TMP/phold.json"; mkpayload "$SID" 0.1 41 62 "$FR" "$WR" "hold" > "$PH"
nohold_line=$(render "$PH" SESSION_DATA_DIR="$DH")
report no "$(yesno has "$nohold_line" 'compaction held')" "hold: no marker, no segment"
: > "$DH/sessions/$SID.hold"
hold_line=$(render "$PH" SESSION_DATA_DIR="$DH")
report yes "$(yesno has "$hold_line" '⏸ compaction held│')" \
    "hold: a marker for this session shows the hold"
report yes "$(yesno has "$hold_line" "$MARK")" "hold: ... on the line that still carries the token count"
report 1 "$(printf '%s\n' "$hold_line" | wc -l | tr -d ' ')" "hold: ... and it is still one line"
: > "$DH/sessions/22222222-2222-2222-2222-222222222222.hold"
rm -f "$DH/sessions/$SID.hold"
report no "$(yesno has "$(render "$PH" SESSION_DATA_DIR="$DH")" 'compaction held')" \
    "hold: another session's marker says nothing about this one"

# `session autocompact off` leaves <config dir>/.session-compact-off/<sid>; the
# line says so ahead of anything else, and it outranks a hold left from before.
rm -f "$DH/sessions/"*.hold
report no "$(yesno has "$(render "$PH" SESSION_DATA_DIR="$DH")" 'compaction off')" "off: no marker, no segment"
mkdir -p "$CFG/.session-compact-off"; : > "$CFG/.session-compact-off/$SID"
off_line=$(render "$PH" SESSION_DATA_DIR="$DH")
report yes "$(yesno has "$off_line" '⏸ compaction off│')" "off: a marker for this session shows it"
report yes "$(yesno has "$off_line" "$MARK")" "off: ... on the line that still carries the token count"
report 1 "$(printf '%s\n' "$off_line" | wc -l | tr -d ' ')" "off: ... and it is still one line"
: > "$DH/sessions/$SID.hold"
both_line=$(render "$PH" SESSION_DATA_DIR="$DH")
report "yes no" "$(yesno has "$both_line" '⏸ compaction off│') $(yesno has "$both_line" 'compaction held')" "off: ... and wins over a hold left from before"
rm -f "$CFG/.session-compact-off/$SID" "$DH/sessions/$SID.hold"
: > "$CFG/.session-compact-off/22222222-2222-2222-2222-222222222222"
report no "$(yesno has "$(render "$PH" SESSION_DATA_DIR="$DH")" 'compaction off')" "off: another session's marker says nothing about this one"
rm -rf "$CFG/.session-compact-off"
}

# Alone: its stand-in runs are `claude -p` processes below whatever claude
# started this suite, and every render another section makes under that same
# claude would list them at the end of its line.
serial_runs() {
echo "--- headless runs the session started ---"

# A `/code-review` run or a tasksync model run the session started ends the
# line while it runs; no other headless run (`claude -p`) is shown. The fixture
# stands in for a session with the process shapes seen on a live one: the
# session is a process whose argv[0] is `claude`, a run sits under a shell of
# its own with the argv `claude -p --safe-mode --model opus <prompt>` (plus the
# `-c` script that keeps the stand-in alive), and the status line runs through
# `/bin/sh -c`, with COLUMNS set where a case gives COLS (Claude Code always
# sets it). Each SPEC given starts one process under a shell below the session,
# kept alive until the render has returned: its argv, words joined by `|`, then
# optionally `>` and the SPEC of a process held below it behind another shell.
# With `-` for the status line the session renders nothing: it holds its
# processes until $HOLD goes, as another session would, and says it is up by
# writing $HOLD.up. A SPEC led by `!` is a script and its arguments, run under
# the argv[0] given first, as a shebang line runs one (the tasks stand-in
# below). With RENDER_AS set, the session acts as Claude Code's
# background-session daemon: the line is rendered by a session it hosts, a
# child whose argv[0] is RENDER_AS, beside the processes it holds.
cat > "$TMP/fake-session.sh" <<'EOF'
start() {  # SPEC -> a process with SPEC's argv, in the background
  local own="${1%%>*}" child="" w
  case "$1" in *'>'*) child="${1#*>}" ;; esac
  case "$own" in
    '!'*) IFS='|' read -r -a w <<< "${own#!}"; ( exec -a "${w[0]}" bash "${w[@]:1}" ) & return ;;
  esac
  IFS='|' read -r -a w <<< "$own"
  ( export CHILD="$child"; exec -a "${w[0]}" bash -c "$HELD" "${w[@]:1}" ) &
}
if [ "$1" = --start ]; then start "$2"; wait; exit; fi
sl=$1; pf=$2; shift 2
export FAKE="$0" RUNNING="$TMP_RUNS/running.$$"
export HELD='if [ -n "$CHILD" ]; then bash "$FAKE" --start "$CHILD" & fi; : > "$RUNNING.up.$$"; while [ -e "$RUNNING" ]; do sleep 0.05; done'
: > "$RUNNING"
want=0
for s in "$@"; do
  bash "$0" --start "$s" &
  r=${s//[!>]/}; want=$((want + 1 + ${#r}))
done
i=0
while [ "$i" -lt 500 ]; do
  n=0; for f in "$RUNNING".up.*; do [ -e "$f" ] && n=$((n + 1)); done
  [ "$n" -ge "$want" ] && break
  sleep 0.02; i=$((i + 1))
done
if [ "$sl" = - ]; then
  : > "$HOLD.up"
  while [ -e "$HOLD" ]; do sleep 0.05; done
elif [ -n "${RENDER_AS:-}" ]; then
  RENDER_AS= bash -c 'exec -a "$1" bash "$0" "$2" "$3"' "$0" "$RENDER_AS" "$sl" "$pf"
else
  /bin/sh -c 'bash "$1" < "$2"' sh "$sl" "$pf"
fi
rm -f "$RUNNING" "$RUNNING".up.*
wait
EOF
# The tasksync CLI makes its model call, `claude -p` with its own system prompt
# and the prompt on stdin, as a child it waits for; run through the shebang
# `/usr/bin/python3`, it is `python3 <dir>/tasks <verb> ...`. The stand-in holds
# until $RUNNING goes; with MARKER set, it first writes there the marker
# tasksync keeps beside a detached run, naming its own pid. A copy named outbox
# stands in for another such program.
mkdir -p "$TMP/opt"
cat > "$TMP/opt/tasks" <<'EOF'
[ -z "${MARKER:-}" ] || printf '{"pid": %s, "started": "00:00:00", "digest": null}' $$ > "$MARKER"
( exec -a claude bash -c ': > "$RUNNING.up.$$"; while [ -e "$RUNNING" ]; do sleep 0.05; done' \
    -p --safe-mode --system-prompt 'Answer the request in the message.' --model sonnet ) &
wait
EOF
cp "$TMP/opt/tasks" "$TMP/opt/outbox"
DR="$TMP/dataruns"; mkdir -p "$DR"
HOLD="$TMP/hold-runs"
render_session() {  # STATUSLINE PAYLOAD [SPEC ...] -> the line of a session running these
    local sl="$1" pf="$2"; shift 2
    env -i PATH="$PATH" HOME="$FH" TZ=UTC \
        CLAUDE_CONFIG_DIR="$CFG" SESSION_ACCOUNTS_DIR="$VAULT" SESSION_DATA_DIR="$DR" \
        TMP_RUNS="$TMP" HOLD="$HOLD" RENDER_AS="${RENDER_AS:-}" ${COLS:+COLUMNS="$COLS"} \
        ${TASKWS:+SESSION_TASK_WORKSPACES="$TASKWS"} \
        bash -c 'exec -a claude bash "$@"' _ "$TMP/fake-session.sh" "$sl" "$pf" ${1+"$@"}
}
run_argv() { printf 'claude|-p|--safe-mode|--model|opus|%s' "$1"; }  # PROMPT -> a run's SPEC
startswith() { case "$1" in "$2"*) return 0 ;; *) return 1 ;; esac; }
PR="$TMP/pruns.json"; mkpayload "$SID" 0.1 41 62 "$FR" "$WR" "runs" > "$PR"
SL_RUNS="$SHOME/statusline.sh"

runs_line=$(render_session "$SL_RUNS" "$PR")
report no "$(yesno has "$runs_line" '⟳')" "runs: a session that started none shows no marker"
report yes "$(yesno has "$runs_line" "$MARK")" "runs: (fixture) the stand-in session renders a status line"
runs_line=$(render_session "$SL_RUNS" "$PR" "$(run_argv '/code-review high 7')")
report yes "$(yesno endswith "$runs_line" '  ⟳ review high')" \
    "runs: a run of /code-review ends the line with the command, shortened to review, and its first argument"
report yes "$(yesno startswith "$runs_line" "$MARK")" "runs: ... and the line still starts where it did"
runs_line=$(render_session "$SL_RUNS" "$PR" "$(run_argv '/code-review high 7')" "$(run_argv '/plan-day prepare')")
report yes "$(yesno endswith "$runs_line" '  ⟳ review high')" \
    "runs: another slash command is not shown"
runs_line=$(render_session "$SL_RUNS" "$PR" "$(run_argv 'summarise this file')")
report no "$(yesno has "$runs_line" '⟳')" "runs: nor a prompt that is no slash command"
runs_line=$(render_session "$SL_RUNS" "$PR" "!python3|$TMP/opt/tasks|push|t1")
report yes "$(yesno endswith "$runs_line" '  ⟳ tasksync')" \
    "runs: a run the tasksync CLI (tasks) started reads tasksync"
runs_line=$(render_session "$SL_RUNS" "$PR" "!Python|$TMP/opt/tasks|push|t1")
report yes "$(yesno endswith "$runs_line" '  ⟳ tasksync')" \
    "runs: ... and so does one under a capitalised interpreter name (macOS framework Python)"
runs_line=$(render_session "$SL_RUNS" "$PR" "!python3|$TMP/opt/outbox|--for|the team")
report no "$(yesno has "$runs_line" '⟳')" "runs: ... and one another program started is not shown"
runs_line=$(render_session "$SL_RUNS" "$PR" "$(run_argv '/code-review high 7')" "!python3|$TMP/opt/tasks|push|t1")
report yes "$(yesno endswith "$runs_line" '  ⟳ review high · tasksync')" "runs: a review and a tasksync run are both named"
runs_line=$(render_session "$SL_RUNS" "$PR" "$(run_argv '/code-review high 7')" "$(run_argv '/code-review high 8')")
report yes "$(yesno endswith "$runs_line" '  ⟳ review high')" "runs: ... and a label two runs share, once"
runs_line=$(render_session "$SL_RUNS" "$PR" 'claude|-p|--add-dir|/tmp|--model|opus|/code-review|--add-dir|/tmp')
report yes "$(yesno endswith "$runs_line" '  ⟳ review')" \
    "runs: a root-level path before the prompt is no command, and an option after it no argument"
runs_lab='review https://example.com/an-organisation/a-repository/pull/12345'
runs_line=$(render_session "$SL_RUNS" "$PR" "$(run_argv "/code-${runs_lab}")")
report yes "$(yesno endswith "$runs_line" "  ⟳ ${runs_lab:0:47}…")" \
    "runs: a long label is cut to 48 characters"
runs_line=$(render_session "$SL_RUNS" "$PR" "$(run_argv "/code-${runs_lab}")" "!python3|$TMP/opt/tasks|push|t1")
report yes "$(yesno endswith "$runs_line" "  ⟳ ${runs_lab:0:47}… · tasksync")" \
    "runs: each label is cut to 48 on its own, so a long first one leaves the next on the marker"
# Built by count rather than by substring: bash's ${v:0:n} counts bytes in the
# C locale the status line runs under, the very mistake this pins.
runs_kanji=""; for _i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29 30 31 32 33 34 35 36 37 38 39 40; do runs_kanji="${runs_kanji}漢"; done
runs_line=$(render_session "$SL_RUNS" "$PR" "$(run_argv "/code-review ${runs_kanji}${runs_kanji}")")
report yes "$(yesno endswith "$runs_line" "  ⟳ review ${runs_kanji}…")" \
    "runs: a multibyte label is cut at 48 characters, never inside one"
runs_line=$(render_session "$SL_RUNS" "$PR" "$(run_argv $'/code-review \033]8;;x\ahigh')")
report no "$(yesno has "$runs_line" $'\033')" "runs: a control character in the prompt never reaches the terminal"
runs_line=$(render_session "$SL_RUNS" "$PR" "$(run_argv $'/code-review hi\xe2\x80\x8bgh\xe2\x80\xae')")
report yes "$(yesno endswith "$runs_line" '  ⟳ review high')" \
    "runs: ... nor a zero-width or bidirectional format character"
runs_line=$(render_session "$SL_RUNS" "$PR" 'claude-monitor|-p|8080')
report no "$(yesno has "$runs_line" '⟳')" "runs: only claude itself counts, not another tool named after it"
runs_line=$(render_session "$SL_RUNS" "$PR" "$(run_argv '/code-review high 7')>$(run_argv '/code-review medium 8')")
report yes "$(yesno endswith "$runs_line" '  ⟳ review high')" \
    "runs: a run started by a run is that run's, not counted here"

# With COLUMNS known the marker is padded to the right edge of the COLUMNS - 4
# cells Claude Code draws, a wide character counting two cells and a link
# escape none, and the rest is cut where it leaves no room. With COLUMNS unset
# the marker follows the rest after two spaces.
width_of() { printf '%s' "$1" | jq -Rrs 'gsub("\u001b\\][^\u0007]*\u0007"; "") | length'; }
runs_line=$(COLS=100 render_session "$SL_RUNS" "$PR" "$(run_argv '/code-review high 7')")
report 96 "$(width_of "$runs_line")" "runs: with COLUMNS=100 the line fills the 96 cells Claude Code draws"
report yes "$(yesno endswith "$runs_line" ' ⟳ review high')" "runs: ... the marker last, at the right edge"
report yes "$(yesno startswith "$runs_line" "$MARK")" "runs: ... and the line starts where it does without one"
PW="$TMP/pruns-wide.json"; jq '.model.display_name = "Fable 5 🚧漢字⚠️🈁"' "$PR" > "$PW"
runs_line=$(COLS=100 render_session "$SL_RUNS" "$PW" "$(run_argv '/code-review high 7')")
report 92 "$(width_of "$runs_line")" \
    "runs: emoji, CJK and a symbol shown as emoji count two cells each (92 code points in 96 cells)"
runs_line=$(COLS=40 render_session "$SL_RUNS" "$PR" "$(run_argv '/code-review high 7')")
report 36 "$(width_of "$runs_line")" "runs: with no room left the rest is cut to fit the marker"
report yes "$(yesno endswith "$runs_line" '…  ⟳ review high')" \
    "runs: ... marked cut, two spaces before the marker"
report yes "$(yesno startswith "$runs_line" "$MARK")" "runs: ... from its end"
WSR="$TMP/wsruns"; mkdir -p "$WSR/tasks/.sync" "$WSR/tasks/t1"
jq -n '{url: "https://example.com/t1", title: "A long task title that runs well past the edge of a narrow line"}' \
    > "$WSR/tasks/t1/identity.json"
PT="$TMP/pruns-task.json"; jq --arg d "$WSR/tasks/t1" '.cwd = $d' "$PR" > "$PT"
runs_line=$(COLS=70 render_session "$SL_RUNS" "$PT" "$(run_argv '/code-review high 7')")
report 66 "$(width_of "$runs_line")" "runs: a cut inside the task link still fits the line"
report yes "$(yesno has "$runs_line" $'\033]8;;\a')" "runs: ... and the link is still closed"
report yes "$(yesno endswith "$runs_line" '  ⟳ review high')" "runs: ... before the marker"
runs_line=$(render_session "$SL_RUNS" "$PR" "$(run_argv '/code-review high 7')")
report yes "$(yesno endswith "$runs_line" '  ⟳ review high')" \
    "runs: with COLUMNS unset the marker follows the rest after two spaces"
report no "$(yesno has "$runs_line" '…')" "runs: ... and nothing is cut"
runs_line=$(COLS=100 render_session "$SL_RUNS" "$PR")
report no "$(yesno has "$runs_line" '⟳')" "runs: ... and with no run there is nothing to pad"
report no "$(yesno endswith "$runs_line" ' ')" "runs: ... not even trailing spaces"

# tasksync runs its model calls from a detached process of its own: `tasks gate`
# and `tasks push` start it and return at once, and it is adopted by init or a
# subreaper, outside the session's tree. Each holds a marker beside its verdict
# cache, tasks/.sync/gate/<key>.running (or .pushing), naming its pid, and
# inherits CLAUDE_CODE_SESSION_ID from the session's Bash. The status line looks
# for those markers in the task workspaces it reads (the one above the working
# directory here) and needs /proc to read the id: the ps branch does not look.
STOP="$TMP/detached"; : > "$STOP"; GATED="$WSR/tasks/.sync/gate"; mkdir -p "$GATED"
( env -i PATH="$PATH" RUNNING="$STOP" MARKER="$GATED/t1.running" CLAUDE_CODE_SESSION_ID="$SID" \
    setsid bash -c 'exec -a python3 bash "$0" gate t1 --inner' "$TMP/opt/tasks" & )
up_count() { local n=0 f; for f in "$1".up.*; do [ -e "$f" ] && n=$((n + 1)); done; echo "$n"; }
i=0; while [ "$(up_count "$STOP")" = 0 ] && [ "$i" -lt 500 ]; do sleep 0.02; i=$((i + 1)); done
report 1 "$(up_count "$STOP")" "runs: (fixture) a detached run is up"
if [ -d /proc/self ]; then
    runs_line=$(render_session "$SL_RUNS" "$PT")
    report yes "$(yesno endswith "$runs_line" '  ⟳ tasksync')" \
        "runs: a detached tasksync run whose marker names a process with this session's id is shown"
    runs_line=$(render_session "$SL_RUNS" "$PR")
    report no "$(yesno has "$runs_line" '⟳')" "runs: ... only from a workspace the status line reads"
    # With no workspace above the working directory there is nothing to scan:
    # an empty entry would glob tasks/.sync/gate/ at the filesystem root. The
    # script discards its stderr, so the scan is watched in a shell trace sent
    # to a descriptor of its own, over one render of the payload; the trace of
    # a glob loop has a line per word it walks.
    scan_globs() {  # [VAR=VAL ...] -> how many marker globs one render walked
        local xt="$TMP/scan.trace"
        env -i PATH="$PATH" HOME="$FH" TZ=UTC CLAUDE_CONFIG_DIR="$CFG" SESSION_ACCOUNTS_DIR="$VAULT" \
            SESSION_DATA_DIR="$DR" "$@" BASH_XTRACEFD=7 bash -x "$SL_RUNS" < "$PR" 7> "$xt" > /dev/null
        grep -c 'for _f in .*tasks/.sync/gate/' "$xt" || true
    }
    report 0 "$(scan_globs)" "runs: ... and outside any workspace no marker is looked for, at the filesystem root or anywhere"
    report yes "$([ "$(scan_globs SESSION_TASK_WORKSPACES="$WSR")" -gt 0 ] && echo yes || echo no)" \
        "runs: ... while a listed workspace is scanned (the control)"
    PT2="$TMP/pruns-task-other.json"; jq '.session_id = "22222222-2222-2222-2222-222222222222"' "$PT" > "$PT2"
    runs_line=$(render_session "$SL_RUNS" "$PT2")
    report no "$(yesno has "$runs_line" '⟳')" "runs: ... and not on a session with another id"
    mv "$GATED/t1.running" "$GATED/t1.pushing"
    runs_line=$(TASKWS="$TMP/none:$WSR" render_session "$SL_RUNS" "$PR")
    report yes "$(yesno endswith "$runs_line" '  ⟳ tasksync')" \
        "runs: ... a push's marker too, in a workspace SESSION_TASK_WORKSPACES lists"
    rm -f "$GATED/t1.pushing"
    printf '{"pid": 999999999, "started": "00:00:00", "digest": null}' > "$GATED/t2.pushing"
    runs_line=$(render_session "$SL_RUNS" "$PT")
    report no "$(yesno has "$runs_line" '⟳')" "runs: ... nor for a marker whose process is gone"
    rm -f "$GATED/t2.pushing"
    # A marker left behind whose pid now names some other process of the session.
    ( env -i PATH="$PATH" STOP="$STOP" MARKER="$GATED/t3.running" CLAUDE_CODE_SESSION_ID="$SID" setsid bash -c \
        'printf "{\"pid\": %s}" $$ > "$MARKER"; : > "$STOP.other"; while [ -e "$STOP" ]; do sleep 0.05; done' & )
    i=0; while [ ! -e "$STOP.other" ] && [ "$i" -lt 500 ]; do sleep 0.02; i=$((i + 1)); done
    runs_line=$(render_session "$SL_RUNS" "$PT")
    report no "$(yesno has "$runs_line" '⟳')" "runs: ... nor for a marker whose pid is now another program's"
    rm -f "$GATED/t3.running" "$STOP.other"
else
    skip "runs: detached runs" "no /proc"
fi
rm -f "$STOP" "$STOP".up.*

# Another session's run is not this one's: one elsewhere on the machine, and
# one of a session below this one, as Claude Code's background-session daemon
# hosts `/fork` and `claude --bg` sessions under the session that started it.
runs_line=$(render_session "$SL_RUNS" "$PR" "claude|daemon|run|--origin|transient>$(run_argv '/code-review medium 9')")
report no "$(yesno has "$runs_line" '⟳')" "runs: a session hosted below this one keeps its runs"
runs_line=$(RENDER_AS='claude bg-spare' render_session "$SL_RUNS" "$PR" "claude bg-spare>$(run_argv '/code-review medium 9')")
report yes "$(yesno has "$runs_line" "$MARK")" "runs: (fixture) a hosted session renders its line"
report no "$(yesno has "$runs_line" '⟳')" "runs: ... and the daemon's other sessions keep theirs"
: > "$HOLD"
render_session - - "$(run_argv '/code-review medium 9')" &
other=$!
i=0; while [ ! -e "$HOLD.up" ] && [ "$i" -lt 500 ]; do sleep 0.02; i=$((i + 1)); done
report present "$(exists "$HOLD.up")" "runs: (fixture) the other session is up"
runs_line=$(render_session "$SL_RUNS" "$PR")
report no "$(yesno has "$runs_line" '⟳')" "runs: another session's run says nothing about this one"
rm -f "$HOLD" "$HOLD.up"
wait "$other"

# Without /proc the same tree comes from one `ps` (macOS). session_have_proc is
# the single platform decision point, so the branch is taken by overriding it in
# a copy of the lib, as the session suite does.
SHOME_PS="$TMP/shome-ps"; cp -R "$SHOME" "$SHOME_PS"
printf '\nsession_have_proc() { return 1; }\n' >> "$SHOME_PS/lib/common.sh"
SL_RUNS="$SHOME_PS/statusline.sh"
runs_line=$(render_session "$SL_RUNS" "$PR" "$(run_argv '/code-review high 7')" "$(run_argv '/plan-day prepare')")
report yes "$(yesno endswith "$runs_line" '  ⟳ review high')" \
    "runs: without /proc, ps finds the same runs"
runs_line=$(render_session "$SL_RUNS" "$PR")
report no "$(yesno has "$runs_line" '⟳')" "runs: ... and none where there are none"
runs_line=$(render_session "$SL_RUNS" "$PR" 'claude|-p|--add-dir|/tmp|--model|opus|/code-review|--add-dir|/tmp')
report yes "$(yesno endswith "$runs_line" '  ⟳ review')" "runs: ... reads the prompt past a path the same way"
runs_line=$(render_session "$SL_RUNS" "$PR" "!python3|$TMP/opt/tasks|push|t1")
report yes "$(yesno endswith "$runs_line" '  ⟳ tasksync')" "runs: ... and names a tasksync run the same way"
runs_line=$(render_session "$SL_RUNS" "$PR" "!Python|$TMP/opt/tasks|push|t1")
report yes "$(yesno endswith "$runs_line" '  ⟳ tasksync')" "runs: ... under a capitalised interpreter name too"
runs_line=$(render_session "$SL_RUNS" "$PR" "claude|daemon|run|--origin|transient>$(run_argv '/code-review medium 9')")
report no "$(yesno has "$runs_line" '⟳')" "runs: ... and leaves a hosted session's runs to it"
}

sec_facts() {
echo "--- the compaction facts: tokens, window and the ceiling where Claude Code compacts ---"

# sessions/<sid>.ctx is one line, `TOKENS WINDOW CEILING`, rewritten on every
# render: what the current request carried (input, cache and output tokens), the
# model's window, and the context size at which Claude Code starts an automatic
# compaction (the effective auto-compact window less 33,000; `-` when it never
# does or the settings cannot be read). The PreCompact and PostToolBatch hooks
# read it instead of the settings, which is why it is rewritten rather than
# cached: the hooks run after every tool batch.
CFGX="$TMP/cfgx"; mkdir -p "$CFGX"; cp "$CFG/.claude.json" "$CFGX/.claude.json"
WORKX="$FH/work"; mkdir -p "$WORKX/.claude"
PX="$TMP/pctx.json"; mkpayload "$SID" 0.1 41 62 "$FR" "$WR" "ctx" > "$PX"
settings_at() {  # FILE JSON — write one settings file
    mkdir -p "$(dirname "$1")"; printf '%s\n' "$2" > "$1"
}
clear_settings() { rm -f "$CFGX/settings.json" "$WORKX/.claude/settings.json" "$WORKX/.claude/settings.local.json"; }
ctx_of() {  # PAYLOAD [VAR=VAL ...] — render, then the sidecar's line
    local pf="$1"; shift
    local d; d=$(mktemp -d "$TMP/dctx.XXXXXX")
    render "$pf" SESSION_DATA_DIR="$d" CLAUDE_CONFIG_DIR="$CFGX" ${1+"$@"} >/dev/null
    cat "$d/sessions/$SID.ctx" 2>/dev/null
}
clear_settings
report "57785 1000000 367000" "$(ctx_of "$PX")" \
    "ctx: the request's tokens (input, cache write, cache read, output), the window, and with no settings the 400,000 that auto means on a 1M model, less 33,000"
DCX=$(mktemp -d "$TMP/dctx.XXXXXX")
render "$PX" SESSION_DATA_DIR="$DCX" CLAUDE_CONFIG_DIR="$CFGX" >/dev/null
report 600 "$(mode_of "$DCX/sessions/$SID.ctx")" "ctx: the sidecar is 600"
report absent "$(if ls "$DCX/sessions"/.*.ctx.* >/dev/null 2>&1; then echo present; else echo absent; fi)" \
    "ctx: no temporary file is left behind"

settings_at "$CFGX/settings.json" '{"autoCompactWindow": 500000}'
report "57785 1000000 467000" "$(ctx_of "$PX")" "ctx: a top-level autoCompactWindow moves the ceiling"
settings_at "$CFGX/settings.json" '{"autoCompactWindow": 500000, "modelSettings": {"claude-fable-5": {"autoCompactWindow": 300000}}}'
report "57785 1000000 267000" "$(ctx_of "$PX")" "ctx: the model's own entry beats the top-level key in the same file"
settings_at "$CFGX/settings.json" '{"modelSettings": {"claude-opus-5-5": {"autoCompactWindow": 300000}}}'
report "57785 1000000 367000" "$(ctx_of "$PX")" "ctx: another model's entry says nothing about this one"
settings_at "$CFGX/settings.json" '{"modelSettings": {"claude-fable-5": {"autoCompactWindow": 300000}}}'
report "57785 1000000 267000" "$(ctx_of "$(jq '.model.id = "claude-fable-5[1m]"' "$PX" > "$TMP/pctx1m.json"; echo "$TMP/pctx1m.json")")" \
    "ctx: a [1m] model id finds the entry under the canonical name"
report "57785 1000000 267000" "$(ctx_of "$(jq '.model.id = "claude-fable-5-20260901"' "$PX" > "$TMP/pctxd.json"; echo "$TMP/pctxd.json")")" \
    "ctx: ... and so does a date-suffixed one"

settings_at "$CFGX/settings.json" '{"autoCompactWindow": 500000}'
settings_at "$WORKX/.claude/settings.json" '{"autoCompactWindow": 400000}'
report "57785 1000000 367000" "$(ctx_of "$PX")" "ctx: the project's settings beat the user's"
settings_at "$WORKX/.claude/settings.local.json" '{"autoCompactWindow": 300000}'
report "57785 1000000 267000" "$(ctx_of "$PX")" "ctx: ... and the project's local settings beat both"
settings_at "$WORKX/.claude/settings.local.json" '{"autoCompactWindow": "auto"}'
report "57785 1000000 367000" "$(ctx_of "$PX")" "ctx: \"auto\" in a higher file means auto, whatever a lower file says"
clear_settings
settings_at "$CFGX/settings.json" '{"autoCompactWindow": 1000000}'
report "57785 1000000 967000" "$(ctx_of "$PX")" "ctx: an explicit window of the model's whole 1,000,000 is its own, not auto's 400,000"
settings_at "$CFGX/settings.json" '{"autoCompactWindow": 2000000}'
report "57785 1000000 967000" "$(ctx_of "$PX")" "ctx: a window beyond the model's is capped at it"
settings_at "$CFGX/settings.json" '{"autoCompactWindow": 50000}'
report "57785 1000000 67000" "$(ctx_of "$PX")" "ctx: ... and one under 100,000 is raised to it"
settings_at "$CFGX/settings.json" '{"autoCompactWindow": 500000, "autoCompactEnabled": false}'
report "57785 1000000 -" "$(ctx_of "$PX")" "ctx: autoCompactEnabled false means no ceiling"
settings_at "$CFGX/settings.json" '{"autoCompactWindow": 500000}'
report "57785 1000000 167000" "$(ctx_of "$PX" CLAUDE_CODE_AUTO_COMPACT_WINDOW=200000)" \
    "ctx: CLAUDE_CODE_AUTO_COMPACT_WINDOW beats every settings file"
report "57785 1000000 -" "$(ctx_of "$PX" DISABLE_AUTO_COMPACT=1)" "ctx: DISABLE_AUTO_COMPACT means no ceiling"
for v in true TRUE yes On; do
    report "57785 1000000 -" "$(ctx_of "$PX" DISABLE_AUTO_COMPACT=$v)" "ctx: ... DISABLE_AUTO_COMPACT=$v too, as Claude Code reads it"
done
report "57785 1000000 467000" "$(ctx_of "$PX" DISABLE_AUTO_COMPACT=0)" "ctx: DISABLE_AUTO_COMPACT=0 is off"
report "57785 1000000 467000" "$(ctx_of "$PX" DISABLE_AUTO_COMPACT=10)" "ctx: ... and so is a value that merely contains a 1"
report "57785 1000000 -" "$(ctx_of "$PX" DISABLE_COMPACT=1)" "ctx: DISABLE_COMPACT means no ceiling"
report "57785 1000000 67000" "$(ctx_of "$PX" CLAUDE_CODE_AUTO_COMPACT_WINDOW=500k)" \
    "ctx: the variable is read as parseInt does: 500k is 500, raised to 100,000"
settings_at "$CFGX/settings.json" '{"autoCompactEnabled": false}'
report "57785 1000000 -" "$(ctx_of "$PX" CLAUDE_CODE_AUTO_COMPACT_WINDOW=500000)" \
    "ctx: the variable moves the window, never the on/off switch"
settings_at "$CFGX/settings.json" '{"autoCompactWindow": 500000}'
settings_at "$WORKX/.claude/settings.json" '{"autoCompactWindow": 400000}'
mkdir -p "$WORKX/sub"
report "57785 1000000 367000" "$(ctx_of "$(jq --arg c "$WORKX/sub" --arg p "$WORKX" '.cwd = $c | .workspace.current_dir = $c | .workspace.project_dir = $p' "$PX" > "$TMP/pctxsub.json"; echo "$TMP/pctxsub.json")")" \
    "ctx: the project's settings are found from the project directory, not from wherever the agent has moved to"
rm -f "$WORKX/.claude/settings.json"
settings_at "$CFGX/settings.json" '{not json'
report "57785 1000000 -" "$(ctx_of "$PX")" "ctx: settings that do not parse leave the ceiling unknown, not guessed"
clear_settings
report "57785 200000 167000" "$(ctx_of "$(jq '.context_window.context_window_size = 200000' "$PX" > "$TMP/pctx200.json"; echo "$TMP/pctx200.json")")" \
    "ctx: the window is the payload's own, so a 200k model compacts at 167,000"
settings_at "$CFGX/settings.json" '{"autoCompactWindow": "auto"}'
report "57785 200000 167000" "$(ctx_of "$TMP/pctx200.json")" "ctx: \"auto\" on a 200k model is the model's own window"
clear_settings
report "57785 2000000 367000" "$(ctx_of "$(jq '.context_window.context_window_size = 2000000' "$PX" > "$TMP/pctx2m.json"; echo "$TMP/pctx2m.json")")" \
    "ctx: auto is 400,000 on any model whose window is 1,000,000 or more"
report "57785 0 -" "$(ctx_of "$(jq 'del(.context_window.context_window_size)' "$PX" > "$TMP/pctxnw.json"; echo "$TMP/pctxnw.json")")" \
    "ctx: a payload without a window leaves the ceiling unknown"
PXN="$TMP/pctxn.json"; jq '.session_id = "-"' "$PX" > "$PXN"
DCXN=$(mktemp -d "$TMP/dctx.XXXXXX")
render "$PXN" SESSION_DATA_DIR="$DCXN" CLAUDE_CONFIG_DIR="$CFGX" >/dev/null
report 0 "$(ls "$DCXN/sessions" 2>/dev/null | grep -c 'ctx$' || true)" "ctx: a payload with no session id writes none"
}

sec_task() {
echo "--- the task segment ---"

# The tasksync task the session is on, anchored on a link to its Notion row.
# Fixture: a workspace (the `tasks/.sync` marker is what makes it one), a synced
# task with the real shape of an identity.json, one with a short title, and a
# draft — a folder with a task.md and no identity.json, the case the session-task
# pointer exists for. The payload's cwd is what the render walks, so each case
# sets it; the render walks up from there and reads nothing else.
#
# CROSS-LANGUAGE CONTRACT. `tasks/.sync/session-task.json` is written by
# tasksync's `Store.mark_session_task` (tasksync/tasksync/store.py): one record
# per session id, `{slug, at}`. The render reads `slug`, and `at` (epoch seconds)
# to choose between workspaces when SESSION_TASK_WORKSPACES lists more. If that
# file moves or its shape changes, this fixture is the place that has to move
# with it — the pointer cases below are what fail when the two sides disagree.
WS="$TMP/ws"; mkdir -p "$WS/tasks/.sync"
TSLUG="2026-08-26-bias-adjustment-for-incomplete-judging-partial-pooling-acros"
TURL="https://app.notion.com/p/Bias-adjustment-aa000000000000000000000000000000"
SSLUG="2026-08-01-improvements-to-the-app"
DSLUG="2026-09-01-a-fresh-draft"
mkdir -p "$WS/tasks/$TSLUG/notes" "$WS/tasks/$SSLUG" "$WS/tasks/$DSLUG"
jq -n --arg s "$TSLUG" --arg u "$TURL" \
   '{page_id:"aa000000000000000000000000000000", url:$u, slug:$s,
     title:"Bias adjustment for incomplete judging: partial pooling across events, unpaired reviews, late rescoring",
     db_id:"22000000000000000000000000000000", stage:1, last_session:null, relations:{}}' \
   > "$WS/tasks/$TSLUG/identity.json"
jq -n --arg s "$SSLUG" \
   '{page_id:"1a000000000000000000000000000000", url:"https://app.notion.com/p/short", slug:$s,
     title:"Improvements to the app", db_id:"22000000000000000000000000000000", stage:1,
     last_session:null, relations:{}}' > "$WS/tasks/$SSLUG/identity.json"
printf -- '---\nstatus: "Not Started"\n---\n\n# A fresher draft about Zoë’s réunion, whose H1 runs past forty characters\n\nbody\n' \
   > "$WS/tasks/$DSLUG/task.md"
at_cwd() {  # CWD OUT — the case-20 payload with its cwd moved
    mkpayload "$SID" 0.1 41 62 "$FR" "$WR" "task seg" \
        | jq --arg c "$1" '.cwd = $c | .workspace.current_dir = $c' > "$2"
}
pointer() {  # SLUG — what tasksync's mark_session_task writes for $SID
    jq -n --arg k "$SID" --arg s "$1" --argjson t "$NOW" '{($k): {slug: $s, at: $t}}' \
        > "$WS/tasks/.sync/session-task.json"
}
no_pointer() { rm -f "$WS/tasks/.sync/session-task.json"; }
DT="$TMP/datatask"
LINK=$(printf ' · \033]8;;%s\a%s ↗\033]8;;\a' "$TURL" "Bias adjustment for incomplete judging")

# The folder rule: a session whose working directory is inside a task folder is
# on that task, wherever inside it. The title is the row's headline — the part
# before ": " — anchored as an OSC 8 link with the BEL terminator Claude Code's
# own link helpers use, and marked ↗ so a linked title is tellable from a plain one.
no_pointer
PT1="$TMP/pt1.json"; at_cwd "$WS/tasks/$TSLUG/notes" "$PT1"
seg_in=$(render "$PT1" SESSION_DATA_DIR="$DT")
report yes "$(yesno has "$seg_in" "$LINK")" \
    "task: a cwd inside a task folder links the row's headline to its Notion url"
report 1 "$(printf '%s\n' "$seg_in" | wc -l | tr -d ' ')" "task: ... and the render is still one line"
report yes "$(yesno has "$seg_in" "${LINK} · ${CFG##*/}")" \
    "task: ... placed after the rate-limit windows and before the login tag"

# Nothing says which task: the workspace root, no pointer.
PT2="$TMP/pt2.json"; at_cwd "$WS" "$PT2"
seg_none=$(render "$PT2" SESSION_DATA_DIR="$DT")
report no "$(yesno has "$seg_none" ']8;;')" "task: at the workspace root with no pointer, no link"
report no "$(yesno has "$seg_none" 'Bias adjustment')" "task: ... and no title"
report yes "$(yesno has "$seg_none" "$MARK")" "task: ... while the rest of the line renders"

# The pointer: `tasks new` / `tasks log` / adopt record the session's task, so a
# session at the repo root — the usual place — shows it from the moment the row
# or the draft exists, beat or no beat.
pointer "$TSLUG"
seg_ptr=$(render "$PT2" SESSION_DATA_DIR="$DT")
report yes "$(yesno has "$seg_ptr" "$LINK")" \
    "task: the session-task pointer names the task from the workspace root"

# The folder wins over the pointer: being inside a folder is a fact about the
# session now; the pointer is what it last did.
pointer "$DSLUG"
seg_both=$(render "$PT1" SESSION_DATA_DIR="$DT")
report yes "$(yesno has "$seg_both" "$LINK")" "task: a cwd inside a task folder wins over the pointer"
report no  "$(yesno has "$seg_both" 'fresher draft')" "task: ... and the pointer's task is not shown"

# A draft has no identity.json and no row: its task.md H1, clipped, unlinked.
# The clip is by code point (jq), so the accented and curly characters survive a
# C-locale render; the cut lands at a word boundary and drops the trailing comma.
seg_draft=$(render "$PT2" SESSION_DATA_DIR="$DT")
report yes "$(yesno has "$seg_draft" ' · ⬜ A fresher draft about Zoë’s réunion… · ')" \
    "task: a draft shows its H1, clipped at a word boundary with an ellipsis, after its status badge"
report no "$(yesno has "$seg_draft" ']8;;')" "task: ... with no link, since a draft has no row"
report no "$(yesno has "$seg_draft" '↗')"    "task: ... and no link marker"

# A short title is shown whole, linked.
pointer "$SSLUG"
seg_short=$(render "$PT2" SESSION_DATA_DIR="$DT")
report yes "$(yesno has "$seg_short" "$(printf '\a%s ↗\033]8;;' 'Improvements to the app')")" \
    "task: a title under the clip is shown whole"

# The pointer can outlive its folder, and can be garbage: neither shows anything,
# and neither costs the line.
pointer "2026-01-01-a-folder-that-was-deleted"
seg_gone=$(render "$PT2" SESSION_DATA_DIR="$DT")
report no  "$(yesno has "$seg_gone" 'deleted')" "task: a pointer to a vanished folder shows nothing"
report yes "$(yesno has "$seg_gone" "$MARK")"    "task: ... and the line still renders"
printf 'not json' > "$WS/tasks/.sync/session-task.json"
seg_bad=$(render "$PT2" SESSION_DATA_DIR="$DT")
report yes "$(yesno has "$seg_bad" "$MARK")" "task: a malformed pointer file still renders the line"
report no  "$(yesno has "$seg_bad" ']8;;')" "task: ... with no link invented"

# Outside any workspace nothing is shown unless SESSION_TASK_WORKSPACES lists
# workspaces to read the pointer from: no other environment variable does what
# it does — not even the one an earlier build read (its name is spelled in two
# pieces so that this file itself carries no reference to it).
pointer "$TSLUG"
PT3="$TMP/pt3.json"; at_cwd "$FH" "$PT3"
seg_out=$(render "$PT3" SESSION_DATA_DIR="$DT" "AP""ART_WORKSPACE=$WS")
report no "$(yesno has "$seg_out" ']8;;')" "task: outside any workspace nothing is shown, whatever other variable the environment names"

# A session whose task lives in another workspace than the one it works in (or
# in none): each listed workspace's pointer is read beside the one above the
# cwd, and the most recent record for this session wins, wherever it is listed.
# A listed path that is no workspace is skipped, and another session's newer
# record is not this session's.
WS2="$TMP/ws2"; W2SLUG="2026-10-06-a-second-store-task"
mkdir -p "$WS2/tasks/.sync" "$WS2/tasks/$W2SLUG"
printf -- '---\nstatus: "Done"\n---\n\n# A task in the second store\n' > "$WS2/tasks/$W2SLUG/task.md"
pointer2() {  # AT — $SID's pointer in the second workspace, recorded at AT, beside a later one of another session
    jq -n --arg k "$SID" --arg s "$W2SLUG" --argjson t "$1" \
        '{($k): {slug: $s, at: $t}, "another-session": {slug: "elsewhere", at: ($t + 3600)}}' \
        > "$WS2/tasks/.sync/session-task.json"
}
pointer2 $(( NOW - 60 ))
seg_cfg=$(render "$PT3" SESSION_DATA_DIR="$DT" SESSION_TASK_WORKSPACES="$TMP/nowhere:$WS:$WS2")
report yes "$(yesno has "$seg_cfg" "$LINK")" "task: outside every workspace, a listed workspace's pointer names the task"
report no  "$(yesno has "$seg_cfg" 'second store')" "task: ... the most recent one winning though an older one is listed after it"
pointer2 $(( NOW + 60 ))
seg_cfg2=$(render "$PT3" SESSION_DATA_DIR="$DT" SESSION_TASK_WORKSPACES="$WS2:$WS")
report yes "$(yesno has "$seg_cfg2" ' · ✅ A task in the second store')" "task: ... and though an older one is listed before it"
seg_cfg3=$(render "$PT2" SESSION_DATA_DIR="$DT" SESSION_TASK_WORKSPACES="$WS2")
report yes "$(yesno has "$seg_cfg3" ' · ✅ A task in the second store')" "task: inside a workspace, a newer pointer in a listed one wins over its own"
seg_cfg4=$(render "$PT1" SESSION_DATA_DIR="$DT" SESSION_TASK_WORKSPACES="$WS2")
report yes "$(yesno has "$seg_cfg4" "$LINK")" "task: ... while a cwd inside a task folder still wins over every pointer"
pointer2 $(( NOW - 60 ))
seg_cfg5=$(render "$PT2" SESSION_DATA_DIR="$DT" SESSION_TASK_WORKSPACES="$WS2")
report yes "$(yesno has "$seg_cfg5" "$LINK")" "task: ... and an older listed pointer loses to the workspace's own"
seg_glob=$(render "$PT3" SESSION_DATA_DIR="$DT" SESSION_TASK_WORKSPACES="$TMP/ws*")
report yes "$(yesno has "$seg_glob" "$LINK")" "task: a glob entry expands to the workspaces it matches"
pointer2 $(( NOW + 60 ))
seg_glob2=$(render "$PT3" SESSION_DATA_DIR="$DT" SESSION_TASK_WORKSPACES="$TMP/ws*")
report yes "$(yesno has "$seg_glob2" ' · ✅ A task in the second store')" "task: ... every one of them"
rm -rf "$WS2"

# The pointer names a folder, never a path: a slug carrying "/" or starting with
# "." must not resolve a folder outside tasks/ — the file is plain JSON on disk,
# and what tasksync never writes a hand edit still can.
mkdir -p "$TMP/outside"
jq -n '{page_id:"2b000000000000000000000000000000", url:"https://elsewhere.example/row", slug:"outside",
        title:"A folder outside tasks", db_id:"d", stage:1, last_session:null, relations:{}}' \
   > "$TMP/outside/identity.json"
pointer "../../outside"
seg_trav=$(render "$PT2" SESSION_DATA_DIR="$DT")
report no "$(yesno has "$seg_trav" 'outside')" "task: a pointer slug carrying a path resolves nothing"
report no "$(yesno has "$seg_trav" 'elsewhere')" "task: ... and links nowhere"
pointer ".sync"
seg_dot=$(render "$PT2" SESSION_DATA_DIR="$DT")
report no "$(yesno has "$seg_dot" ']8;;')" "task: a dot-prefixed pointer slug resolves nothing"

# A title with a line break cannot retarget the link: the url is read before
# the title and the title is flattened, as tasksync flattens it on the way in.
NSLUG="2026-08-02-newline-title"
mkdir -p "$WS/tasks/$NSLUG"
jq -n --arg s "$NSLUG" \
   '{page_id:"3c000000000000000000000000000000", url:"https://app.notion.com/p/real-row", slug:$s,
     title:"Fix the thing\nhttps://evil.example/pwn", db_id:"d", stage:1, last_session:null, relations:{}}' \
   > "$WS/tasks/$NSLUG/identity.json"
pointer "$NSLUG"
seg_nl=$(render "$PT2" SESSION_DATA_DIR="$DT")
report yes "$(yesno has "$seg_nl" "$(printf ']8;;https://app.notion.com/p/real-row\aFix the thing https://evil.example/pwn ↗')")" \
    "task: a title with a line break keeps the row's url and is shown flattened"
report 1 "$(printf '%s\n' "$seg_nl" | wc -l | tr -d ' ')" "task: ... on one line"

# The pointer is per session: another session's record is not this one's task.
jq -n --arg s "$TSLUG" --argjson t "$NOW" '{"99999999-9999-9999-9999-999999999999": {slug: $s, at: $t}}' \
    > "$WS/tasks/.sync/session-task.json"
seg_other=$(render "$PT2" SESSION_DATA_DIR="$DT")
report no "$(yesno has "$seg_other" ']8;;')" "task: another session's pointer is not this session's task"

echo "--- the task badge: status, priority and due date ---"

# task.md's frontmatter carries the row's state for a synced task and a draft
# alike, each value a JSON string (tasksync's own format; the vocabulary is the
# Notion Tasks database's). It shows between the separator and the title: the
# status and the priority's colour as emoji, then the days to the due date,
# negative once past, counted from today in the render's time zone, which the
# suite pins to UTC.
pointer "$TSLUG"
BODY=$(printf '\033]8;;%s\a%s ↗\033]8;;\a' "$TURL" "Bias adjustment for incomplete judging")
day() { jq -rn --argjson n "$1" 'now + $n * 86400 | strftime("%Y-%m-%d")'; }
fm() {  # FRONTMATTER — the synced task's task.md, carrying that frontmatter
    printf -- '---\n%s\n---\n\n# Bias adjustment for incomplete judging\n\nbody\n' "$1" > "$WS/tasks/$TSLUG/task.md"
}
badge() { render "$PT2" SESSION_DATA_DIR="$DT"; }

fm "status: \"In Progress\"
priority: \"HIGH\"
project: [\"Judging\"]
due_date: \"$(day 2)\""
b_open=$(badge)
report yes "$(yesno has "$b_open" " · 🚧🔴 2d $BODY")" \
    "badge: an open task shows status, priority and days to its due date ahead of the linked title"
report 1 "$(printf '%s\n' "$b_open" | wc -l | tr -d ' ')" "badge: ... on one line"

fm "status: \"Not Started\"
priority: \"MED-LOW\"
due_date: \"$(day 0)\""
report yes "$(yesno has "$(badge)" " · ⬜🟢 0d $BODY")" "badge: a task due today is due in 0d"

fm "status: \"Blocked\"
priority: \"MED-HIGH\"
due_date: \"$(day -3)\""
report yes "$(yesno has "$(badge)" " · ⛔🟠 -3d $BODY")" "badge: a task past its due date counts the days it is late as negative"

fm "status: \"Done\"
priority: \"MEDIUM\"
due_date: \"$(day -3)\""
report yes "$(yesno has "$(badge)" " · ✅🟡 $BODY")" "badge: a closed task shows no due date"
fm "status: \"Archived\"
priority: \"LOW\"
due_date: \"$(day 4)\""
report yes "$(yesno has "$(badge)" " · 📦🔵 $BODY")" "badge: ... nor does an archived one"

fm "status: \"backlog\"
priority: \"\"
due_date: \"$(day 1)T14:00:00.000+02:00\""
report yes "$(yesno has "$(badge)" " · 📥 1d $BODY")" \
    "badge: status is matched in any case, an empty priority shows nothing, a timed due date counts by its date"

fm "status: \"In Review\"
due_date: \"$(day -5) → $(day 4)\""
report yes "$(yesno has "$(badge)" " · 👀 4d $BODY")" "badge: a due date range is due at its end"

fm "due_date: \"$(day 6)\""
report yes "$(yesno has "$(badge)" " · 6d $BODY")" "badge: a due date with no status or priority stands alone ahead of the title"

for st in Scheduled:⏳ Rolling:🔁 Paused:💤; do
    fm "status: \"${st%%:*}\""
    report yes "$(yesno has "$(badge)" " · ${st#*:} $BODY")" "badge: ${st%%:*} is ${st#*:}"
done

fm "status: \"Someday\"
priority: \"URGENT\"
due_date: \"next week\""
b_odd=$(badge)
report yes "$(yesno has "$b_odd" " · $BODY")" "badge: values outside the vocabulary show nothing, and the title keeps its place"
report yes "$(yesno has "$b_odd" "$MARK")" "badge: ... while the rest of the line renders"

printf '# Bias adjustment for incomplete judging\n\nstatus: "Done"\n' > "$WS/tasks/$TSLUG/task.md"
report yes "$(yesno has "$(badge)" " · $BODY")" "badge: a task.md with no frontmatter shows no badge"
printf -- '---\nstatus: "Done"\n\n# never closed\n' > "$WS/tasks/$TSLUG/task.md"
report yes "$(yesno has "$(badge)" " · $BODY")" "badge: ... nor does one whose frontmatter is never closed"
rm -f "$WS/tasks/$TSLUG/task.md"
}

run_sections

echo
echo "$pass passed, $fail failed, $skipped skipped"
[ "$fail" -eq 0 ]
