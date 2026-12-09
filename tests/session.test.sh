#!/usr/bin/env bash
# Suite for the session CLI: bash tests/session.test.sh
# Its sections run side by side (tests/sections.sh); SESSION_TEST_JOBS=1 runs them in file order.
#
# Cases 1 and 13 are lint tripwires over every shipped script: no bash-4-only
# construct, no reference to the machine the CLI was first written on, no
# hardcoded home path outside the lib.
#
# Everything expensive is a fixture: the lib is sourced under `env -i` with a
# fake HOME and CLAUDE_CONFIG_DIR so no case can read the real config dir or
# write the real usage store, `jq` is a stub on PATH where a case counts its
# calls, and every fixture lives under mktemp with a trap.
#
# Cases that need a tool the host lacks print `skip` and say which tool.
set -uo pipefail

SUITE=$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
SDIR=$(dirname "$SUITE")
LIB="$SDIR/lib/common.sh"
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
# grep -q for the reading end of a pipe. grep -q leaves at its first match, and
# under pipefail a writer still writing then dies of SIGPIPE and fails the
# pipeline: a match read as no match. This one reads to the end.
grepq() { grep "$@" >/dev/null; }
. "$SUITE/sections.sh"

TMP=$(mktemp -d)
FH="$TMP/home"; mkdir -p "$FH"

# A case can leave a process outside the suite's process groups: the notifier
# the CLI detaches, a stub that hangs on purpose. Whatever still runs with the
# scratch tree on its command line goes, with what it started, before the tree.
reap_strays() {
    local p
    for p in $(pgrep -f "$TMP/"); do
        pkill -P "$p"
        kill "$p" 2>/dev/null || true   # it may have ended since pgrep saw it
    done
}
trap 'reap_strays; chmod -R u+rwX "$TMP"; rm -rf "$TMP"' EXIT   # a case cut short may leave a directory read-only

# Waits up to TENTHS tenths of a second (default 10 s) for a path to exist.
wait_exists() {  # PATH [TENTHS]
    local n=0
    while [ ! -e "$1" ] && [ "$n" -lt "${2:-100}" ]; do sleep 0.1; n=$((n + 1)); done
    [ -e "$1" ]
}

# What a lock holder runs: signals that it holds the lock (the first argument is
# a file to create), then keeps it until the second argument exists. The bound
# keeps a holder whose caller died from outliving the run.
HOLD_SH='touch "$1"; n=0; while [ ! -e "$2" ] && [ "$n" -lt 600 ]; do sleep 0.1; n=$((n + 1)); done'

# A decision in flight: holds the world's switch lock until release_lock, and
# returns once it is held, so the waiter spawned next finds it busy.
hold_lock() {  # WORLD
    ALW=$1
    rm -f "$ALW/lock.held" "$ALW/lock.release"
    lock_run "$ALW/data/switch.lock" sh -c "$HOLD_SH" _ "$ALW/lock.held" "$ALW/lock.release" &
    ALK=$!
    wait_exists "$ALW/lock.held" 300
}
release_lock() { : > "$ALW/lock.release"; wait "$ALK" 2>/dev/null; }

# Waits up to 10 s for a process to have exec'd: its command line, one word per
# line, matches the grep pattern.
wait_cmdline() {  # PID PATTERN
    local n=0
    while [ "$n" -lt 100 ] && ! proc_cmdline "$1" | tr '\n' ' ' | grepq "$2"; do sleep 0.1; n=$((n + 1)); done
}

# Waits up to 10 s until the waiter a pidfile names is blocked on its watch of
# the config directory: a change made before that is one it never sees, since
# the login it compares against is the one it read when it armed. The watch
# shows in the inotifywait child's fdinfo once it is installed, which is later
# than the process existing.
wait_watching() {  # PIDFILE
    local n=0 p w
    while [ "$n" -lt 100 ]; do
        p=$(sed -n '1s/^\([0-9][0-9]*\).*/\1/p' "$1")
        w=$([ -n "$p" ] && pgrep -P "$p" -x inotifywait | sed -n 1p)
        if [ -n "$w" ] && grep -qs '^inotify wd:' /proc/"$w"/fdinfo/*; then return 0; fi
        sleep 0.1; n=$((n + 1))
    done
}

# A stand-in for a session's waiter that is already sleeping, named as the real
# one is: returns once it carries the name.
await_owner() { wait_cmdline "$1" '^rewake-waiter '; }

# The probe: sources the lib under a controlled environment and evaluates $PROBE.
# Callers drive it with `env -i`, so nothing of the outer session's config dir,
# data root or login leaks into a case.
cat > "$TMP/probe" <<'PROBEEOF'
. "$SESSION_LIB_UNDER_TEST" || { echo "cannot source the lib" >&2; exit 9; }
eval "$PROBE"
PROBEEOF

probe() {  # probe 'snippet' [VAR=VAL ...]
    local snippet="$1"; shift
    env -i PATH="$PATH" HOME="$FH" TZ="${TZ:-UTC}" \
        SESSION_LIB_UNDER_TEST="$LIB" PROBE="$snippet" \
        ${1+"$@"} bash "$TMP/probe"
}

shipped=""
for f in "$SDIR/session" "$SDIR/statusline.sh" "$SDIR"/lib/*.sh \
         "$SDIR/install.sh" "$SDIR/uninstall.sh"; do
    [ -f "$f" ] && shipped="$shipped $f"
done

sec_case1() {
echo "--- case 1: syntax and the bash-3.2 tripwire over every shipped script ---"

report yes "$([ -n "$shipped" ] && echo yes || echo no)" "case 1: some shipped script exists to lint"

for f in $shipped; do
    bash -n "$f" 2>"$TMP/syn" && r=ok || r="FAILED: $(cat "$TMP/syn")"
    report ok "$r" "case 1: bash -n ${f#$SDIR/}"
done

# A shell linter's bash mode flags none of these (probed), so this grep is the
# whole tripwire. $EPOCHSECONDS is bash 5.0,
# mapfile/readarray and declare -A are bash 4.0, ${v,,} is 4.0, |& is 4.0 and
# ;;& is 4.0 — every one of them silently does the wrong thing on macOS's 3.2.
TRIPWIRE='\$EPOCHSECONDS|\bmapfile\b|\breadarray\b|declare -A|\$\{[A-Za-z_][A-Za-z0-9_]*,,|\|&|;;&'
for f in $shipped; do
    n=$(grep -cE "$TRIPWIRE" "$f")
    report 0 "$n" "case 1: no bash-4+ construct in ${f#$SDIR/} (grep -nE '$TRIPWIRE')"
done
}

sec_case13() {
echo "--- case 13: the shipped scripts name no host and no home ---"

for f in $shipped; do
    n=$(grep -cE 'ro''ost|RO''OST_|ap''art|AP''ART_' "$f")
    report 0 "$n" "case 13: no host reference in ${f#$SDIR/}"
done
for f in $shipped; do
    case "$f" in */lib/*) continue ;; esac   # the lib is where $HOME/ belongs
    n=$(grep -cE '^[^#]*\$\{?HOME\}?/' "$f")
    report 0 "$n" "case 13: no hardcoded \$HOME path in ${f#$SDIR/}"
done
}

# ── the lib itself ───────────────────────────────────────────────────────────
# Sourced here so the date, lock, process and prune cases can call the functions
# directly. Every case that cares about the VALUES of the SESSION_* variables
# uses probe() instead, because those are fixed at source time.
# shellcheck source=/dev/null
. "$LIB"
# The account selector's pure functions, which case 20 and the next-eligible
# cases call directly.
# shellcheck source=/dev/null
. "$SDIR/lib/account.sh"

# Paths and values several sections read.
D="$TMP/otherdata"
C="$TMP/altcfg"
PRUNE_NOW=$(date +%s)

sec_lib_paths() {
echo "--- lib acceptance: paths and defaults ---"

report "$FH/.claude"                     "$(probe 'printf "%s\n" "$SESSION_CFG"')"       "defaults: SESSION_CFG under a fake HOME"
report "$FH/.claude/session-usage"       "$(probe 'printf "%s\n" "$SESSION_DATA"')"      "defaults: SESSION_DATA"
# The seven per-path basenames are asserted by name in "SESSION_DATA_DIR moves
# every path under the data root" below; with the root pinned here, that case
# covers every default too.
report "$FH/.claude/accounts"            "$(probe 'printf "%s\n" "$SESSION_ACCOUNTS_DIR"')" "defaults: SESSION_ACCOUNTS_DIR"
report "$FH/.claude"                     "$(probe 'printf "%s\n" "$SESSION_PRIMARY_CFG"')"  "defaults: SESSION_PRIMARY_CFG"
report "600"  "$(probe 'printf "%s\n" "$SESSION_ATTEND_GRACE"')"     "defaults: SESSION_ATTEND_GRACE"
report ""     "$(probe 'printf "%s\n" "$SESSION_TMUX_MAIN_GUARD"')"  "defaults: SESSION_TMUX_MAIN_GUARD is empty"
report "8 7"  "$(probe 'printf "%s %s\n" "$SESSION_LIVE_DAYS" "$SESSION_LIVE_FLOOR_DAYS"')" "defaults: retention days and the floor"
report "$FH/.local/bin" "$(probe 'printf "%s\n" "$SESSION_BINDIR_DEFAULT"')" "defaults: SESSION_BINDIR_DEFAULT"
report "0077" "$(probe 'umask')" "sourcing sets umask 077"
report "ok"   "$(probe 'set -u; : "$SESSION_NOW"; echo ok')" "SESSION_NOW is defined (safe under set -u)"

# One knob moves every path under the data root — the property a machine whose
# data lives outside the config dir rests on (the data stays put while the code moves).
report "$D $D/turn-log.tsv $D/session-log.tsv $D/focus-log.tsv $D/panes $D/sessions $D/archive $D/resume-queue.tsv" \
    "$(probe 'printf "%s %s %s %s %s %s %s %s\n" "$SESSION_DATA" "$SESSION_TLOG" "$SESSION_SLOG" "$SESSION_FLOG" "$SESSION_PANEDIR" "$SESSION_SNAPDIR" "$SESSION_ARCHIVE" "$SESSION_RESUME_QUEUE"' SESSION_DATA_DIR="$D")" \
    "SESSION_DATA_DIR moves every path under the data root"

report "$C $C/session-usage $C/accounts" \
    "$(probe 'printf "%s %s %s\n" "$SESSION_CFG" "$SESSION_DATA" "$SESSION_ACCOUNTS_DIR"' CLAUDE_CONFIG_DIR="$C")" \
    "CLAUDE_CONFIG_DIR moves the config dir, the data root and the vault"
}

sec_lib_conf() {
echo "--- lib acceptance: session.conf ---"

FCFG="$TMP/confcfg"; mkdir -p "$FCFG"
CONFROOT="$TMP/confroot"
cat > "$FCFG/session.conf" <<CONFEOF
SESSION_DATA_DIR="\${SESSION_DATA_DIR:-$CONFROOT}"
SESSION_ATTEND_GRACE="\${SESSION_ATTEND_GRACE:-42}"
SESSION_PRIMARY_CFG="\${SESSION_PRIMARY_CFG:-$FCFG}"
CONFEOF

report "$CONFROOT 42" \
    "$(probe 'printf "%s %s\n" "$SESSION_DATA" "$SESSION_ATTEND_GRACE"' CLAUDE_CONFIG_DIR="$FCFG")" \
    "session.conf sets the data root and the grace when the environment is silent"
report "$D 42" \
    "$(probe 'printf "%s %s\n" "$SESSION_DATA" "$SESSION_ATTEND_GRACE"' CLAUDE_CONFIG_DIR="$FCFG" SESSION_DATA_DIR="$D")" \
    "the environment beats session.conf per variable, and the other conf line still applies"
report "$FH/.claude/session-usage" \
    "$(probe 'printf "%s\n" "$SESSION_DATA"')" \
    "a config dir with no session.conf keeps the defaults"

# L2: the conf is executed verbatim by every hook, every render and every CLI
# call, so a conf anyone else can write is arbitrary code as this user. The
# check is on the FILE, not its directory: both real config dirs on this machine
# are 775, so a directory check would refuse every genuine conf.
chmod 600 "$FCFG/session.conf"
report "$CONFROOT" "$(probe 'printf "%s\n" "$SESSION_DATA"' CLAUDE_CONFIG_DIR="$FCFG")" \
    "a 600 session.conf is read"
chmod 640 "$FCFG/session.conf"
report "$CONFROOT" "$(probe 'printf "%s\n" "$SESSION_DATA"' CLAUDE_CONFIG_DIR="$FCFG")" \
    "a group-READABLE session.conf is still read (the check is about writability)"
chmod 666 "$FCFG/session.conf"
report "$FCFG/session-usage" "$(probe 'printf "%s\n" "$SESSION_DATA"' CLAUDE_CONFIG_DIR="$FCFG" 2>/dev/null)" \
    "a world-writable session.conf is not sourced"
report yes "$(probe 'printf "%s\n" "$SESSION_DATA"' CLAUDE_CONFIG_DIR="$FCFG" 2>&1 >/dev/null | grepq 'session.conf' && echo yes || echo no)" \
    "... and says so on stderr, naming the file"
chmod 620 "$FCFG/session.conf"
report "$FCFG/session-usage" "$(probe 'printf "%s\n" "$SESSION_DATA"' CLAUDE_CONFIG_DIR="$FCFG" 2>/dev/null)" \
    "a group-writable session.conf is not sourced either"
chmod 600 "$FCFG/session.conf"

echo "--- lib acceptance: session_login is lazy and memoised ---"

STUB="$TMP/stubbin"; mkdir -p "$STUB"
CALLS="$TMP/jq-calls"
cat > "$STUB/jq" <<'JQEOF'
#!/usr/bin/env bash
printf 'call\n' >> "$JQ_CALLS"
printf '%s\n' "${JQ_OUT:-}"
JQEOF
chmod +x "$STUB/jq"

: > "$CALLS"
out=$(env -i PATH="$STUB:$PATH" HOME="$FH" TZ=UTC JQ_CALLS="$CALLS" JQ_OUT="a b@example.com" \
      SESSION_LIB_UNDER_TEST="$LIB" PROBE='printf "sourced=%s\n" "$(wc -l < "$JQ_CALLS" | tr -d " ")"' \
      bash "$TMP/probe")
report "sourced=0" "$out" "sourcing the lib runs no jq at all"

: > "$CALLS"
out=$(env -i PATH="$STUB:$PATH" HOME="$FH" TZ=UTC JQ_CALLS="$CALLS" JQ_OUT="a b@example.com" \
      SESSION_LIB_UNDER_TEST="$LIB" \
      PROBE='session_login; session_login; printf "calls=%s\n" "$(wc -l < "$JQ_CALLS" | tr -d " ")"' \
      bash "$TMP/probe")
report "a_b@example.com
a_b@example.com
calls=1" "$out" "session_login sanitises the email and reads .claude.json once"

: > "$CALLS"
out=$(env -i PATH="$STUB:$PATH" HOME="$FH" TZ=UTC JQ_CALLS="$CALLS" JQ_OUT="" \
      SESSION_LIB_UNDER_TEST="$LIB" PROBE='session_login' bash "$TMP/probe")
report "unknown" "$out" "an empty login reads as unknown"

: > "$CALLS"
out=$(env -i PATH="$STUB:$PATH" HOME="$FH" TZ=UTC JQ_CALLS="$CALLS" JQ_OUT="me@example.com" \
      SESSION_DATA_DIR="$D" SESSION_LIB_UNDER_TEST="$LIB" PROBE='session_cache_path' bash "$TMP/probe")
report "$D/last-status.me@example.com.json" "$out" "session_cache_path keys the cache by login under the data root"

# One definition — an explicit login is sanitised exactly as the live
# one, so acct_limits and the statusline can never key the cache differently.
# `+` survives: it is what separates a login name's organisation suffix.
out=$(env -i PATH="$STUB:$PATH" HOME="$FH" TZ=UTC JQ_CALLS="$CALLS" JQ_OUT="me@example.com" \
      SESSION_DATA_DIR="$D" SESSION_LIB_UNDER_TEST="$LIB" \
      PROBE='session_cache_path "we+ird login@x.com"' bash "$TMP/probe")
report "$D/last-status.we+ird_login@x.com.json" "$out" \
    "session_cache_path sanitises an explicit login like the live one (keeping +)"

# One email, two organisations. A Team or Enterprise seat carries its
# organisation in the login name; a consumer plan keeps the bare email, so
# every login vaulted before the rule keeps its name.
if have jq; then
    TEAMCFG="$TMP/teamcfg"; mkdir -p "$TEAMCFG"
    printf '{"oauthAccount":{"emailAddress":"me@example.com","organizationType":"claude_team","organizationName":"Example Org"}}\n' > "$TEAMCFG/.claude.json"
    report "me@example.com+example-org" "$(probe 'session_login' CLAUDE_CONFIG_DIR="$TEAMCFG")" \
        "session_login names a Team seat <email>+<org slug>"
    report "$D/last-status.me@example.com+example-org.json" \
        "$(probe 'session_cache_path' CLAUDE_CONFIG_DIR="$TEAMCFG" SESSION_DATA_DIR="$D")" \
        "... and the cache follows the login name"
    printf '{"oauthAccount":{"emailAddress":"me@example.com","organizationType":"claude_max","organizationName":"me@example.com'"'"'s Organization"}}\n' > "$TEAMCFG/.claude.json"
    report "me@example.com" "$(probe 'session_login' CLAUDE_CONFIG_DIR="$TEAMCFG")" \
        "a personal Max organisation keeps the bare email"
    printf '{"oauthAccount":{"emailAddress":"me@example.com","organizationType":"claude_enterprise","organizationUuid":"0123abcd-0000"}}\n' > "$TEAMCFG/.claude.json"
    report "me@example.com+0123abcd-0000" "$(probe 'session_login' CLAUDE_CONFIG_DIR="$TEAMCFG")" \
        "an organisation with no name falls back to its uuid"
    # Claude Code sometimes writes the profile without organizationType (or with
    # it null). An empty field must stay empty rather than shift the name into
    # its slot.
    printf '{"oauthAccount":{"emailAddress":"me@example.com","organizationType":null,"organizationName":"Me Myself","organizationUuid":"0123abcd-0000","seatTier":null}}\n' > "$TEAMCFG/.claude.json"
    report "me@example.com" "$(probe 'session_login' CLAUDE_CONFIG_DIR="$TEAMCFG")" \
        "a null organisation type with no seat keeps the bare email"
    printf '{"oauthAccount":{"emailAddress":"me@example.com","organizationUuid":"0123abcd-0000"}}\n' > "$TEAMCFG/.claude.json"
    report "me@example.com" "$(probe 'session_login' CLAUDE_CONFIG_DIR="$TEAMCFG")" \
        "... and so does one with neither a name nor a seat"
    printf '{"oauthAccount":{"emailAddress":"me@example.com","organizationType":null,"organizationName":"Example Org","seatTier":"team_standard"}}\n' > "$TEAMCFG/.claude.json"
    report "me@example.com+example-org" "$(probe 'session_login' CLAUDE_CONFIG_DIR="$TEAMCFG")" \
        "a null organisation type with a seat tier still names the seat"

    # After a swap between two organisations of one account, a session still
    # holding the outgoing token writes its organisation back into the identity,
    # so the identity names the login just left while the credential is the new
    # one's. The credential's plan names the login then, through the one vaulted
    # entry with that email, that plan and the installed credential's sign-in.
    CLASH="$TMP/clashcfg"; mkdir -p "$CLASH/accounts"
    MAXID='"oauthAccount":{"emailAddress":"me@example.com","organizationType":"claude_max","organizationName":"me@example.com'"'"'s Organization"}'
    printf '{"oauthAccount":{"emailAddress":"me@example.com","organizationType":"claude_team","organizationName":"Example Org"}}\n' > "$CLASH/.claude.json"
    printf '{"claudeAiOauth":{"accessToken":"tok-max","subscriptionType":"max","refreshTokenExpiresAt":4000000000000}}\n' > "$CLASH/.credentials.json"
    printf '{"login":"me@example.com",%s,"claudeAiOauth":{"accessToken":"tok-max","refreshTokenExpiresAt":4000000000000}}\n' "$MAXID" > "$CLASH/accounts/me@example.com.json"
    printf '{"login":"me@example.com+example-org","oauthAccount":{"emailAddress":"me@example.com","organizationType":"claude_team","organizationName":"Example Org"},"claudeAiOauth":{"accessToken":"tok-team","refreshTokenExpiresAt":3000000000000}}\n' > "$CLASH/accounts/me@example.com+example-org.json"
    report "me@example.com" "$(probe 'session_login' CLAUDE_CONFIG_DIR="$CLASH")" \
        "[org clash] a Max credential beside the seat's identity names the vaulted Max login holding it"
    report "$CLASH/accounts/me@example.com.json" "$(probe 'session_identity_file' CLAUDE_CONFIG_DIR="$CLASH")" \
        "[org clash] ... and the live identity is that entry's"
    report "me@example.com+example-org" "$(probe 'session_login_read "$SESSION_CFG/.claude.json"' CLAUDE_CONFIG_DIR="$CLASH")" \
        "[org clash] an identity file passed in names itself, unchecked"
    # A renewal replaces the access token but keeps the sign-in's end.
    printf '{"claudeAiOauth":{"accessToken":"tok-max-renewed","subscriptionType":"max","refreshTokenExpiresAt":4000000001000}}\n' > "$CLASH/.credentials.json"
    report "me@example.com" "$(probe 'session_login' CLAUDE_CONFIG_DIR="$CLASH")" \
        "[org clash] ... and still does once the token is renewed within that sign-in"
    printf '{"claudeAiOauth":{"accessToken":"tok-other","subscriptionType":"max","refreshTokenExpiresAt":4000000100000}}\n' > "$CLASH/.credentials.json"
    report "me@example.com+example-org" "$(probe 'session_login' CLAUDE_CONFIG_DIR="$CLASH")" \
        "[org clash] a Max credential of another sign-in leaves the identity's name"
    # A swap from the seat to another account, caught between its two writes:
    # the email is the outgoing login's, so its own Max entry must not be named.
    printf '{"claudeAiOauth":{"accessToken":"tok-b","subscriptionType":"max","refreshTokenExpiresAt":4100000000000}}\n' > "$CLASH/.credentials.json"
    printf '{"login":"b@example.com","oauthAccount":{"emailAddress":"b@example.com","organizationType":"claude_max"},"claudeAiOauth":{"accessToken":"tok-b","refreshTokenExpiresAt":4100000000000}}\n' > "$CLASH/accounts/b@example.com.json"
    report "me@example.com+example-org $CLASH/.claude.json" \
        "$(probe 'session_login; session_identity_file' CLAUDE_CONFIG_DIR="$CLASH" | tr '\n' ' ' | sed 's/ $//')" \
        "[org clash] another account's credential beside the seat's identity names no third login"
    rm -f "$CLASH/accounts/b@example.com.json"
    printf '{"claudeAiOauth":{"accessToken":"tok-max","subscriptionType":"max","refreshTokenExpiresAt":4000000000000}}\n' > "$CLASH/.credentials.json"
    printf '{"login":"me@example.com",%s,"claudeAiOauth":{"accessToken":"tok-max","refreshTokenExpiresAt":4000000000000}}\n' "$MAXID" > "$CLASH/accounts/copy.json"
    report "me@example.com+example-org" "$(probe 'session_login' CLAUDE_CONFIG_DIR="$CLASH")" \
        "[org clash] two vaulted entries holding that sign-in leave the identity's name"
    printf '{"login":' > "$CLASH/accounts/a-broken.json"; rm -f "$CLASH/accounts/copy.json"
    report "me@example.com+example-org" "$(probe 'session_login' CLAUDE_CONFIG_DIR="$CLASH" 2>/dev/null)" \
        "[org clash] ... and so does a vault jq cannot read through"
    rm -f "$CLASH/accounts/a-broken.json" "$CLASH/accounts/me@example.com.json"
    report "me@example.com+example-org $CLASH/.claude.json" \
        "$(probe 'session_login; session_identity_file' CLAUDE_CONFIG_DIR="$CLASH" | tr '\n' ' ' | sed 's/ $//')" \
        "[org clash] ... and so does none"
    printf '{"claudeAiOauth":{"accessToken":"tok-team","subscriptionType":"team"}}\n' > "$CLASH/.credentials.json"
    report "me@example.com+example-org $CLASH/.claude.json" \
        "$(probe 'session_login; session_identity_file' CLAUDE_CONFIG_DIR="$CLASH" | tr '\n' ' ' | sed 's/ $//')" \
        "a credential whose plan matches the identity's changes nothing"
    printf '{"claudeAiOauth":{"accessToken":"tok"}}\n' > "$CLASH/.credentials.json"
    report "me@example.com+example-org" "$(probe 'session_login' CLAUDE_CONFIG_DIR="$CLASH")" \
        "a credential that names no plan changes nothing"
    printf '{"claudeAiOauth":' > "$CLASH/.credentials.json"
    report "me@example.com+example-org" "$(probe 'session_login' CLAUDE_CONFIG_DIR="$CLASH")" \
        "a credentials file that is not valid JSON leaves the identity's name, not unknown"
    printf '{"claudeAiOauth":{"accessToken":"tok-max","subscriptionType":"max"}}\n' > "$CLASH/.credentials.json"
    chmod 000 "$CLASH/.credentials.json"
    report "me@example.com+example-org" "$(probe 'session_login' CLAUDE_CONFIG_DIR="$CLASH")" \
        "... and so does one this user cannot read"
    chmod 600 "$CLASH/.credentials.json"

    # Between two accounts the identity can be stale too: a Claude Code process
    # that saves its in-memory config, or fetches the profile of the token it
    # started with, after a swap wrote the new identity. The swap records what it
    # installed, and while the installed credential is that sign-in the record
    # names the login. A vaulted entry that merely holds the credential does
    # not: an entry filed under the wrong name would then name the login for
    # the life of the sign-in.
    XACC="$TMP/xacccfg"; mkdir -p "$XACC/accounts"
    printf '{"oauthAccount":{"emailAddress":"a@example.com","organizationType":"claude_max"}}\n' > "$XACC/.claude.json"
    printf '{"login":"a@example.com","oauthAccount":{"emailAddress":"a@example.com","organizationType":"claude_max"},"claudeAiOauth":{"accessToken":"tok-a","refreshTokenExpiresAt":4200000000000}}\n' > "$XACC/accounts/a@example.com.json"
    printf '{"login":"b@example.com","oauthAccount":{"emailAddress":"b@example.com","organizationType":"claude_max"},"claudeAiOauth":{"accessToken":"tok-b","refreshTokenExpiresAt":4100000000000}}\n' > "$XACC/accounts/b@example.com.json"
    printf '{"claudeAiOauth":{"accessToken":"tok-b","subscriptionType":"max","refreshTokenExpiresAt":4100000000000}}\n' > "$XACC/.credentials.json"
    report "a@example.com $XACC/.claude.json" \
        "$(probe 'session_login; session_identity_file' CLAUDE_CONFIG_DIR="$XACC" | tr '\n' ' ' | sed 's/ $//')" \
        "[other account] with no swap record, a vaulted entry holding the credential does not override the identity"
    printf 'login=b@example.com\nend=4100000000000\n' > "$XACC/.session-login-installed"
    report "b@example.com $XACC/accounts/b@example.com.json" \
        "$(probe 'session_login; session_identity_file' CLAUDE_CONFIG_DIR="$XACC" | tr '\n' ' ' | sed 's/ $//')" \
        "[other account] the swap's record names the login it installed, whatever the identity says"
    report "a@example.com" "$(probe 'session_login_read "$SESSION_CFG/.claude.json"' CLAUDE_CONFIG_DIR="$XACC")" \
        "[other account] ... while an identity file passed in still names itself"
    printf '{"claudeAiOauth":{"accessToken":"tok-b-renewed","subscriptionType":"max","refreshTokenExpiresAt":4100000000500}}\n' > "$XACC/.credentials.json"
    report "b@example.com" "$(probe 'session_login' CLAUDE_CONFIG_DIR="$XACC")" \
        "[other account] ... and still does once that token is renewed within its sign-in"
    printf '{"claudeAiOauth":{"accessToken":"tok-c","subscriptionType":"max","refreshTokenExpiresAt":4300000000000}}\n' > "$XACC/.credentials.json"
    report "a@example.com $XACC/.claude.json" \
        "$(probe 'session_login; session_identity_file' CLAUDE_CONFIG_DIR="$XACC" | tr '\n' ' ' | sed 's/ $//')" \
        "[other account] a credential of another sign-in (a /login since) leaves the identity's name"
    printf '{"claudeAiOauth":{"accessToken":"tok-a","subscriptionType":"max","refreshTokenExpiresAt":4200000000000}}\n' > "$XACC/.credentials.json"
    report "a@example.com $XACC/.claude.json" \
        "$(probe 'session_login; session_identity_file' CLAUDE_CONFIG_DIR="$XACC" | tr '\n' ' ' | sed 's/ $//')" \
        "[other account] ... and so does the identity's own credential"
    printf '{"claudeAiOauth":{"accessToken":"tok-b","subscriptionType":"max","refreshTokenExpiresAt":4100000000000}}\n' > "$XACC/.credentials.json"
    printf 'login=b@example.com\nend=garbage\n' > "$XACC/.session-login-installed"
    report "a@example.com" "$(probe 'session_login' CLAUDE_CONFIG_DIR="$XACC")" \
        "[other account] a record with no readable end names nothing"
else
    skip "session_login: same email, two organisations" "no jq"
fi

# The multi-login tag: true whenever the config dir is not ~/.claude, and false
# through a symlink to it (which is the same directory, not another account).
report "nondefault" "$(probe 'session_nondefault_cfg && echo nondefault || echo default' CLAUDE_CONFIG_DIR="$C")" \
    "session_nondefault_cfg is true under a foreign config dir"
# The tag has to mean "not this machine's usual login", not "not ~/.claude":
# against a hardcoded home, every session on a machine whose config lives
# elsewhere is tagged as a secondary account and the tag carries nothing.
report "default" "$(probe 'session_nondefault_cfg && echo nondefault || echo default' CLAUDE_CONFIG_DIR="$C" SESSION_PRIMARY_CFG="$C")" \
    "SESSION_PRIMARY_CFG makes that same config dir the primary one"
report "nondefault" "$(probe 'session_nondefault_cfg && echo nondefault || echo default' SESSION_PRIMARY_CFG="$C")" \
    "...and then ~/.claude is the one that reads as a secondary login"
report "default" "$(probe 'session_nondefault_cfg && echo nondefault || echo default' CLAUDE_CONFIG_DIR="$FCFG")" \
    "a session.conf line can set the primary config dir (the machine-local case)"
mkdir -p "$FH/.claude"
ln -sfn "$FH/.claude" "$TMP/linked-claude"
report "default" "$(probe 'session_nondefault_cfg && echo nondefault || echo default' CLAUDE_CONFIG_DIR="$TMP/linked-claude")" \
    "session_nondefault_cfg resolves symlinks before deciding"
report "default" "$(probe 'session_nondefault_cfg && echo nondefault || echo default')" \
    "session_nondefault_cfg is false for the default config dir"
}

sec_case11() {
echo "--- case 11: the date layer against GNU date ---"

# GNU date is the oracle, perl is the implementation. On a machine with neither
# there is nothing to compare, so the case says so instead of passing silently.
# The oracle has to be a real GNU date and a real timezone database, and both
# have to be checked: busybox date accepts `-d @0` while parsing no relative
# expression, and an Alpine image without tzdata reports every zone as UTC, so
# either one would turn this case into a comparison of two identical mistakes.
oracle=yes
have perl || oracle="no perl"
[ "$oracle" = yes ] && { date -d @0 +%F >/dev/null 2>&1 || oracle="no date -d"; }
[ "$oracle" = yes ] && { [ "$(date -d '2026-03-08 +1 day' +%F 2>/dev/null)" = 2026-03-09 ] || oracle="date(1) parses no relative dates (busybox?)"; }
[ "$oracle" = yes ] && { [ "$(date -d '2026-03-08 00:00 1 day ago' +%F 2>/dev/null)" = 2026-03-07 ] || oracle="date(1) parses no 'N ago' (busybox?)"; }
[ "$oracle" = yes ] && { [ "$(TZ=Europe/Zurich date -d @1774742400 +%Z)" = CET ] || oracle="no timezone database — every zone reads as UTC"; }
[ "$oracle" = yes ] && { [ "$(TZ=Europe/Zurich perl -MPOSIX -e 'print POSIX::strftime("%Z", localtime(1774742400))')" = CET ] || oracle="perl sees no timezone database"; }

if [ "$oracle" != yes ]; then
    skip "case 11: epoch_of/fmt_epoch" "$oracle"
else
    # Deterministic, so a failure is reproducible: the seed is fixed, and the
    # list carries the 2026 DST transitions of all three zones plus their
    # neighbours, which random dates would hit only by luck.
    RANDOM=20260831
    dates="2026-03-08 2026-03-09 2026-03-28 2026-03-29 2026-03-30 2026-04-04 2026-04-05
           2026-10-03 2026-10-04 2026-10-24 2026-10-25 2026-10-26 2026-11-01 2026-11-02"
    i=0
    while [ "$i" -lt 30 ]; do
        n=$(( 1704067200 + (RANDOM * 32768 + RANDOM) % 126230400 ))
        dates="$dates $(date -u -d "@$n" +%F)"
        i=$(( i + 1 ))
    done
    # Fixed instants for the now-relative shapes: noon on each transition day
    # (unambiguous in every zone) plus a spread of others.
    nows=""
    for d in 2026-03-08 2026-03-29 2026-04-05 2026-10-04 2026-10-25 2026-11-01 \
             2025-01-15 2025-06-30 2026-02-28 2026-12-31 2027-07-04 2024-02-29; do
        nows="$nows $(date -u -d "$d 12:00" +%s)"
    done

    OLDTZ="${TZ:-}"
    for z in Europe/Zurich America/New_York Australia/Lord_Howe; do
        export TZ="$z"
        bad_mid=0; bad_next=0; nonexistent=0
        for d in $dates; do
            if ! exp=$(date -d "$d 00:00" +%s 2>/dev/null); then
                # GNU date refuses a local midnight that does not exist on a DST
                # day; perl's mktime answers with the shifted hour, which is the
                # better answer, so the pair is reported rather than asserted.
                nonexistent=$(( nonexistent + 1 ))
                printf '      note: %s %s 00:00 does not exist locally; GNU date refuses, epoch_of says %s\n' \
                    "$z" "$d" "$(epoch_of "$d 00:00")"
                continue
            fi
            got=$(epoch_of "$d 00:00")
            [ "$got" = "$exp" ] || { bad_mid=$((bad_mid+1)); printf '      diverge %s %s 00:00: perl=%s gnu=%s\n' "$z" "$d" "$got" "$exp"; }
            exp=$(date -d "$d +1 day" +%s)
            got=$(epoch_of "$d +1 day")
            [ "$got" = "$exp" ] || { bad_next=$((bad_next+1)); printf '      diverge %s %s +1 day: perl=%s gnu=%s\n' "$z" "$d" "$got" "$exp"; }
        done
        report 0 "$bad_mid"  "case 11 [$z]: 'YYYY-MM-DD 00:00' matches GNU date over $(set -- $dates; echo $#) dates"
        report 0 "$bad_next" "case 11 [$z]: 'YYYY-MM-DD +1 day' matches GNU date (DST days are 23h/25h)"
        [ "$nonexistent" = 0 ] || skip "case 11 [$z]: $nonexistent nonexistent local midnights" "GNU date refuses them"

        bad_today=0; bad_ymid=0; bad_y=0
        for n in $nows; do
            SESSION_NOW="$n"
            day=$(date -d "@$n" +%F)
            stamp=$(date -d "@$n" +'%F %T')
            exp=$(date -d "$day 00:00" +%s);            got=$(epoch_of '00:00')
            [ "$got" = "$exp" ] || { bad_today=$((bad_today+1)); printf '      diverge %s now=%s 00:00: perl=%s gnu=%s\n' "$z" "$n" "$got" "$exp"; }
            exp=$(date -d "$day 00:00 1 day ago" +%s); got=$(epoch_of 'yesterday 00:00')
            [ "$got" = "$exp" ] || { bad_ymid=$((bad_ymid+1)); printf '      diverge %s now=%s yesterday 00:00: perl=%s gnu=%s\n' "$z" "$n" "$got" "$exp"; }
            exp=$(date -d "$stamp 1 day ago" +%s);      got=$(epoch_of 'yesterday')
            [ "$got" = "$exp" ] || { bad_y=$((bad_y+1)); printf '      diverge %s now=%s yesterday: perl=%s gnu=%s\n' "$z" "$n" "$got" "$exp"; }
        done
        # shellcheck disable=SC2034  # read by now_epoch(), which lives in the sourced lib
        SESSION_NOW=""
        report 0 "$bad_today" "case 11 [$z]: '00:00' is today's local midnight for a fixed SESSION_NOW"
        report 0 "$bad_ymid"  "case 11 [$z]: 'yesterday 00:00' is the previous local day's midnight"
        report 0 "$bad_y"     "case 11 [$z]: 'yesterday' keeps the time of day across a DST change"

        bad_fmt=0
        for n in $nows; do
            for f in '%F' '%H:%M' '%H:%M %Z' '%Y-%m-%d %H:%M %Z'; do
                exp=$(date -d "@$n" +"$f"); got=$(fmt_epoch "$n" "$f")
                [ "$got" = "$exp" ] || { bad_fmt=$((bad_fmt+1)); printf '      diverge %s fmt %s of %s: perl=[%s] gnu=[%s]\n' "$z" "$f" "$n" "$got" "$exp"; }
            done
        done
        report 0 "$bad_fmt" "case 11 [$z]: fmt_epoch matches date -d @N for the four formats"
    done
    if [ -n "$OLDTZ" ]; then export TZ="$OLDTZ"; else unset TZ; fi

    # The skip branch above fires only where a local midnight does not exist, and
    # none of the three zones has one (all transition at 02:00). This is its
    # positive control: Chile moves the clock AT midnight, so 2026-09-06 00:00
    # never happens there. GNU date refuses outright — which would make
    # `session time --date 2026-09-06` fail there — while mktime answers with the
    # instant next to the missing one and the day is still readable. WHICH side
    # it lands on is the C library's choice, not ours: glibc normalises forward
    # to 01:00, musl back to 23:00 the day before (both observed 2026-08-31), so
    # the assertion is that it answers at all, within the hour.
    ( export TZ=America/Santiago
      gnu_rc=$(date -d '2026-09-06 00:00' +%s >/dev/null 2>&1; echo $?)
      got=$(epoch_of '2026-09-06 00:00')
      case "$(fmt_epoch "$got" '%F %H:%M')" in
        "2026-09-06 01:00") near="forward (glibc)" ;;
        "2026-09-05 23:00") near="back (musl)" ;;
        *)                  near="$(fmt_epoch "$got" '%F %H:%M')" ;;
      esac
      printf 'gnu_rc=%s answered=%s\n' "$gnu_rc" "$([ -n "$got" ] && echo yes || echo no)"
      printf '      note: this libc normalises the missing midnight %s\n' "$near" >&2
    ) > "$TMP/santiago" 2>&1
    report "gnu_rc=1 answered=yes" "$(grep '^gnu_rc' "$TMP/santiago")" \
        "case 11: where local midnight does not exist, GNU date refuses and epoch_of still answers"
    grep '^      note:' "$TMP/santiago"

    # L1: mktime normalises out-of-range fields, so without a check a typo'd
    # --date answers about a different day. GNU date refuses these outright, and
    # so must the port — a wrong day reported confidently is the failure this
    # whole port names as its target.
    for bad in '2026-02-30 00:00' '2026-13-45 00:00' '2025-02-29 00:00' '2026-04-31 00:00'; do
        report 2 "$( ( epoch_of "$bad" >/dev/null 2>&1 ); echo $? )" \
            "case 11: '$bad' refuses (mktime would answer about another day)"
    done
    for good in '2026-02-28 00:00' '2024-02-29 00:00' '2026-12-31 00:00'; do
        report yes "$(epoch_of "$good" | grepq -E '^[0-9]+$' && echo yes || echo no)" \
            "case 11: '$good' is a real date and still resolves"
    done
    report "$(date -d '2026-03-01 00:00' +%s)" "$(epoch_of '2026-02-28 +1 day')" \
        "case 11: the +1 day arm validates the date it was given, not the day after it"
    refusal=$( ( epoch_of '2026-02-30 00:00' ) 2>&1 >/dev/null )
    report yes "$(printf '%s' "$refusal" | grepq 'YYYY-MM-DD 00:00' && echo yes || echo no)" \
        "case 11: ... through the same refusal that names the accepted shapes"
    report yes "$( ( epoch_of 'three fridays hence' >/dev/null 2>&1 ); [ $? -ne 0 ] && echo yes || echo no )" \
        "case 11: GNU date's refusal of unparseable free text propagates (the CLI turns it into exit 2)"

    # BSD date's -d sets the DST flag rather than parsing a date, so on macOS free
    # text must refuse instead of answering with a wrong day. The stub is that
    # date: it rejects -d and passes everything else through.
    DSTUB="$TMP/datestub"; mkdir -p "$DSTUB"
    printf '#!/bin/sh\ncase "${1:-}" in -d) exit 1;; esac\nexec %s "$@"\n' "$(command -v date)" > "$DSTUB/date"
    chmod +x "$DSTUB/date"
    rc=$( PATH="$DSTUB:$PATH"; ( epoch_of '3 days ago 00:00' >/dev/null 2>&1 ); echo $? )
    msg=$( PATH="$DSTUB:$PATH"; ( epoch_of '3 days ago 00:00' ) 2>&1 >/dev/null )
    report 2 "$rc" "case 11: without GNU date, free text exits 2 rather than guessing"
    report yes "$(printf '%s' "$msg" | grepq "YYYY-MM-DD 00:00" && echo yes || echo no)" \
        "case 11: ... and the refusal names the shapes it does accept"
    report "$(date -d '2026-08-01 00:00' +%s)" "$( PATH="$DSTUB:$PATH"; epoch_of '2026-08-01 00:00' )" \
        "case 11: the named shapes still work without GNU date"
fi

# now_epoch and epoch_ms
report "1787000000" "$(SESSION_NOW=1787000000 bash -c ". \"$LIB\"; now_epoch")" "now_epoch honours SESSION_NOW"
n1=$(now_epoch); n2=$(date +%s)
report yes "$([ "$n1" -ge $(( n2 - 2 )) ] && [ "$n1" -le $(( n2 + 2 )) ] && echo yes || echo no)" \
    "now_epoch without SESSION_NOW is the wall clock"
if have perl; then
    ms=$(epoch_ms)
    report yes "$(printf '%s' "$ms" | grepq -E '^[0-9]{10}\.[0-9]{3}$' && echo yes || echo no)" \
        "epoch_ms prints seconds with milliseconds (never a literal %3N)"
else
    skip "epoch_ms" "no perl"
fi
}

sec_case12() {
echo "--- case 12: lock_run ---"

LOCKF="$TMP/lock"
# Runs two callers against one lock and leaves the second one's status in
# $TMP/second.rc. Not called inside a command substitution: the report lines are
# the suite's output and the counters are the suite's own.
lock_case() {  # $1=label $2=PATH for the callers
    local label="$1" p="$2" holder_rc i hpid
    rm -f "$TMP/holder.ran" "$TMP/holder.release" "$TMP/holder.rc" "$TMP/second.rc" "$LOCKF"
    ( PATH="$p"; lock_run "$LOCKF" sh -c "$HOLD_SH" _ "$TMP/holder.ran" "$TMP/holder.release"; echo $? > "$TMP/holder.rc" ) &
    hpid=$!
    wait_exists "$TMP/holder.ran"
    ( PATH="$p"; lock_run "$LOCKF" true; echo $? > "$TMP/second.rc" )
    : > "$TMP/holder.release"
    wait "$hpid"
    holder_rc=$(cat "$TMP/holder.rc" 2>/dev/null)
    report yes "$([ -e "$TMP/holder.ran" ] && echo yes || echo no)" "case 12 [$label]: the holder ran"
    report 0 "$holder_rc" "case 12 [$label]: the holder exits with its command's status"
}

# The perl fallback, which is what macOS runs: flock(1) is hidden by giving the
# callers a PATH with everything but it. This is the case that pins $^F=10 —
# without it perl closes the lock fd at exec, both callers run, and the second
# exits 0.
if have perl; then
    MINI="$TMP/minbin"; mkdir -p "$MINI"
    for t in perl sh sleep touch true cat rm; do
        p=$(command -v "$t") && ln -sf "$p" "$MINI/$t"
    done
    if PATH="$MINI" command -v flock >/dev/null 2>&1; then
        skip "case 12 [perl]" "flock is still on the minimal PATH"
    else
        lock_case perl "$MINI"
        report 75 "$(cat "$TMP/second.rc" 2>/dev/null)" \
            "case 12 [perl]: a second caller exits 75 while the lock is held (this is what pins \$^F=10)"
    fi
else
    skip "case 12 [perl]" "no perl"
fi

if have flock; then
    lock_case "flock(1)" "$PATH"
    rc=$(cat "$TMP/second.rc" 2>/dev/null)
    # Non-zero, not a specific code: the two flock builds report busy differently
    # (util-linux 1, busybox 1, and 69/255 respectively when the command cannot
    # be run), and the one caller distinguishes only zero from non-zero.
    report yes "$([ -n "$rc" ] && [ "$rc" != 0 ] && echo yes || echo no)" \
        "case 12 [flock(1)]: a busy lock is non-zero (got $rc)"
else
    skip "case 12 [flock(1)]" "no flock"
fi

# H1: a locked command that cannot be EXECUTED must not report success. The
# prune reads a 0 as "awk ran and the tmp is a valid replacement" and moves that
# tmp over the live log, so a backend that returns 0 here empties the store.
# exec fails for more than a missing file — EACCES, ENOEXEC, ETXTBSY, ENOMEM.
# The broken awk is a file with no execute bit rather than a dangling symlink,
# and NO working awk is on these PATHs: execvp skips an ENOENT entry and keeps
# searching, so a dangling one earlier in PATH proves nothing.
BROKEN="$TMP/brokenbin"; mkdir -p "$BROKEN"
printf '#!/bin/sh\nexit 0\n' > "$BROKEN/awk"; chmod 000 "$BROKEN/awk"
FULLBIN="$TMP/fullbin"; mkdir -p "$FULLBIN"
for t in bash sh sed grep touch mv rm find cat stat ls mkdir date tr perl true sleep; do
    p=$(command -v "$t") && ln -sf "$p" "$FULLBIN/$t"
done

exec_fail_rc() {  # $1=PATH for the caller -> the status lock_run reported
    rm -f "$LOCKF"
    ( PATH="$1"; lock_run "$LOCKF" "$BROKEN/awk" -v x=1 'BEGIN{}' </dev/null >/dev/null 2>&1; echo $? )
}

# The same fault through the prune: the live logs are the thing at stake.
prune_exec_fail() {  # $1=label $2=PATH
    local root="$TMP/execfail.$1"
    rm -rf "$root"; mkdir -p "$root"
    local o=$(( PRUNE_NOW - 10 * 86400 )) n=$(( PRUNE_NOW - 86400 ))
    local lg
    for lg in turn-log session-log focus-log; do
        printf '%s\tsid\told\n%s\tsid\tnew\n' "$o" "$n" > "$root/$lg.tsv"
    done
    probe 'session_prune_daily' SESSION_DATA_DIR="$root" SESSION_NOW="$PRUNE_NOW" PATH="$2" >/dev/null 2>&1
    report 2 "$(wc -l < "$root/turn-log.tsv" | tr -d ' ')" \
        "case 12 [$1]: a prune whose awk cannot be executed leaves the live turn log intact"
    report 2 "$(wc -l < "$root/session-log.tsv" | tr -d ' ')" \
        "case 12 [$1]: ... and the session log"
    report absent "$([ -s "$root/archive/turn-log.tsv" ] && echo present || echo absent)" \
        "case 12 [$1]: ... and archives nothing"
    rm -rf "$root"
}

if have perl; then
    if PATH="$FULLBIN" command -v flock >/dev/null 2>&1; then
        skip "case 12 [perl]: exec failure" "flock is on the minimal PATH"
    else
        report 127 "$(exec_fail_rc "$FULLBIN")" \
            "case 12 [perl]: a locked command that cannot be executed reports 127, not success"
        prune_exec_fail perl "$BROKEN:$FULLBIN"
    fi
else
    skip "case 12 [perl]: exec failure" "no perl"
fi
if have flock; then
    FLOCKBIN="$TMP/flockbin"; mkdir -p "$FLOCKBIN"
    for t in bash sh sed grep touch mv rm find cat stat ls mkdir date tr flock true sleep; do
        p=$(command -v "$t") && ln -sf "$p" "$FLOCKBIN/$t"
    done
    rc=$(exec_fail_rc "$FLOCKBIN")
    report yes "$([ "$rc" != 0 ] && echo yes || echo no)" \
        "case 12 [flock(1)]: a locked command that cannot be executed reports non-zero (got $rc)"
    prune_exec_fail "flock(1)" "$BROKEN:$FLOCKBIN"
else
    skip "case 12 [flock(1)]: exec failure" "no flock"
fi

# M1: two producers prune the same root — the statusline on every render and
# `session --session-end`. They must not share a temp file name: the redirect is
# applied by the caller's shell BEFORE the lock is tested, so a shared name lets
# the loser truncate the winner's file in flight and then delete it. The
# signature of that loss is rows present in BOTH the live log and the archive,
# which every later `session time --date` on an archived day double-counts.
}
sec_m1() {
echo "--- M1: concurrent prunes ---"
RACE_OLD=40000
RACE_NEW=5
RACE_PAIRS="${SESSION_TEST_RACE_PAIRS:-25}"
if [ "$RACE_PAIRS" = 0 ]; then
    skip "M1: concurrent prunes" "SESSION_TEST_RACE_PAIRS=0"
else
    RD="$TMP/race"; mkdir -p "$RD"
    # One template, copied per pair: building 40k rows 25 times would dominate.
    awk -v o=$(( PRUNE_NOW - 10 * 86400 )) -v n=$(( PRUNE_NOW - 86400 )) \
        -v old="$RACE_OLD" -v new="$RACE_NEW" \
        'BEGIN { for (i = 0; i < old; i++) printf "%s\tsid\told\n", o
                 for (i = 0; i < new; i++) printf "%s\tsid\tnew\n", n }' > "$RD/template.tsv"
    anomalies=0
    i=0
    while [ "$i" -lt "$RACE_PAIRS" ]; do
        rm -rf "$RD/root"; mkdir -p "$RD/root"
        cp "$RD/template.tsv" "$RD/root/turn-log.tsv"
        probe 'session_prune_daily' SESSION_DATA_DIR="$RD/root" SESSION_NOW="$PRUNE_NOW" >/dev/null 2>&1 &
        a=$!
        probe 'session_prune_daily' SESSION_DATA_DIR="$RD/root" SESSION_NOW="$PRUNE_NOW" >/dev/null 2>&1 &
        b=$!
        wait "$a" "$b"
        live=$(wc -l < "$RD/root/turn-log.tsv" | tr -d ' ')
        arch=0
        [ -s "$RD/root/archive/turn-log.tsv" ] && arch=$(wc -l < "$RD/root/archive/turn-log.tsv" | tr -d ' ')
        if [ "$live" != "$RACE_NEW" ] || [ "$arch" != "$RACE_OLD" ]; then
            anomalies=$(( anomalies + 1 ))
            printf '      anomaly: live=%s (want %s) archive=%s (want %s)\n' "$live" "$RACE_NEW" "$arch" "$RACE_OLD"
        fi
        i=$(( i + 1 ))
    done
    report 0 "$anomalies" "M1: $RACE_PAIRS concurrent prune pairs leave no row in both the live log and the archive"
    rm -rf "$RD"
fi
}

sec_lib_process() {
echo "--- lib acceptance: the process layer ---"

report "$PPID" "$(proc_ppid $$)" "proc_ppid of this shell is \$PPID"
report 1 "$( (proc_ppid 0 >/dev/null 2>&1); echo $? )" "proc_ppid of a pid that cannot exist fails"

env SESSION_TEST_MARK=hello-marker sleep 30 &
kid=$!
wait_cmdline "$kid" '^sleep 30'
report yes "$(proc_cmdline "$kid" | tr '\n' ' ' | grepq 'sleep 30' && echo yes || echo no)" \
    "proc_cmdline gives one argv word per line"
report "hello-marker" "$(proc_env "$kid" SESSION_TEST_MARK)" "proc_env reads a variable out of another process"
report "" "$(proc_env "$kid" SESSION_TEST_NOT_SET)" "proc_env is empty for a variable that is not set"

# The ps branch — what runs on macOS. session_have_proc is overridden rather than
# faked away so the same code path is exercised on a machine that has /proc.
if ps -o ppid= -p $$ >/dev/null 2>&1; then
    report "$PPID" "$( session_have_proc() { return 1; }; proc_ppid $$ )" \
        "proc_ppid falls back to ps"
    report yes "$( session_have_proc() { return 1; }; proc_cmdline "$kid" | tr '\n' ' ' | grepq 'sleep' && echo yes || echo no )" \
        "proc_cmdline falls back to ps"
else
    skip "proc_* ps fallback" "this ps does not take -o ppid= -p"
fi
if ps -Eww -o command= -p $$ >/dev/null 2>&1; then
    report "hello-marker" "$( session_have_proc() { return 1; }; proc_env "$kid" SESSION_TEST_MARK )" \
        "proc_env falls back to ps -Eww"
else
    skip "proc_env ps -Eww fallback" "this ps rejects -E; the branch is Darwin-only and unverified here"
fi
kill "$kid" 2>/dev/null
wait "$kid" 2>/dev/null
}

sec_lib_files() {
echo "--- lib acceptance: files ---"

echo hi > "$TMP/real-file"
report "$(stat -c %Y "$TMP/real-file" 2>/dev/null || stat -f %m "$TMP/real-file")" "$(mtime_of "$TMP/real-file")" \
    "mtime_of reads a modification time"
report 1 "$( (mtime_of "$TMP/nope" >/dev/null 2>&1); echo $? )" "mtime_of fails on a missing file"

mkdir -p "$TMP/realdir/sub"
ln -sfn "$TMP/realdir" "$TMP/dirlink"
ln -sf "$TMP/real-file" "$TMP/abslink"
( cd "$TMP" && ln -sf real-file rellink )
report "$TMP/real-file" "$(realpath_of "$TMP/real-file")" "realpath_of leaves a real path alone"
report "$TMP/real-file" "$(realpath_of "$TMP/abslink")"   "realpath_of follows an absolute symlink"
report "$TMP/real-file" "$(realpath_of "$TMP/rellink")"   "realpath_of follows a relative symlink"
report "$TMP/realdir/sub" "$(realpath_of "$TMP/dirlink/sub")" "realpath_of resolves a symlinked parent directory"
report "$TMP/no-such-dir/x" "$(realpath_of "$TMP/no-such-dir/x")" "realpath_of leaves an unresolvable path unchanged"
report "/" "$(realpath_of /)" "realpath_of handles the root directory"
# L4: cd consults CDPATH for any operand not starting with / or . — and ECHOES
# the directory it landed in, so a poisoned CDPATH both misresolves the path and
# adds a line to the captured output.
mkdir -p "$TMP/cdtrap/sub" "$TMP/cdreal/sub"
: > "$TMP/cdreal/sub/file"
report "$TMP/cdreal/sub/file" "$( cd "$TMP/cdreal" && CDPATH="$TMP/cdtrap" realpath_of sub/file )" \
    "realpath_of ignores CDPATH"
}

sec_lib_prune() {
echo "--- lib acceptance: session_prune_daily ---"

# Anchored to the real clock: the marker's mtime is a real file time, so a fake
# "now" in the past would make the once-a-day check read as "pruned in the future".
NOW=$(date +%s)
PR="$TMP/pruneroot"
mkdir -p "$PR/sessions" "$PR/panes"
old=$(( NOW - 10 * 86400 ))     # past the 8-day horizon
new=$(( NOW - 1 * 86400 ))
for lg in turn-log session-log focus-log; do
    printf '%s\tsid\told\n%s\tsid\tnew\n' "$old" "$new" > "$PR/$lg.tsv"
done
touch -t 202001010000 "$PR/sessions/stale.json" "$PR/panes/stale"
touch "$PR/sessions/fresh.json" "$PR/panes/fresh"

probe 'session_prune_daily' SESSION_DATA_DIR="$PR" SESSION_NOW="$NOW"
report yes "$([ -e "$PR/.session-log-pruned" ] && echo yes || echo no)" "prune: the marker is written"
report "$new	sid	new" "$(cat "$PR/turn-log.tsv")"    "prune: the live turn log keeps only rows inside the horizon"
report "$old	sid	old" "$(cat "$PR/archive/turn-log.tsv")" "prune: older rows move to the archive"
report "$new	sid	new" "$(cat "$PR/session-log.tsv")" "prune: the session log is pruned too"
report "$new	sid	new" "$(cat "$PR/focus-log.tsv")"   "prune: the focus log is pruned too"
report "absent" "$([ -e "$PR/sessions/stale.json" ] && echo present || echo absent)" "prune: dead session snapshots are swept"
report "present" "$([ -e "$PR/sessions/fresh.json" ] && echo present || echo absent)" "prune: live session snapshots survive"
report "absent" "$([ -e "$PR/panes/stale" ] && echo present || echo absent)" "prune: dead pane entries are swept"
report "present" "$([ -e "$PR/panes/fresh" ] && echo present || echo absent)" "prune: live pane entries survive"
report "absent" "$(ls "$PR"/*.tmp* >/dev/null 2>&1 && echo present || echo absent)" "prune: no temp file is left behind"

# Once a day: a second call the same day must not touch the logs, which is what
# keeps the statusline's per-render cost at two stats.
printf '%s\tsid\tsecond-old\n' "$old" >> "$PR/turn-log.tsv"
probe 'session_prune_daily' SESSION_DATA_DIR="$PR" SESSION_NOW="$NOW"
report yes "$(grep -q 'second-old' "$PR/turn-log.tsv" && echo yes || echo no)" \
    "prune: a second call inside 24h does nothing"
probe 'session_prune_daily' SESSION_DATA_DIR="$PR" SESSION_NOW="$(( NOW + 86401 ))"
report no "$(grep -q 'second-old' "$PR/turn-log.tsv" && echo yes || echo no)" \
    "prune: a call a day later prunes again"

# Claude Code cancels a status line run when a newer update arrives, and a render
# cut off after it created its temp file leaves the file behind: its name carries
# the render's pid, so nothing ever writes it again. The prune sweeps them once
# they are old enough that no render can still be about to move one into place.
touch -t 202001010000 "$PR/last-status.a@example.test.json.tmp.123" "$PR/turn-log.tsv.tmp.456"
touch "$PR/last-status.a@example.test.json.tmp.789"
printf '{}\n' > "$PR/last-status.a@example.test.json"; touch -t 202001010000 "$PR/last-status.a@example.test.json"
printf 'x\n' > "$PR/tmp.notes"; touch -t 202001010000 "$PR/tmp.notes"
probe 'session_prune_daily' SESSION_DATA_DIR="$PR" SESSION_NOW="$(( NOW + 2 * 86401 ))"
report "absent absent" \
    "$([ -e "$PR/last-status.a@example.test.json.tmp.123" ] && echo present || echo absent) $([ -e "$PR/turn-log.tsv.tmp.456" ] && echo present || echo absent)" \
    "prune: temp files an hour old or more are swept from the data root"
report present "$([ -e "$PR/last-status.a@example.test.json.tmp.789" ] && echo present || echo absent)" \
    "prune: ... and one a render may still be about to move into place is not"
report "present present" \
    "$([ -e "$PR/last-status.a@example.test.json" ] && echo present || echo absent) $([ -e "$PR/tmp.notes" ] && echo present || echo absent)" \
    "prune: ... and nothing else in the root is touched, however old"

# The data root may be a symlink (a root kept on another volume): find does not
# follow the one it is handed unless it ends in a slash.
PRL="$TMP/prunereal"; mkdir -p "$PRL"; ln -s "$PRL" "$TMP/prunelink"
touch -t 202001010000 "$PRL/last-status.a@example.test.json.tmp.321"
probe 'session_prune_daily' SESSION_DATA_DIR="$TMP/prunelink" SESSION_NOW="$NOW"
report absent "$([ -e "$PRL/last-status.a@example.test.json.tmp.321" ] && echo present || echo absent)" \
    "prune: the temp-file sweep reaches a data root that is a symlink"

EMPTY="$TMP/emptyroot"
report "0 absent" \
    "$(probe 'session_prune_daily; printf "%s %s\n" "$?" "$([ -d "$SESSION_DATA" ] && echo present || echo absent)"' SESSION_DATA_DIR="$EMPTY" SESSION_NOW="$NOW")" \
    "prune: no data root means exit 0 and nothing created"

}

# ═══════════════════════════════════════════════════════════════════════════════
# The CLI itself. Every case runs `session` as a subprocess under `env -i` with a
# fixture config dir and data root, so nothing here can read the real store or
# the real login. CLAUDE_CODE_SESSION_ID is always set explicitly: this suite
# runs INSIDE a Claude Code session, whose ancestors export it, and resolve_sid's
# ancestor walk would otherwise reach the real session and pass for the wrong
# reason.
# ═══════════════════════════════════════════════════════════════════════════════

BIN="$SDIR/session"
UUID=11111111-1111-1111-1111-111111111111
UUID2=99999999-9999-9999-9999-999999999999

world() {  # -> a fresh fixture world: $w/cfg (config dir) + $w/data (data root)
    local w
    w=$(mktemp -d "$TMP/w.XXXXXX")
    mkdir -p "$w/cfg/sessions" "$w/data/sessions" "$w/data/panes"
    printf '%s\n' "$w"
}

# sess WORLD [VAR=VAL ...] -- <session args>
# The env assignments land after the defaults, and `env` lets a later assignment
# win, so a case can override PATH, the session id, the grace, anything.
sess() {
    local w=$1; shift
    local e=""
    while [ $# -gt 0 ] && [ "$1" != -- ]; do e="$e $1"; shift; done
    [ "${1:-}" = -- ] && shift
    env -i PATH="$PATH" HOME="$FH" TZ="${TZ:-UTC}" \
        CLAUDE_CONFIG_DIR="$w/cfg" SESSION_DATA_DIR="$w/data" \
        SESSION_ACCOUNTS_DIR="$w/cfg/accounts" \
        SESSION_RESUME_QUEUE="$w/data/resume-queue.tsv" \
        CLAUDE_CODE_SESSION_ID="$UUID" \
        $e timeout 60 bash "$BIN" "$@"
}

# A statusline cache for one login. Percentages and reset stamps are arguments
# because the guard and the stale branches key on them.
mkcache() {  # WORLD LOGIN FIVE% WEEK% FIVE_RESET WEEK_RESET
    printf '{"rate_limits":{"five_hour":{"used_percentage":%s,"resets_at":%s},"seven_day":{"used_percentage":%s,"resets_at":%s}},"context_window":{"used_percentage":42},"model":{"display_name":"Fable 5"},"version":"2.1.233"}\n' \
        "$3" "$5" "$4" "$6" > "$1/data/last-status.$2.json"
}
mklogin() {  # WORLD EMAIL — the config dir's identity, which keys the cache
    printf '{"oauthAccount":{"emailAddress":"%s"}}\n' "$2" > "$1/cfg/.claude.json"
}

# The waiter fails closed when it cannot find a claude ancestor, so a test
# that expects it to ARM has to supply one. Running the CLI under a parent
# whose argv[0] is `claude` is what production looks like; without this the
# arming cases pass natively only because the suite itself runs inside a
# Claude Code session, and fail in a container that has no such ancestor.
cat > "$TMP/asclaude.sh" <<'ASCEOF'
# $1 = the session binary; the rest are its arguments. Reached as
#   bash -c 'exec -a claude bash "$@"' _ asclaude.sh <bin> <args...>
b=$1; shift
timeout 60 bash "$b" "$@"
ASCEOF
claude_sess() {  # WORLD [VAR=VAL ...] -- <session args>
    local w=$1; shift
    local e=""
    while [ $# -gt 0 ] && [ "$1" != -- ]; do e="$e $1"; shift; done
    [ "${1:-}" = -- ] && shift
    env -i PATH="$PATH" HOME="$FH" TZ=UTC \
        CLAUDE_CONFIG_DIR="$w/cfg" SESSION_DATA_DIR="$w/data" \
        CLAUDE_CODE_SESSION_ID="$UUID" $e \
        bash -c 'exec -a claude bash "$@"' _ "$TMP/asclaude.sh" "$BIN" "$@"
}

# A world for `session borrow`: two config dirs, each with its own file login
# and identity, the ten entries a borrowing session must share (real directories
# in the primary one, links to them in the home one), a data root, and a borrow
# link directory whose cfg and home both name the home folder. Prints the world's
# directory; its pieces are $b/home-cfg, $b/primary-cfg, $b/data and $b/link.
borrow_world() {
    local b c e
    b=$(mktemp -d "$TMP/b.XXXXXX")
    mkdir -p "$b/home-cfg" "$b/primary-cfg" "$b/data/sessions" "$b/data/panes" "$b/link"
    for c in home primary; do
        printf '{"claudeAiOauth":{"accessToken":"tok","refreshTokenExpiresAt":4000000000000}}\n' > "$b/$c-cfg/.credentials.json"
        printf '{"oauthAccount":{"emailAddress":"%s@example.com"}}\n' "$c" > "$b/$c-cfg/.claude.json"
    done
    for e in projects sessions plugins shell-snapshots session-env file-history paste-cache tasks plans .session-compact-off; do
        mkdir "$b/primary-cfg/$e"
        ln -s "$b/primary-cfg/$e" "$b/home-cfg/$e"
    done
    ln -s "$b/home-cfg" "$b/link/home"
    ln -s "$b/home-cfg" "$b/link/cfg"
    printf '%s\n' "$b"
}

# bsess WORLD [VAR=VAL ...] -- <session args>: `sess` for a session launched
# through the world's borrow link. The caller's assignments come last, so they win.
bsess() {
    local b=$1; shift
    sess "$b" CLAUDE_CONFIG_DIR="$b/link/cfg" SESSION_PRIMARY_CFG="$b/primary-cfg" \
        SESSION_DATA_DIR="$b/data" SESSION_ACCOUNTS_DIR="$b/accounts" "$@"
}

# claude_bsess WORLD [VAR=VAL ...] -- <session args>: `claude_sess` through the
# same link.
claude_bsess() {
    local b=$1; shift
    claude_sess "$b" CLAUDE_CONFIG_DIR="$b/link/cfg" SESSION_PRIMARY_CFG="$b/primary-cfg" \
        SESSION_DATA_DIR="$b/data" "$@"
}

# The lock directories Claude Code takes around a credential or config write,
# for both folders of a borrow world: the ones that exist, one per line.
borrow_locks_left() {  # WORLD
    local f l
    for f in home-cfg primary-cfg; do
        for l in "$1/$f/.oauth_refresh.lock" "$1/$f/.storage-write.lock" "$1/$f/.claude.json.lock" "$1/$f.lock"; do
            if [ -e "$l" ]; then printf '%s\n' "$l"; fi
        done
    done
}

# A PATH holding the usual tools MINUS one, for the "this host has no tmux"
# branches. Symlinks, so the excluded name is genuinely unreachable.
minipath() {  # EXCLUDED -> bin dir
    local ex="$1" d t p
    d=$(mktemp -d "$TMP/bin.XXXXXX")
    for t in bash sh env timeout jq perl sed awk gawk mawk grep egrep cut sort tr \
             find ls cat rm mkdir mv cp touch stat date column pgrep sleep chmod \
             id ln wc basename dirname uname flock; do
        [ "$t" = "$ex" ] && continue
        p=$(command -v "$t" 2>/dev/null) || continue
        case "$p" in /*) ln -sf "$p" "$d/$t" ;; esac
    done
    printf '%s\n' "$d"
}

# A curl that answers the usage endpoint from files instead of the network:
# body.<token> is the response body and status.<token> its HTTP status (200
# when there is no status file, 000 for a transport failure — what real curl
# reports when no response arrived). It notes every token it was asked with in
# asked.<token> and logs its argv, which is what makes "the token never rides
# argv" checkable. %{http_code} is written only when -w asks for that exact
# field, so a changed format reads as a missing status rather than as one the
# stub invented, and a call with no -o is refused rather than answered on
# stdout: every caller in this tree reads the status, which needs the body in a
# file.
curlstub() {  # -> a bin directory holding the stub
    local d
    d=$(mktemp -d "$TMP/curlstub.XXXXXX")
    cat > "$d/curl" <<'CURLEOF'
#!/usr/bin/env bash
d=$(dirname "$0"); out=""; wfmt=""; url=""
printf '%s\n' "$*" >> "$d/argv"
while [ $# -gt 0 ]; do
    case "$1" in
        -o) out="$2"; shift ;;
        -w) wfmt="$2"; shift ;;
        https://*) url="$1" ;;
    esac
    shift
done
tok=$(sed -n 's/^header = "Authorization: Bearer \(.*\)"$/\1/p')
[ -n "$tok" ] || exit 2
# The profile endpoint answers from its own files, so a token's usage body and
# its profile body never stand in for each other, and its own marker says it
# was asked.
case "$url" in
    */api/oauth/profile) : > "$d/profiled.$tok"; bf="$d/profile.$tok"; sf="$d/pstatus.$tok" ;;
    *)                   : > "$d/asked.$tok";    bf="$d/body.$tok";    sf="$d/status.$tok" ;;
esac
[ -n "$out" ] || { echo "curl stub: called with no -o FILE" >&2; exit 2; }
# Something that happens while the request is in flight, for a case that needs
# the world to move under it.
[ -x "$d/during.$tok" ] && "$d/during.$tok"
code=200
[ -f "$sf" ] && code=$(cat "$sf")
emit_code() { case "$wfmt" in *'%{http_code}'*) printf '%s' "$code" ;; esac; }
if [ "$code" = 000 ]; then emit_code; exit 7; fi
if [ -f "$bf" ]; then cat "$bf" > "$out"; else : > "$out"; fi
emit_code
exit 0
CURLEOF
    chmod +x "$d/curl"
    printf '%s\n' "$d"
}

sec_case2() {
echo "--- case 2: the seven lifecycle modes append one row each ---"

if ! have jq; then
    skip "case 2: lifecycle rows" "no jq"
else
    W2=$(world)
    for pair in "--turn-end e" "--turn-fail f" "--session-end x" \
                "--subagent-start a" "--subagent-end z" "--compact-mark c" "--perm-mark p"; do
        m=${pair%% *}; ev=${pair##* }
        : > "$W2/data/turn-log.tsv"
        out=$(printf '{"session_id":"%s","prompt_id":"p1","agent_id":"ag1","reason":"clear","error_type":"rate_limit","agent_type":"explore","trigger":"auto"}' "$UUID" \
              | sess "$W2" -- "$m" 2>/dev/null)
        rc=$?
        report 0  "$rc"  "case 2 [$m]: exits 0"
        report "" "$out" "case 2 [$m]: writes nothing to stdout"
        report 1 "$(grep -c . "$W2/data/turn-log.tsv")" "case 2 [$m]: appends exactly one row"
        report 6 "$(awk -F'\t' 'NR==1{print NF}' "$W2/data/turn-log.tsv")" "case 2 [$m]: the row has six columns"
        report "$ev" "$(awk -F'\t' 'NR==1{print $3}' "$W2/data/turn-log.tsv")" "case 2 [$m]: the row's event letter"
        report "$UUID" "$(awk -F'\t' 'NR==1{print $2}' "$W2/data/turn-log.tsv")" "case 2 [$m]: the row carries the payload's session id"
    done

    for bad in "" "not json at all" "{unbalanced"; do
        : > "$W2/data/turn-log.tsv"
        out=$(printf '%s' "$bad" | sess "$W2" -- --turn-end 2>/dev/null)
        rc=$?
        report 0  "$rc"  "case 2 [stdin='$bad']: exits 0"
        report "" "$out" "case 2 [stdin='$bad']: writes nothing to stdout"
        report 0 "$(grep -c . "$W2/data/turn-log.tsv")" "case 2 [stdin='$bad']: appends no row"
    done

    # The payload Claude Code documents for SessionEnd, field for field.
    : > "$W2/data/turn-log.tsv"
    printf '{"session_id":"%s","transcript_path":"/t.jsonl","cwd":"/w","hook_event_name":"SessionEnd","reason":"exit"}' "$UUID" \
        | sess "$W2" -- --session-end >/dev/null 2>&1
    report "x	exit" "$(awk -F'\t' 'NR==1{print $3 "\t" $5}' "$W2/data/turn-log.tsv")" \
        "case 2: the documented SessionEnd payload logs its reason as the detail"

    # The PostCompact payload as captured from Claude Code 2.1.301 (compact_summary shortened).
    : > "$W2/data/turn-log.tsv"
    printf '{"session_id":"%s","transcript_path":"/t.jsonl","cwd":"/w","prompt_id":"p1","hook_event_name":"PostCompact","trigger":"auto","compact_summary":"Summary"}' "$UUID" \
        | sess "$W2" -- --compact-mark >/dev/null 2>&1
    report "c	auto" "$(awk -F'\t' 'NR==1{print $3 "\t" $5}' "$W2/data/turn-log.tsv")" \
        "case 2: the PostCompact payload logs its trigger (manual or auto) as the detail"

    # A hostile detail: the row separator, the row terminator, and a whole forged
    # row. jq's @tsv escapes all three, so the log gains one row, not three.
    : > "$W2/data/turn-log.tsv"
    forged=$(printf 'rate_limit\tforged\n9999999999\tdeadbeef\ts\t-\t-\t-')
    jq -cn --arg s "$UUID" --arg e "$forged" '{session_id:$s, error_type:$e}' \
        | sess "$W2" -- --turn-fail >/dev/null 2>&1
    report 1 "$(grep -c . "$W2/data/turn-log.tsv")" \
        "case 2: a tab, a newline and a forged row inside error_type still append exactly one row"
    report 6 "$(awk -F'\t' 'NR==1{print NF}' "$W2/data/turn-log.tsv")" \
        "case 2: ... with six columns (the separators are escaped, not written)"
    report 0 "$(awk -F'\t' '$2=="deadbeef"' "$W2/data/turn-log.tsv" | grep -c . || true)" \
        "case 2: ... and the forged session id never becomes a row of its own"
    report yes "$(grep -q 'forged' "$W2/data/turn-log.tsv" && echo yes || echo no)" \
        "case 2: ... the hostile text survives inside the detail field, escaped"

    echo "--- case 3: no data root ---"
    NW=$(mktemp -d "$TMP/nw.XXXXXX"); mkdir -p "$NW/cfg"
    out=$(printf '{"session_id":"%s"}' "$UUID" | sess "$NW" -- --turn-end 2>/dev/null)
    rc=$?
    report 0  "$rc"  "case 3: a lifecycle mode with no data root exits 0"
    report "" "$out" "case 3: ... and writes nothing to stdout"
    report absent "$([ -e "$NW/data" ] && echo present || echo absent)" \
        "case 3: ... and creates nothing"
fi
}

sec_case9() {
echo "--- case 9: identity from the environment, and cross-session lookup ---"

if ! have jq; then
    skip "case 9: identity" "no jq"
else
    W9=$(world)
    report "$UUID" "$(sess "$W9" -- whoami --id)" "case 9: whoami --id is the environment's session id"
    printf '{"session_name":"Brief bias adjustment"}\n' > "$W9/data/sessions/$UUID.json"
    printf '{"session_name":"Port the session CLI"}\n'   > "$W9/data/sessions/$UUID2.json"
    report "Brief bias adjustment" "$(sess "$W9" -- name "$UUID")" \
        "case 9: session name resolves a full id off a usage snapshot"
    report "Port the session CLI" "$(sess "$W9" -- name "${UUID2%%-*}")" \
        "case 9: ... and an 8-char prefix too"
    report "$UUID" "$(sess "$W9" -- id 'bias adjust')" \
        "case 9: session id resolves a title substring, case-insensitively"
    report 1 "$( (sess "$W9" -- name 00000000 >/dev/null 2>&1); echo $? )" \
        "case 9: an id that matches nothing exits 1"

    # Every real invocation reaches the CLI through a symlink on PATH, which is
    # the whole reason the entry prologue walks symlinks at all — and nothing
    # exercised that until now.
    BINL=$(mktemp -d "$TMP/bindir.XXXXXX"); ln -sf "$BIN" "$BINL/session"
    report "$UUID" "$(env -i PATH="$BINL:$PATH" HOME="$FH" TZ=UTC \
        CLAUDE_CONFIG_DIR="$W9/cfg" SESSION_DATA_DIR="$W9/data" \
        CLAUDE_CODE_SESSION_ID="$UUID" timeout 30 session whoami --id 2>&1)" \
        "case 9: the CLI answers through a bindir symlink, which is how it is always reached"
fi
}

sec_case10() {
echo "--- case 10: guard, json and the missing-cache exits ---"

if ! have jq; then
    skip "case 10: guard/json" "no jq"
else
    W10=$(world)
    mklogin "$W10" me@example.com
    NOWI=$(date +%s)

    out=$(sess "$W10" -- --guard 2>&1); rc=$?
    report 1 "$rc" "case 10: --guard without a cache exits 1"

    mkcache "$W10" me@example.com 10 10 $(( NOWI + 600 )) $(( NOWI + 6000 ))
    out=$(sess "$W10" FIVE_GUARD=50 WEEK_GUARD=off -- --guard); rc=$?
    report 0 "$rc" "case 10: --guard under the cap exits 0"
    report OK "$(printf '%s' "$out" | cut -d: -f1)" "case 10: ... and says OK"

    mkcache "$W10" me@example.com 99 10 $(( NOWI + 600 )) $(( NOWI + 6000 ))
    out=$(sess "$W10" FIVE_GUARD=50 WEEK_GUARD=off -- --guard); rc=$?
    report 3 "$rc" "case 10: --guard over the cap exits 3"
    report PAUSE "$(printf '%s' "$out" | cut -d: -f1)" "case 10: ... and says PAUSE"

    out=$(sess "$W10" -- --json)
    report "me@example.com" "$(printf '%s' "$out" | jq -r '.account')" "case 10: --json names the login"
    report 99 "$(printf '%s' "$out" | jq -r '.rate_limits.five_hour.used_percentage')" \
        "case 10: --json carries the cache's rate_limits"

    W10b=$(world); mklogin "$W10b" me@example.com
    out=$( (sess "$W10b" >/dev/null) 2>&1 ); rc=$?
    report 1 "$rc" "case 10: the overview without a cache exits 1"
    report yes "$(printf '%s' "$out" | grepq 'no cache at' && echo yes || echo no)" \
        "case 10: ... naming the file it looked for"
    report yes "$(printf '%s' "$out" | grepq "$W10b/data" && echo yes || echo no)" \
        "case 10: ... under the injected data root, not a built-in one"

    # --compact never errors: it is wired into a prompt hook.
    out=$(sess "$W10b" -- --compact); rc=$?
    report 0 "$rc" "case 10: --compact without a cache still exits 0"
    report yes "$(printf '%s' "$out" | grepq 'Claude usage limits' && echo yes || echo no)" \
        "case 10: ... and still prints its self-identifying line"
fi
}

# `account` prints a table: [live] # LOGIN 5H RESET WEEK RESET FABLE AGE.
# nolive drops the live label so every row splits the same way; acol LOGIN N
# then prints column N of that login's row, matched on the whole login so a
# plan never matches its own seat's row.
nolive() { printf '%s\n' "$out" | sed 's/^  live /       /'; }
acol() { nolive | awk -v l="$1" -v n="$2" '$2 == l { print $n }'; }

sec_case14() {
echo "--- case 14: account (vault, swap, and the macOS shape) ---"

if ! have jq; then
    skip "case 14: account" "no jq"
else
    W14=$(world)
    V="$W14/vault"
    mklogin "$W14" a@example.com
    printf '{"claudeAiOauth":{"accessToken":"tok-a"},"mcpOAuth":{"granola":"keep-me"}}\n' > "$W14/cfg/.credentials.json"

    out=$(sess "$W14" SESSION_ACCOUNTS_DIR="$V" -- account save 2>&1); rc=$?
    report 0 "$rc" "case 14: account save exits 0 with a live login"
    report yes "$([ -s "$V/a@example.com.json" ] && echo yes || echo no)" \
        "case 14: ... and vaults it under SESSION_ACCOUNTS_DIR"
    report "tok-a" "$(jq -r '.claudeAiOauth.accessToken' "$V/a@example.com.json")" \
        "case 14: ... carrying that login's oauth block"
    report 700 "$(stat -c %a "$V" 2>/dev/null || stat -f %Lp "$V")" "case 14: the vault is mode 700"

    # A second login, then switch back to the first.
    mklogin "$W14" b@example.com
    printf '{"claudeAiOauth":{"accessToken":"tok-b"},"mcpOAuth":{"granola":"keep-me"}}\n' > "$W14/cfg/.credentials.json"
    sess "$W14" SESSION_ACCOUNTS_DIR="$V" -- account save >/dev/null 2>&1
    out=$(sess "$W14" SESSION_ACCOUNTS_DIR="$V" -- account use a@ 2>&1); rc=$?
    report 0 "$rc" "case 14: account use exits 0"
    report "tok-a" "$(jq -r '.claudeAiOauth.accessToken' "$W14/cfg/.credentials.json")" \
        "case 14: ... swapping claudeAiOauth to the named login"
    report "keep-me" "$(jq -r '.mcpOAuth.granola' "$W14/cfg/.credentials.json")" \
        "case 14: ... and leaving mcpOAuth (not account-scoped) alone"
    report "a@example.com" "$(jq -r '.oauthAccount.emailAddress' "$W14/cfg/.claude.json")" \
        "case 14: ... and moving the identity with it"

    # `list` reads each vaulted login's own cache — the path that needs a
    # portable mtime, since a vault entry's age is printed beside its limits.
    NOWI=$(date +%s)
    mkcache "$W14" a@example.com 12 34 $(( NOWI + 600 )) $(( NOWI + 6000 ))
    out=$(sess "$W14" SESSION_ACCOUNTS_DIR="$V" -- account 2>&1); rc=$?
    report 0 "$rc" "case 14: account list exits 0"
    report yes "$(printf '%s' "$out" | grepq 'a@example.com' && echo yes || echo no)" \
        "case 14: ... listing the vaulted login"
    report "12% 34% now" "$(acol a@example.com 3) $(acol a@example.com 5) $(acol a@example.com 8)" \
        "case 14: ... with that login's cached headroom in the 5H and WEEK columns, and its age (a portable stat)"

    # A cache whose payload carried no 5h window at all (the statusline skips
    # that segment when it happens) lists it as n/a, never as -1%.
    printf '{"rate_limits":{"seven_day":{"used_percentage":34,"resets_at":%s}},"context_window":{"used_percentage":42},"model":{"display_name":"Fable 5"},"version":"2.1.233"}\n' \
        $(( NOWI + 6000 )) > "$W14/data/last-status.b@example.com.json"
    out=$(sess "$W14" SESSION_ACCOUNTS_DIR="$V" -- account 2>&1)
    report "n/a ? 34%" "$(acol b@example.com 3) $(acol b@example.com 4) $(acol b@example.com 5)" \
        "case 14: a cache with no 5h window lists it as n/a beside the weekly it does carry"
    report no "$(printf '%s' "$out" | grepq -F -- '-1%' && echo yes || echo no)" \
        "case 14: ... and no -1% appears anywhere in the listing"

    # A login whose sign-in has ended (refresh and access token both past) has
    # only frozen figures, which read as ~0%: it lists as out, and `use` refuses
    # it, because installed it fails its renewal and every session signs out.
    W14e=$(world); V14e="$W14e/vault"; mkdir -p "$V14e"
    mklogin "$W14e" a@example.com
    printf '{"claudeAiOauth":{"accessToken":"tok-a","expiresAt":4000000000000,"refreshTokenExpiresAt":4000000000000}}\n' \
        > "$W14e/cfg/.credentials.json"
    printf '{"email":"a@example.com","login":"a@example.com","oauthAccount":{"emailAddress":"a@example.com"},"claudeAiOauth":{"accessToken":"tok-a","expiresAt":4000000000000,"refreshTokenExpiresAt":4000000000000}}\n' \
        > "$V14e/a@example.com.json"
    printf '{"email":"old@example.com","login":"old@example.com","oauthAccount":{"emailAddress":"old@example.com"},"claudeAiOauth":{"accessToken":"tok-old","expiresAt":1000,"refreshTokenExpiresAt":2000}}\n' \
        > "$V14e/old@example.com.json"
    out=$(sess "$W14e" SESSION_ACCOUNTS_DIR="$V14e" -- account 2>&1)
    report out "$(printf '%s\n' "$out" | awk '$3 == "old@example.com" { print $1 }')" \
        "case 14: a login whose sign-in has ended lists as out"
    report live "$(printf '%s\n' "$out" | awk '$3 == "a@example.com" { print $1 }')" \
        "case 14: ... beside the live one, still marked live"
    report yes "$(printf '%s' "$out" | grepq 'sign-in has ended' && echo yes || echo no)" \
        "case 14: ... under a line saying what out means"
    out=$( (sess "$W14e" SESSION_ACCOUNTS_DIR="$V14e" -- account use old@ >/dev/null) 2>&1 ); rc=$?
    report 1 "$rc" "case 14: account use refuses a login whose sign-in has ended"
    report yes "$(printf '%s' "$out" | grepq 'run /login' && echo yes || echo no)" \
        "case 14: ... naming /login as the way back"
    report tok-a "$(jq -r '.claudeAiOauth.accessToken' "$W14e/cfg/.credentials.json")" \
        "case 14: ... and installing nothing"
    out=$(sess "$W14" SESSION_ACCOUNTS_DIR="$V" -- account 2>&1)
    report no "$(printf '%s' "$out" | grepq 'sign-in has ended' && echo yes || echo no)" \
        "case 14: a listing with no ended sign-in carries no such line"
    # The live login, working, whose saved copy reads as ended (renewed since
    # the vault last saw it): it is already installed, not refused.
    W14l=$(world); V14l="$W14l/vault"; mkdir -p "$V14l"
    mklogin "$W14l" old@example.com
    printf '{"claudeAiOauth":{"accessToken":"tok-new","expiresAt":4000000000000,"refreshTokenExpiresAt":2000}}\n' \
        > "$W14l/cfg/.credentials.json"
    cp "$V14e/old@example.com.json" "$V14l/"
    out=$(sess "$W14l" SESSION_ACCOUNTS_DIR="$V14l" -- account use old@ 2>&1); rc=$?
    report 0 "$rc" "case 14: account use on the working live login whose saved copy has ended exits 0"
    report yes "$(printf '%s' "$out" | grepq 'already on old@example.com' && echo yes || echo no)" \
        "case 14: ... saying it is already on it"

    # The macOS shape: credentials live in the Keychain, so there is no
    # .credentials.json to swap. Everything else must keep working.
    M14=$(world); MV="$M14/vault"
    mkdir -p "$MV"; cp "$V/a@example.com.json" "$MV/"
    mklogin "$M14" a@example.com
    NOWI=$(date +%s)
    mkcache "$M14" a@example.com 12 34 $(( NOWI + 600 )) $(( NOWI + 6000 ))
    out=$( (sess "$M14" SESSION_ACCOUNTS_DIR="$MV" -- account use a@ >/dev/null) 2>&1 ); rc=$?
    report 1 "$rc" "case 14 [macOS shape]: account use refuses without .credentials.json"
    report yes "$(printf '%s' "$out" | grepq 'Keychain' && echo yes || echo no)" \
        "case 14 [macOS shape]: ... naming the Keychain as the reason"
    out=$( (sess "$M14" SESSION_ACCOUNTS_DIR="$MV" -- account save >/dev/null) 2>&1 ); rc=$?
    report 1 "$rc" "case 14 [macOS shape]: account save exits 1"
    report yes "$(printf '%s' "$out" | grepq 'nothing to save' && echo yes || echo no)" \
        "case 14 [macOS shape]: ... saying there is nothing to save"
    out=$(sess "$M14" SESSION_ACCOUNTS_DIR="$MV" -- account 2>&1); rc=$?
    report 0 "$rc" "case 14 [macOS shape]: account list still works"
    report yes "$(printf '%s' "$out" | grepq 'a@example.com' && echo yes || echo no)" \
        "case 14 [macOS shape]: ... and still lists the vault"

    # One email, two organisations: a personal Max plan and a Team seat. Their
    # credentials and rate-limit windows are separate, so they are two logins —
    # the seat's name carries the organisation, the plan's stays the bare email
    # (2026-09-15: keyed by email, `/login` into the seat overwrote the plan).
    W14b=$(world); V2="$W14b/vault"
    mklogin "$W14b" me@example.com
    printf '{"claudeAiOauth":{"accessToken":"tok-max"},"mcpOAuth":{}}\n' > "$W14b/cfg/.credentials.json"
    sess "$W14b" SESSION_ACCOUNTS_DIR="$V2" -- account save >/dev/null 2>&1
    printf '{"oauthAccount":{"emailAddress":"me@example.com","organizationType":"claude_team","organizationName":"Example Org"}}\n' > "$W14b/cfg/.claude.json"
    printf '{"claudeAiOauth":{"accessToken":"tok-team"},"mcpOAuth":{}}\n' > "$W14b/cfg/.credentials.json"
    out=$(sess "$W14b" SESSION_ACCOUNTS_DIR="$V2" -- account save 2>&1); rc=$?
    report 0 "$rc" "case 14 [same email]: saving a Team seat on an already-vaulted email exits 0"
    report yes "$([ -s "$V2/me@example.com+example-org.json" ] && echo yes || echo no)" \
        "case 14 [same email]: ... under <email>+<org slug>"
    report "tok-max" "$(jq -r '.claudeAiOauth.accessToken' "$V2/me@example.com.json")" \
        "case 14 [same email]: ... leaving the Max plan's entry untouched"
    report "me@example.com me@example.com+example-org" \
        "$(jq -r '"\(.email) \(.login)"' "$V2/me@example.com+example-org.json")" \
        "case 14 [same email]: the seat's entry records both the email and its login name"
    out=$(sess "$W14b" SESSION_ACCOUNTS_DIR="$V2" -- account 2>&1)
    report 2 "$(printf '%s\n' "$out" | grep -c 'me@example.com' || true)" \
        "case 14 [same email]: list shows both logins"
    report "me@example.com+example-org" "$(printf '%s\n' "$out" | awk '$1 == "live" { print $3 }')" \
        "case 14 [same email]: ... marking the seat as live, in the first column"
    # A swap writes the credential before the identity, so a save landing
    # between the two reads one login's identity beside the other's credential.
    # The credential's subscription type names its plan; one that contradicts
    # the identity's organisation type is not vaulted under that identity.
    W14m=$(world); V3="$W14m/vault"
    mklogin "$W14m" me@example.com
    jq '.oauthAccount.organizationType = "claude_max"' "$W14m/cfg/.claude.json" > "$W14m/cfg/.cj" && mv "$W14m/cfg/.cj" "$W14m/cfg/.claude.json"
    printf '{"claudeAiOauth":{"accessToken":"tok-team","subscriptionType":"team"}}\n' > "$W14m/cfg/.credentials.json"
    out=$(sess "$W14m" SESSION_ACCOUNTS_DIR="$V3" -- account save 2>&1); rc=$?
    report 1 "$rc" "case 14 [mid-swap]: a team credential beside a Max identity is not saved"
    report no "$([ -e "$V3/me@example.com.json" ] && echo yes || echo no)" \
        "case 14 [mid-swap]: ... leaving the Max plan's name unwritten"
    printf '{"claudeAiOauth":{"accessToken":"tok-max","subscriptionType":"max"}}\n' > "$W14m/cfg/.credentials.json"
    out=$(sess "$W14m" SESSION_ACCOUNTS_DIR="$V3" -- account save 2>&1); rc=$?
    report "0 tok-max" "$rc $(jq -r '.claudeAiOauth.accessToken' "$V3/me@example.com.json")" \
        "case 14 [mid-swap]: ... while a Max credential beside it is"

    # The same clash left by a session that wrote the seat's organisation back
    # over the plan's identity: the plan's renewed credential is saved under the
    # plan's vaulted name and identity, and the list marks the plan live.
    W14c=$(world); V4="$W14c/vault"; mkdir -p "$V4"
    printf '{"email":"me@example.com","login":"me@example.com","oauthAccount":{"emailAddress":"me@example.com","organizationType":"claude_max","organizationName":"me@example.com'"'"'s Organization"},"claudeAiOauth":{"accessToken":"tok-max-old","subscriptionType":"max","expiresAt":1000,"refreshTokenExpiresAt":4000000000000},"saved_at":1}\n' > "$V4/me@example.com.json"
    printf '{"email":"me@example.com","login":"me@example.com+example-org","oauthAccount":{"emailAddress":"me@example.com","organizationType":"claude_team","organizationName":"Example Org"},"claudeAiOauth":{"accessToken":"tok-team","subscriptionType":"team","expiresAt":1000,"refreshTokenExpiresAt":3000000000000},"saved_at":1}\n' > "$V4/me@example.com+example-org.json"
    printf '{"oauthAccount":{"emailAddress":"me@example.com","organizationType":"claude_team","organizationName":"Example Org"}}\n' > "$W14c/cfg/.claude.json"
    # The plan's credential renewed: a new token, the same sign-in's end.
    printf '{"claudeAiOauth":{"accessToken":"tok-max-new","subscriptionType":"max","expiresAt":2000,"refreshTokenExpiresAt":4000000001000}}\n' > "$W14c/cfg/.credentials.json"
    out=$(sess "$W14c" SESSION_ACCOUNTS_DIR="$V4" -- account save 2>&1); rc=$?
    report "0 tok-max-new claude_max" \
        "$rc $(jq -r '.claudeAiOauth.accessToken' "$V4/me@example.com.json") $(jq -r '.oauthAccount.organizationType' "$V4/me@example.com.json")" \
        "case 14 [org clash]: a Max credential beside the seat's identity is saved under the plan, with the plan's identity"
    report "tok-team" "$(jq -r '.claudeAiOauth.accessToken' "$V4/me@example.com+example-org.json")" \
        "case 14 [org clash]: ... leaving the seat's entry untouched"
    out=$(sess "$W14c" SESSION_ACCOUNTS_DIR="$V4" -- account 2>&1)
    report "me@example.com" "$(printf '%s\n' "$out" | awk '$1 == "live" { print $3 }')" \
        "case 14 [org clash]: ... and the list marks the plan live"
    # A swap from the seat to another account's Max login, caught between its
    # two writes: that credential is never saved into this email's Max entry.
    printf '{"email":"b@example.com","login":"b@example.com","oauthAccount":{"emailAddress":"b@example.com","organizationType":"claude_max"},"claudeAiOauth":{"accessToken":"tok-b","subscriptionType":"max","expiresAt":5000,"refreshTokenExpiresAt":4100000000000},"saved_at":1}\n' > "$V4/b@example.com.json"
    cp "$V4/me@example.com.json" "$TMP/w14c-max-before.json"
    jq '{claudeAiOauth}' "$V4/b@example.com.json" > "$W14c/cfg/.credentials.json"
    out=$(sess "$W14c" SESSION_ACCOUNTS_DIR="$V4" -- account save 2>&1); rc=$?
    report 1 "$rc" "case 14 [org clash]: another account's credential beside the seat's identity is not saved"
    report same "$(cmp -s "$TMP/w14c-max-before.json" "$V4/me@example.com.json" && echo same || echo changed)" \
        "case 14 [org clash]: ... leaving this email's Max entry byte-identical"

    # A swap records the login it installed and that sign-in's end, so a
    # session that writes the outgoing identity back afterwards does not rename
    # the live login: the list, the switcher and the autosave all keep it.
    W14x=$(world); VX="$W14x/vault"; mkdir -p "$VX"
    printf '{"email":"a@example.com","login":"a@example.com","oauthAccount":{"emailAddress":"a@example.com","organizationType":"claude_max"},"claudeAiOauth":{"accessToken":"tok-a","subscriptionType":"max","expiresAt":4000000000000,"refreshTokenExpiresAt":4200000000000},"saved_at":1}\n' > "$VX/a@example.com.json"
    printf '{"email":"b@example.com","login":"b@example.com","oauthAccount":{"emailAddress":"b@example.com","organizationType":"claude_max"},"claudeAiOauth":{"accessToken":"tok-b","subscriptionType":"max","expiresAt":4000000000000,"refreshTokenExpiresAt":4100000000000},"saved_at":1}\n' > "$VX/b@example.com.json"
    jq '{oauthAccount}' "$VX/a@example.com.json" > "$W14x/cfg/.claude.json"
    jq '{claudeAiOauth}' "$VX/a@example.com.json" > "$W14x/cfg/.credentials.json"
    out=$(sess "$W14x" SESSION_ACCOUNTS_DIR="$VX" PATH="$(minipath curl)" -- account use b@example.com 2>&1); rc=$?
    report "0 $(printf 'login=b@example.com\nend=4100000000000\nplan=max')" "$rc $(cat "$W14x/cfg/.session-login-installed" 2>&1)" \
        "case 14 [swap record]: a swap records the login it installed, its sign-in's end and its plan"
    jq '{oauthAccount}' "$VX/a@example.com.json" > "$W14x/cfg/.claude.json"   # a session writes a's identity back
    out=$(sess "$W14x" SESSION_ACCOUNTS_DIR="$VX" PATH="$(minipath curl)" -- account 2>&1)
    report "b@example.com" "$(printf '%s\n' "$out" | awk '$1 == "live" { print $3 }')" \
        "case 14 [swap record]: ... so the outgoing identity written back after it does not rename the live login"
    cp "$VX/a@example.com.json" "$TMP/w14x-a-before.json"
    jq '.claudeAiOauth.accessToken = "tok-b-renewed"' "$W14x/cfg/.credentials.json" > "$W14x/cfg/.c.tmp" && mv "$W14x/cfg/.c.tmp" "$W14x/cfg/.credentials.json"
    out=$(sess "$W14x" SESSION_ACCOUNTS_DIR="$VX" -- account save 2>&1); rc=$?
    report "0 tok-b-renewed same" \
        "$rc $(jq -r '.claudeAiOauth.accessToken' "$VX/b@example.com.json") $(cmp -s "$TMP/w14x-a-before.json" "$VX/a@example.com.json" && echo same || echo changed)" \
        "case 14 [swap record]: ... and a renewal is saved under it, never under the identity's login"
    # A swap that fails leaves the record it found: here Claude Code's storage
    # lock stays held, so a's credential never lands and b is still the login.
    mkdir "$W14x/cfg/.storage-write.lock"
    out=$( (sess "$W14x" SESSION_ACCOUNTS_DIR="$VX" SESSION_LOCK_WAIT=1 PATH="$(minipath curl)" -- account use a@example.com >/dev/null) 2>&1 ); rc=$?
    report "1 $(printf 'login=b@example.com\nend=4100000000000\nplan=max')" "$rc $(cat "$W14x/cfg/.session-login-installed" 2>&1)" \
        "case 14 [swap record]: a swap that fails on a held lock leaves the record it found"
    rmdir "$W14x/cfg/.storage-write.lock"

    # ── a sign-in no swap recorded is named by the account its token belongs to
    # A /login lands a credential no record names, and a running session can
    # write the previous login's identity back before the autosave runs. The
    # save asks the profile endpoint whose token it is, files the credential
    # under that login and records it like a swap, so the endpoint is asked once
    # per sign-in. The body is the live response's shape with invented values.
    pbody() {  # STUB TOKEN EMAIL ORG_TYPE ORG_NAME [SEAT_TIER_JSON]
        printf '{"account":{"uuid":"acct-%s","full_name":"Test User","display_name":"Test","email":"%s","has_claude_max":true,"created_at":"2023-07-17T15:43:29.687326Z"},"organization":{"uuid":"org-%s","name":"%s","organization_type":"%s","billing_type":"stripe_subscription","rate_limit_tier":"default_claude_max_20x","seat_tier":%s,"has_extra_usage_enabled":false,"subscription_status":"active","subscription_created_at":"2024-06-25T14:24:38.082084Z","cc_onboarding_flags":{},"claude_code_trial_ends_at":null,"claude_code_trial_duration_days":null,"payment_auth_hosted_invoice_url":null,"claude_ai_completion_feedback_enabled":true,"claude_ai_safety_feedback_enabled":true},"application":{"uuid":"app-uuid","name":"Claude Code","slug":"claude-code"}}\n' \
            "$2" "$3" "$2" "$5" "$4" "${6:-null}" > "$1/profile.$2"
    }
    pworld() {  # TOKEN SUBSCRIPTION EXPIRES_MS -> a world: a's entry vaulted, a's identity live, a fresh sign-in installed
        local w; w=$(world); mkdir -p "$w/vault"
        printf '{"email":"a@example.com","login":"a@example.com","oauthAccount":{"emailAddress":"a@example.com","organizationType":"claude_max"},"claudeAiOauth":{"accessToken":"tok-a","subscriptionType":"max","expiresAt":4000000000000,"refreshTokenExpiresAt":4200000000000},"saved_at":1}\n' > "$w/vault/a@example.com.json"
        jq '{oauthAccount}' "$w/vault/a@example.com.json" > "$w/cfg/.claude.json"
        printf '{"claudeAiOauth":{"accessToken":"%s","subscriptionType":"%s","expiresAt":%s,"refreshTokenExpiresAt":4300000000000}}\n' "$1" "$2" "$3" > "$w/cfg/.credentials.json"
        cp "$w/vault/a@example.com.json" "$w/a-before.json"
        printf '%s\n' "$w"
    }
    CPF=$(curlstub)
    W14p=$(pworld tok-n max 4000000000000)
    pbody "$CPF" tok-n n@example.com claude_max "N Org"
    out=$(sess "$W14p" SESSION_ACCOUNTS_DIR="$W14p/vault" PATH="$CPF:$PATH" -- account save 2>&1); rc=$?
    report "0 tok-n n@example.com" \
        "$rc $(jq -r '.claudeAiOauth.accessToken' "$W14p/vault/n@example.com.json" 2>&1) $(jq -r '.oauthAccount.emailAddress' "$W14p/vault/n@example.com.json" 2>&1)" \
        "case 14 [profile]: a fresh sign-in beside a stale identity is saved under the account its token belongs to"
    report same "$(cmp -s "$W14p/a-before.json" "$W14p/vault/a@example.com.json" && echo same || echo changed)" \
        "case 14 [profile]: ... leaving the stale identity's login untouched"
    report "yes $(printf 'login=n@example.com\nend=4300000000000\nplan=max')" \
        "$([ -e "$CPF/profiled.tok-n" ] && echo yes || echo no) $(cat "$W14p/cfg/.session-login-installed" 2>&1)" \
        "case 14 [profile]: ... having asked the profile endpoint, and recorded like a swap"
    out=$(sess "$W14p" SESSION_ACCOUNTS_DIR="$W14p/vault" PATH="$(minipath curl)" -- account 2>&1)
    report "n@example.com" "$(printf '%s\n' "$out" | awk '$1 == "live" { print $3 }')" \
        "case 14 [profile]: ... so the list marks that login live"
    jq '.claudeAiOauth.accessToken = "tok-n2"' "$W14p/cfg/.credentials.json" > "$W14p/cfg/.c.tmp" && mv "$W14p/cfg/.c.tmp" "$W14p/cfg/.credentials.json"
    out=$(sess "$W14p" SESSION_ACCOUNTS_DIR="$W14p/vault" PATH="$CPF:$PATH" -- account save 2>&1); rc=$?
    report "0 tok-n2 no" \
        "$rc $(jq -r '.claudeAiOauth.accessToken' "$W14p/vault/n@example.com.json") $([ -e "$CPF/profiled.tok-n2" ] && echo yes || echo no)" \
        "case 14 [profile]: a renewal within that sign-in is saved under the record, without asking again"

    W14s=$(pworld tok-s team 4000000000000)
    pbody "$CPF" tok-s s@example.com claude_team "Example Org" '"team_standard"'
    out=$(sess "$W14s" SESSION_ACCOUNTS_DIR="$W14s/vault" PATH="$CPF:$PATH" -- account save 2>&1); rc=$?
    report "0 tok-s claude_team" \
        "$rc $(jq -r '.claudeAiOauth.accessToken' "$W14s/vault/s@example.com+example-org.json" 2>&1) $(jq -r '.oauthAccount.organizationType' "$W14s/vault/s@example.com+example-org.json" 2>&1)" \
        "case 14 [profile]: a Team seat's profile names the seat, <email>+<org slug>"

    # When the endpoint cannot be asked, the identity stands, as before, so an
    # outage never blocks a save; nothing is recorded, and the next sign-in or
    # renewal asks again.
    W14f=$(pworld tok-f max 4000000000000)
    printf '500' > "$CPF/pstatus.tok-f"
    out=$(sess "$W14f" SESSION_ACCOUNTS_DIR="$W14f/vault" PATH="$CPF:$PATH" -- account save 2>&1); rc=$?
    report "0 tok-f absent" \
        "$rc $(jq -r '.claudeAiOauth.accessToken' "$W14f/vault/a@example.com.json") $([ -e "$W14f/cfg/.session-login-installed" ] && echo present || echo absent)" \
        "case 14 [profile]: an endpoint that fails leaves the identity's name, as before, and records nothing"
    W14l=$(pworld tok-l max 1000)
    pbody "$CPF" tok-l l@example.com claude_max "L Org"
    out=$(sess "$W14l" SESSION_ACCOUNTS_DIR="$W14l/vault" PATH="$CPF:$PATH" -- account save 2>&1); rc=$?
    report "no" "$([ -e "$CPF/profiled.tok-l" ] && echo yes || echo no)" \
        "case 14 [profile]: a lapsed token is never sent to the profile endpoint"
    printf '{"claudeAiOauth":{"accessToken":"","subscriptionType":"max","expiresAt":4000000000000,"refreshTokenExpiresAt":4300000000000}}\n' > "$W14l/cfg/.credentials.json"
    rm -f "$CPF"/profiled.*
    out=$(sess "$W14l" SESSION_ACCOUNTS_DIR="$W14l/vault" PATH="$CPF:$PATH" -- account save 2>&1); rc=$?
    report "1 none" "$rc $(cd "$CPF" && ls profiled.* 2>/dev/null | tr '\n' ' ' | sed 's/ $//' | grep . || echo none)" \
        "case 14 [profile]: ... nor is a blank one, even with an expiry still ahead"

    # A record is the sign-in it names, not any sign-in near it: a /login made
    # 40 s after the one recorded, or a Team seat picked 5 s after its own
    # email's Max plan, is asked about and recorded afresh.
    W14t=$(pworld tok-t max 4000000000000)
    jq -c '.oauthAccount.emailAddress = "t@example.com"' "$W14t/cfg/.claude.json" > "$W14t/cfg/.j" && mv "$W14t/cfg/.j" "$W14t/cfg/.claude.json"
    printf 'login=a@example.com\nend=4299999960000\nplan=max\n' > "$W14t/cfg/.session-login-installed"
    pbody "$CPF" tok-t t@example.com claude_max "T Org"
    out=$(sess "$W14t" SESSION_ACCOUNTS_DIR="$W14t/vault" PATH="$CPF:$PATH" -- account save 2>&1); rc=$?
    report "0 tok-t same" \
        "$rc $(jq -r '.claudeAiOauth.accessToken' "$W14t/vault/t@example.com.json" 2>&1) $(cmp -s "$W14t/a-before.json" "$W14t/vault/a@example.com.json" && echo same || echo changed)" \
        "case 14 [profile]: a sign-in 40 s after the recorded one is its own, saved under its own login"
    W14m=$(pworld tok-m team 4000000000000)
    printf 'login=a@example.com\nend=4299999995000\nplan=max\n' > "$W14m/cfg/.session-login-installed"
    pbody "$CPF" tok-m a@example.com claude_team "Example Org" '"team_standard"'
    out=$(sess "$W14m" SESSION_ACCOUNTS_DIR="$W14m/vault" PATH="$CPF:$PATH" -- account save 2>&1); rc=$?
    report "0 tok-m same" \
        "$rc $(jq -r '.claudeAiOauth.accessToken' "$W14m/vault/a@example.com+example-org.json" 2>&1) $(cmp -s "$W14m/a-before.json" "$W14m/vault/a@example.com.json" && echo same || echo changed)" \
        "case 14 [profile]: a seat signed in 5 s after its email's Max plan is not taken for the plan's sign-in"

    # The answer is about the credential that was sent. One replaced while the
    # endpoint was asked (a swap, a /login) is not saved under it, and nothing is
    # recorded; the next save judges the new credential.
    W14c2=$(pworld tok-c max 4000000000000)
    pbody "$CPF" tok-c c@example.com claude_max "C Org"
    printf '#!/bin/sh\nprintf %s > "%s"\n' "'{\"claudeAiOauth\":{\"accessToken\":\"tok-z\",\"subscriptionType\":\"max\",\"expiresAt\":4000000000000,\"refreshTokenExpiresAt\":4400000000000}}'" "$W14c2/cfg/.credentials.json" > "$CPF/during.tok-c"
    chmod +x "$CPF/during.tok-c"
    out=$(sess "$W14c2" SESSION_ACCOUNTS_DIR="$W14c2/vault" PATH="$CPF:$PATH" -- account save 2>&1); rc=$?
    report "1 absent absent same" \
        "$rc $([ -e "$W14c2/vault/c@example.com.json" ] && echo present || echo absent) $([ -e "$W14c2/cfg/.session-login-installed" ] && echo present || echo absent) $(cmp -s "$W14c2/a-before.json" "$W14c2/vault/a@example.com.json" && echo same || echo changed)" \
        "case 14 [profile]: a credential replaced while the endpoint was asked is not saved under its answer"
    W14c3=$(pworld tok-c3 max 4000000000000)
    printf '401' > "$CPF/pstatus.tok-c3"
    printf '#!/bin/sh\nprintf %s > "%s"\n' "'{\"claudeAiOauth\":{\"accessToken\":\"tok-z\",\"subscriptionType\":\"max\",\"expiresAt\":4000000000000,\"refreshTokenExpiresAt\":4400000000000}}'" "$W14c3/cfg/.credentials.json" > "$CPF/during.tok-c3"
    chmod +x "$CPF/during.tok-c3"
    out=$(sess "$W14c3" SESSION_ACCOUNTS_DIR="$W14c3/vault" PATH="$CPF:$PATH" -- account save 2>&1); rc=$?
    report "1 same" "$rc $(cmp -s "$W14c3/a-before.json" "$W14c3/vault/a@example.com.json" && echo same || echo changed)" \
        "case 14 [profile]: ... and neither is one replaced while the endpoint failed, under the identity read before it"

    out=$( (sess "$W14b" SESSION_ACCOUNTS_DIR="$V2" -- account use me@example >/dev/null) 2>&1 ); rc=$?
    report 1 "$rc" "case 14 [same email]: a substring both names contain is ambiguous"
    report yes "$(printf '%s' "$out" | grepq 'matches 2 logins' && echo yes || echo no)" \
        "case 14 [same email]: ... and says so"
    out=$(sess "$W14b" SESSION_ACCOUNTS_DIR="$V2" -- account use me@example.com 2>&1); rc=$?
    report 0 "$rc" "case 14 [same email]: the whole name selects the plan although it is a prefix of the seat's name"
    report "tok-max" "$(jq -r '.claudeAiOauth.accessToken' "$W14b/cfg/.credentials.json")" \
        "case 14 [same email]: ... swapping in the plan's credentials"
    report "" "$(jq -r '.oauthAccount.organizationType // empty' "$W14b/cfg/.claude.json")" \
        "case 14 [same email]: ... and the plan's identity"
    out=$(sess "$W14b" SESSION_ACCOUNTS_DIR="$V2" -- account use +EXAMPLE 2>&1); rc=$?
    report 0 "$rc" "case 14 [same email]: a substring only the seat's name has selects the seat, case-insensitively"
    report "tok-team" "$(jq -r '.claudeAiOauth.accessToken' "$W14b/cfg/.credentials.json")" \
        "case 14 [same email]: ... swapping in the seat's credentials"
    report "Example Org" "$(jq -r '.oauthAccount.organizationName' "$W14b/cfg/.claude.json")" \
        "case 14 [same email]: ... and its organisation"
    # The cache is keyed the same way, so the two logins' windows never mix.
    NOWI=$(date +%s)
    mkcache "$W14b" me@example.com+example-org 7 8 $(( NOWI + 600 )) $(( NOWI + 6000 ))
    mkcache "$W14b" me@example.com 99 98 $(( NOWI + 600 )) $(( NOWI + 6000 ))
    out=$(sess "$W14b" SESSION_ACCOUNTS_DIR="$V2" -- --json)
    report "me@example.com+example-org 7" \
        "$(printf '%s' "$out" | jq -r '"\(.account) \(.rate_limits.five_hour.used_percentage)"')" \
        "case 14 [same email]: the live seat reads its own cache, not the plan's"
    out=$(sess "$W14b" SESSION_ACCOUNTS_DIR="$V2" -- account 2>&1)
    report "99% 7%" "$(acol me@example.com 3) $(acol me@example.com+example-org 3)" \
        "case 14 [same email]: ... and the list shows each login its own headroom"

    # Rows are numbered in name order, and a number is the shortest way to name
    # a login whose every substring is shared (the plan beside its own seat).
    report "1 me@example.com" "$(nolive | awk '$1=="1"{print $1, $2}')" \
        "case 14 [numbers]: the list is numbered in name order, the plan first"
    report "2 me@example.com+example-org" "$(nolive | awk '$1=="2"{print $1, $2}')" \
        "case 14 [numbers]: ... the seat second"
    out=$(sess "$W14b" SESSION_ACCOUNTS_DIR="$V2" -- account use 1 2>&1); rc=$?
    report 0 "$rc" "case 14 [numbers]: use 1 exits 0"
    report "tok-max" "$(jq -r '.claudeAiOauth.accessToken' "$W14b/cfg/.credentials.json")" \
        "case 14 [numbers]: ... selecting the plan by its row number"
    out=$( (sess "$W14b" SESSION_ACCOUNTS_DIR="$V2" -- account use 3 >/dev/null) 2>&1 ); rc=$?
    report 1 "$rc" "case 14 [numbers]: a number past the end exits 1"
    report yes "$(printf '%s' "$out" | grepq 'no login numbered 3' && echo yes || echo no)" \
        "case 14 [numbers]: ... and says so"
    out=$( (sess "$W14b" SESSION_ACCOUNTS_DIR="$V2" -- account use 0 >/dev/null) 2>&1 ); rc=$?
    report 1 "$rc" "case 14 [numbers]: 0 is not a row"
fi
}

sec_case14_fable() {
echo "--- case 14 [fable]: the Fable weekly cap, from the usage endpoint ---"

if ! have jq || ! have perl; then
    skip "case 14 [fable]" "needs jq and perl"
else
    # The statusline payload never carries Fable's cap, so `list` fetches it with
    # each vaulted login's own token, through the stub above.
    W14f=$(world); VF="$W14f/vault"; mkdir -p "$VF"
    FB=$(curlstub)
    NOWI=$(date +%s)
    vent() {  # LOGIN TOKEN EXPIRES_AT — a vault entry in the shape `account save` writes
        printf '{"email":"%s","login":"%s","oauthAccount":{"emailAddress":"%s"},"claudeAiOauth":{"accessToken":"%s","expiresAt":%s000}}\n' \
            "$1" "$1" "$1" "$2" "$3" > "$VF/$1.json"
    }
    fcache() {  # LOGIN PCT RESETS_AT AGE_S — a Fable cache, backdated by AGE_S
        printf '{"fable":{"used_percentage":%s,"resets_at":%s}}\n' "$2" "$3" > "$W14f/data/fable.$1.json"
        perl -e 'utime $ARGV[0], $ARGV[0], $ARGV[1]' $(( NOWI - $4 )) "$W14f/data/fable.$1.json"
    }
    vent f@example.com tok-f $(( NOWI + 3600 ))   # live, token good, the endpoint answers
    vent n@example.com tok-n $(( NOWI + 3600 ))   # token good, the endpoint refuses in-band
    vent x@example.com tok-x $(( NOWI - 60 ))     # token lapsed, a 2h-old fetch
    vent p@example.com tok-p $(( NOWI - 60 ))     # token lapsed, its fetch past the reset
    vent z@example.com tok-z $(( NOWI - 60 ))     # token lapsed, never fetched
    vent m@example.com tok-m $(( NOWI + 3600 ))   # token good, the response has no Fable row
    vent q@example.com tok-q $(( NOWI + 3600 ))   # token good, the Fable row has no percent
    mklogin "$W14f" f@example.com
    jq -c '{claudeAiOauth}' "$VF/f@example.com.json" > "$W14f/cfg/.credentials.json"
    # The live response's shape, trimmed: a weekly_all row beside the Fable one,
    # with the fractional seconds and +00:00 offset the server sends.
    printf '{"limits":[{"kind":"weekly_all","group":"weekly","percent":50,"resets_at":"2099-01-01T00:00:00.5+00:00","scope":null},{"kind":"weekly_scoped","group":"weekly","percent":83,"resets_at":"2099-01-01T00:00:00.123456+00:00","scope":{"model":{"id":null,"display_name":"Fable"},"surface":null}}]}\n' \
        > "$FB/body.tok-f"
    printf '{"error":{"type":"rate_limit_error"}}\n' > "$FB/body.tok-n"
    printf '{"limits":[{"kind":"weekly_all","group":"weekly","percent":50,"resets_at":"2099-01-01T00:00:00.5+00:00","scope":null}]}\n' \
        > "$FB/body.tok-m"
    printf '{"limits":[{"kind":"weekly_scoped","group":"weekly","percent":null,"resets_at":null,"scope":{"model":{"id":null,"display_name":"Fable"},"surface":null}}]}\n' \
        > "$FB/body.tok-q"
    fcache n@example.com 61 $(( NOWI + 3 * 86400 )) 0
    cp "$W14f/data/fable.n@example.com.json" "$TMP/fable-n.before"
    fcache m@example.com 55 $(( NOWI + 3 * 86400 )) 0
    cp "$W14f/data/fable.m@example.com.json" "$TMP/fable-m.before"
    fcache q@example.com 66 $(( NOWI + 3 * 86400 )) 0
    cp "$W14f/data/fable.q@example.com.json" "$TMP/fable-q.before"
    fcache x@example.com 40 $(( NOWI + 3 * 86400 )) 7200
    mkcache "$W14f" x@example.com 10 20 $(( NOWI + 600 )) $(( NOWI + 3 * 86400 ))
    fcache p@example.com 100 $(( NOWI - 3600 )) 90000
    mkcache "$W14f" f@example.com 10 20 $(( NOWI + 600 )) $(( NOWI + 3 * 86400 ))
    touch -t 202001010000 "$W14f/data/last-status.f@example.com.json"   # frozen long before the fetch

    out=$(sess "$W14f" PATH="$FB:$PATH" SESSION_ACCOUNTS_DIR="$VF" -- account 2>&1); rc=$?
    report 0 "$rc" "case 14 [fable]: account list exits 0"
    report "LOGIN 5H RESET WEEK RESET FABLE AGE" "$(printf '%s\n' "$out" | awk '$1 == "#" { print $2, $3, $4, $5, $6, $7, $8 }')" \
        "case 14 [fable]: the list is a table with a FABLE column and no Fable countdown (it resets with WEEK)"
    report "83% now" "$(acol f@example.com 7) $(acol f@example.com 8)" \
        "case 14 [fable]: a login with a live token lists the endpoint's Fable figure"
    # The probe reads the general windows too, and they are what the list shows
    # once they are newer than the statusline's cache: a login that is not live
    # has a cache frozen at the switch, and a capped login would otherwise list
    # with the headroom it had then.
    report "n/a 50%" "$(acol f@example.com 3) $(acol f@example.com 5)" \
        "case 14 [fable]: ... and the endpoint's weekly figure over a statusline cache frozen before it, n/a for the five-hour window it did not carry"
    report '{"rate_limits":{"seven_day":{"used_percentage":50,"resets_at":4070908800}}}' \
        "$(cat "$W14f/data/usage.f@example.com.json" 2>&1)" \
        "case 14 [fable]: ... caching the general windows it read beside the Fable file"
    report '{"fable":{"used_percentage":83,"resets_at":4070908800}}' "$(cat "$W14f/data/fable.f@example.com.json" 2>&1)" \
        "case 14 [fable]: ... caching that row alone, its ISO reset as epoch seconds"
    report yes "$([ -s "$FB/argv" ] && echo yes || echo no)" "case 14 [fable]: curl was called"
    report 0 "$(grep -c 'tok-' "$FB/argv" || true)" \
        "case 14 [fable]: ... with the token on stdin, never in its argv"
    report no "$([ -e "$FB/asked.tok-x" ] || [ -e "$FB/asked.tok-p" ] || [ -e "$FB/asked.tok-z" ] && echo yes || echo no)" \
        "case 14 [fable]: a lapsed token is not sent at all (and so never refreshed)"
    report yes "$([ -e "$FB/asked.tok-n" ] && echo yes || echo no)" \
        "case 14 [fable]: a login whose token is good is fetched even when it already has a figure"
    report yes "$(cmp -s "$TMP/fable-n.before" "$W14f/data/fable.n@example.com.json" && echo yes || echo no)" \
        "case 14 [fable]: ... and an in-band refusal leaves that figure byte-identical"
    report "61% now" "$(acol n@example.com 7) $(acol n@example.com 8)" \
        "case 14 [fable]: ... and the list shows it"
    # A well-formed answer with no usable Fable row is not evidence the figure
    # went away: the endpoint is undocumented, so it keeps the last reading too.
    report yes "$([ -e "$FB/asked.tok-m" ] && cmp -s "$TMP/fable-m.before" "$W14f/data/fable.m@example.com.json" && echo yes || echo no)" \
        "case 14 [fable]: a response whose limits[] has no Fable row keeps the previous figure"
    report yes "$([ -e "$FB/asked.tok-q" ] && cmp -s "$TMP/fable-q.before" "$W14f/data/fable.q@example.com.json" && echo yes || echo no)" \
        "case 14 [fable]: ... and so does a Fable row with no percent"
    # AGE is the row's OLDEST figure: here a fresh statusline cache beside a
    # Fable fetch from two hours ago, so the row reads 2h, not now.
    report "10% 20% 40% 2h" "$(acol x@example.com 3) $(acol x@example.com 5) $(acol x@example.com 7) $(acol x@example.com 8)" \
        "case 14 [fable]: a lapsed token lists the last fetch, and AGE is the older of the row's two sources"
    report "~0% 1d" "$(acol p@example.com 7) $(acol p@example.com 8)" \
        "case 14 [fable]: ... and a fetch past its reset zeroes, like the weekly"
    report "n/a -" "$(acol z@example.com 7) $(acol z@example.com 8)" \
        "case 14 [fable]: a login never fetched lists n/a, and no age when there is no figure at all"
    report "" "$(cd "$W14f/data" && ls | grep '\.tmp\.')" \
        "case 14 [fable]: no temp file is left behind"

    # `use` swaps first and fetches after, so a refused or hung fetch never
    # stands between a capped session and the login that frees it.
    rm -f "$FB"/asked.*
    out=$(sess "$W14f" PATH="$FB:$PATH" SESSION_ACCOUNTS_DIR="$VF" -- account use n@ 2>&1); rc=$?
    report 0 "$rc" "case 14 [fable]: use exits 0 although the incoming login's fetch is refused"
    report "tok-n" "$(jq -r '.claudeAiOauth.accessToken' "$W14f/cfg/.credentials.json")" \
        "case 14 [fable]: ... having swapped the credentials"
    report yes "$([ -e "$FB/asked.tok-f" ] && echo yes || echo no)" \
        "case 14 [fable]: ... and refetched the outgoing login, whose figure freezes at the switch"
    report "61%" "$(acol n@example.com 7)" \
        "case 14 [fable]: ... printing the incoming login's row in the list's columns"
    report "n@example.com" "$(printf '%s\n' "$out" | awk '$1 == "live" { print $3 }')" \
        "case 14 [fable]: ... labelled live"

    out=$(sess "$W14f" PATH="$(minipath curl)" SESSION_ACCOUNTS_DIR="$VF" -- account 2>&1); rc=$?
    report 0 "$rc" "case 14 [fable]: with no curl on PATH the list still exits 0"
    report "83%" "$(acol f@example.com 7)" \
        "case 14 [fable]: ... listing each login's cached figure"
fi
}

sec_case15() {
echo "--- case 15: peers, reboot and resume ---"

if ! have jq; then
    skip "case 15: peers/reboot/resume" "no jq"
else
    W15=$(world)
    # A registry record for a pid that is genuinely alive (this suite's own), so
    # the liveness test passes without racing a spawned process.
    printf '{"pid":%d,"sessionId":"%s","name":"work-2a","status":"idle","tmux":"%%3","messagingSocketPath":"","kind":"interactive","cwd":"%s","updatedAt":2}\n' \
        "$$" "$UUID" "$TMP" > "$W15/cfg/sessions/$$.json"
    out=$(sess "$W15" -- peers --json); rc=$?
    report 0 "$rc" "case 15: peers --json exits 0"
    report "$UUID" "$(printf '%s' "$out" | jq -r '.[0].session_id')" "case 15: peers reports the registered session id"
    report "work-2a" "$(printf '%s' "$out" | jq -r '.[0].name')" "case 15: ... and its cross-session address"
    report "false" "$(printf '%s' "$out" | jq -r '.[0].reachable')" \
        "case 15: ... with REACH false when the messaging socket is missing"
    report "" "$(printf '%s' "$out" | jq -r '.[0].branch')" \
        "case 15: ... and an empty branch when its cwd is not a git repo"
    if have git; then
        G15="$TMP/g15"
        git init -q -b worktree-demo "$G15"
        # Empty tmux and socket ahead of the cwd: the fields must not shift.
        printf '{"pid":%d,"sessionId":"%s","name":"work-2a","status":"idle","tmux":"","messagingSocketPath":"","kind":"interactive","cwd":"%s","updatedAt":2}\n' \
            "$$" "$UUID" "$G15" > "$W15/cfg/sessions/$$.json"
        out=$(sess "$W15" -- peers --json)
        report worktree-demo "$(printf '%s' "$out" | jq -r '.[0].branch')" \
            "case 15: ... the git branch checked out in its cwd"
        report "" "$(printf '%s' "$out" | jq -r '.[0].tmux')" \
            "case 15: ... empty fields before it do not shift it"
        report yes "$(sess "$W15" -- peers | grepq 'worktree-demo' && echo yes || echo no)" \
            "case 15: ... shown in the table too"
    else
        skip "case 15: peers branch" "no git"
    fi

    # A dead pid's leftover record is skipped, never deleted.
    printf '{"pid":2147480000,"sessionId":"%s","name":"ghost","status":"idle","tmux":"","messagingSocketPath":"","kind":"interactive","updatedAt":1}\n' \
        "$UUID2" > "$W15/cfg/sessions/2147480000.json"
    report 1 "$(sess "$W15" -- peers --json | jq -r 'length')" "case 15: a dead pid's record is skipped"
    report yes "$([ -e "$W15/cfg/sessions/2147480000.json" ] && echo yes || echo no)" \
        "case 15: ... and left on disk (the registry is Claude Code's)"

    # A window whose session was moved to the background keeps a live socket, but
    # ListAgents hides it: REACH names its job, live or retired, never "yes".
    SOCK15="$TMP/s15.sock"
    cp "$W15/cfg/sessions/$$.json" "$TMP/rec15.json"
    perl -MIO::Socket::UNIX -e 'IO::Socket::UNIX->new(Type => SOCK_STREAM(), Local => $ARGV[0], Listen => 1) or die' "$SOCK15"
    printf '{"pid":%d,"sessionId":"%s","name":"window","status":"idle","tmux":"","messagingSocketPath":"%s","kind":"interactive","parkedJobId":"abcd1234","updatedAt":2}\n' \
        "$$" "$UUID" "$SOCK15" > "$W15/cfg/sessions/$$.json"
    report "ended:abcd1234" "$(sess "$W15" -- peers --json | jq -r '.[] | select(.name=="window") | .reach')" \
        "case 15: a parked window whose job has retired reads ended:<job>"
    printf '{"pid":%d,"sessionId":"%s","name":"job","status":"idle","tmux":"","messagingSocketPath":"%s","kind":"bg","jobId":"abcd1234","updatedAt":2}\n' \
        "$PPID" "$UUID2" "$SOCK15" > "$W15/cfg/sessions/$PPID.json"
    out=$(sess "$W15" -- peers --json)
    report "job:abcd1234" "$(printf '%s' "$out" | jq -r '.[] | select(.name=="window") | .reach')" \
        "case 15: ... and job:<job> while that job is live"
    report "false" "$(printf '%s' "$out" | jq -r '.[] | select(.name=="window") | .reachable')" \
        "case 15: ... reachable false either way"
    report "yes" "$(printf '%s' "$out" | jq -r '.[] | select(.name=="job") | .reach')" \
        "case 15: ... while the job itself reads yes"
    rm -f "$W15/cfg/sessions/$PPID.json" "$SOCK15"
    mv "$TMP/rec15.json" "$W15/cfg/sessions/$$.json"

    NOTMUX=$(minipath tmux)
    # What needs tmux is opening the windows, so a real resume refuses; the dry
    # runs and -h touch no tmux and answer without it (see the S2 block).
    printf '%s\t%s\ttitle\n' "$UUID2" "$TMP" > "$W15/data/resume-queue.tsv"
    out=$( (sess "$W15" PATH="$NOTMUX" -- resume >/dev/null) 2>&1 ); rc=$?
    report 1 "$rc" "case 15: a real resume without tmux refuses"
    report yes "$(printf '%s' "$out" | grepq 'tmux' && echo yes || echo no)" \
        "case 15: ... naming tmux"
    rm -f "$W15/data/resume-queue.tsv"
    out=$( (sess "$W15" PATH="$NOTMUX" -- reboot -n >/dev/null) 2>&1 ); rc=$?
    report 0 "$rc" "case 15: reboot --dry-run works without tmux — it writes a snapshot and nothing else"
    # A headless run registers as an interactive session too; it is not one to reopen.
    printf '{"pid":%d,"sessionId":"%s","name":"run","status":"idle","tmux":"","messagingSocketPath":"","kind":"interactive","entrypoint":"sdk-cli","cwd":"%s","updatedAt":3}\n' \
        "$PPID" "$UUID2" "$TMP" > "$W15/cfg/sessions/$PPID.json"
    rm -f "$W15/data/resume-queue.tsv"
    (sess "$W15" PATH="$NOTMUX" -- reboot -n >/dev/null 2>&1)
    report "$UUID" "$(cut -f1 "$W15/data/resume-queue.tsv")" \
        "case 15: a headless run's registry record (kind interactive, entrypoint sdk-cli) is not in the reboot snapshot"
    printf '{"pid":%d,"sessionId":"%s","name":"cli","status":"idle","tmux":"","messagingSocketPath":"","kind":"interactive","entrypoint":"cli","cwd":"%s","updatedAt":3}\n' \
        "$PPID" "$UUID2" "$TMP" > "$W15/cfg/sessions/$PPID.json"
    (sess "$W15" PATH="$NOTMUX" -- reboot -n >/dev/null 2>&1)
    report "2" "$(cut -f1 "$W15/data/resume-queue.tsv" | grep -c .)" "case 15: ... while one with another entrypoint, or none, is"
    rm -f "$W15/cfg/sessions/$PPID.json"
    rm -f "$W15/data/resume-queue.tsv"
    # peers, by contrast, invokes no tmux at all — it reads the presence
    # registry and prints the pane id the registry recorded. A tmux guard here
    # would refuse a verb that works, so there is none and this pins that.
    out=$(sess "$W15" PATH="$NOTMUX" -- peers --json); rc=$?
    report 0 "$rc" "case 15: peers without tmux still works (it invokes no tmux)"
    report "$UUID" "$(printf '%s' "$out" | jq -r '.[0].session_id')" \
        "case 15: ... and still reports the registered session"

    # resume replays a queue through a recording tmux stub: one window per row.
    FT=$(mktemp -d "$TMP/ft.XXXXXX")
    cat > "$FT/tmux" <<FAKETMUX
#!/bin/sh
printf '%s\n' "\$*" >> "$FT/log"
case "\${1:-}" in
  list-clients) [ -s "$FT/clients" ] && cat "$FT/clients" ;;
esac
exit 0
FAKETMUX
    chmod +x "$FT/tmux"
    : > "$FT/log"
    D1=$(mktemp -d "$TMP/rd1.XXXXXX"); D2=$(mktemp -d "$TMP/rd2.XXXXXX")
    printf '%s\t%s\ttitle one\n%s\t%s\ttitle two\n' \
        "$UUID2" "$D1" 22222222-2222-2222-2222-222222222222 "$D2" > "$W15/data/resume-queue.tsv"
    out=$(sess "$W15" PATH="$FT:$PATH" -- resume -n); rc=$?
    report 0 "$rc" "case 15: resume --dry-run exits 0"
    report 2 "$(printf '%s' "$out" | grep -c 'would reopen' || true)" "case 15: ... listing both queued sessions"
    report yes "$([ -s "$W15/data/resume-queue.tsv" ] && echo yes || echo no)" \
        "case 15: ... and leaving the queue alone"
    : > "$FT/log"
    out=$(sess "$W15" PATH="$FT:$PATH" -- resume); rc=$?
    report 0 "$rc" "case 15: resume exits 0"
    report 2 "$(grep -c '^new-window' "$FT/log" || true)" "case 15: ... opening one tmux window per queued row"
    report absent "$([ -e "$W15/data/resume-queue.tsv" ] && echo present || echo absent)" \
        "case 15: ... and consuming the queue once every row reopened"
    out=$( (sess "$W15" PATH="$FT:$PATH" -- resume >/dev/null) 2>&1 ); rc=$?
    report 1 "$rc" "case 15: resume with nothing queued exits 1"
fi
}

sec_tmux_server_umask() {
echo "--- resume starts the tmux server under the caller's umask ---"

if ! have jq; then
    skip "tmux server umask" "no jq"
else
    # The server keeps the umask it is started under and every pane and session
    # in it inherits that, while the lib narrows the CLI's own to 077. The stub
    # is the only tmux this run may reach: the default socket holds this
    # machine's live sessions, and TMUX_TMPDIR points a stray real tmux at a
    # directory that does not exist. It logs the umask each call runs under; the
    # server exists once new-session ran, as a real one does. The queue is
    # removed then, so that the rewrite at the end of resume (one row's folder is
    # gone, so that row stays queued) creates the file afresh, under whatever
    # umask the CLI is running with by then.
    WU=$(world)
    FTU=$(mktemp -d "$TMP/ftu.XXXXXX")
    cat > "$FTU/tmux" <<FAKETMUXU
#!/bin/sh
printf '%s %s\n' "\$1" "\$(umask)" >> "$FTU/calls"
case "\${1:-}" in
  has-session) [ -e "$FTU/server" ]; exit ;;
  new-session) : > "$FTU/server"; rm -f "$WU/data/resume-queue.tsv" ;;
esac
exit 0
FAKETMUXU
    chmod +x "$FTU/tmux"
    DU=$(mktemp -d "$TMP/du.XXXXXX")
    report "$FTU/tmux" "$(PATH="$FTU:$PATH" command -v tmux)" "tmux umask: the stub is the tmux the run reaches"
    for um in 022 002; do
        rm -f "$FTU/server" "$FTU/calls"
        printf '%s\t%s\tone\n%s\t%s\tgone\n' \
            "$UUID2" "$DU" 22222222-2222-2222-2222-222222222222 "$TMP/no-such-dir" > "$WU/data/resume-queue.tsv"
        ( umask "$um"; sess "$WU" PATH="$FTU:$PATH" TMUX_TMPDIR="$FTU/no-such-dir/sock" -- resume ) > /dev/null 2>&1; rc=$?
        report 0 "$rc" "tmux umask [$um]: resume reopens the row that can be"
        report "0$um" "$(sed -n 's/^new-session //p' "$FTU/calls")" \
            "tmux umask [$um]: the server is started under the caller's umask"
        report 0077 "$(sed -n 's/^set-option //p' "$FTU/calls")" \
            "tmux umask [$um]: ... and the CLI's own umask is 077 again right after"
        report "------" "$(ls -l "$WU/data/resume-queue.tsv" | cut -c5-10)" \
            "tmux umask [$um]: ... so the queue it writes stays closed to group and others"
    done
fi
}

sec_case16() {
echo "--- case 16: --focus-mark ---"

if ! have jq; then
    skip "case 16: focus-mark" "no jq"
else
    W16=$(world)
    FT16=$(mktemp -d "$TMP/ft16.XXXXXX")
    cat > "$FT16/tmux" <<FAKETMUX16
#!/bin/sh
printf '%s\n' "\$*" >> "$FT16/log"
case "\${1:-}" in
  list-clients)
    # tmux answers the format it is given; so does this. flog_row asks for
    # session+pane, the switch handler for a focused client's name, the tick
    # for name+session+pane+activity.
    case "\$*" in
      *client_activity*) f="$FT16/clients_tick" ;;
      *client_session*)  f="$FT16/clients_pane" ;;
      *)                 f="$FT16/clients_name" ;;
    esac
    [ -s "\$f" ] && cat "\$f"
    ;;
esac
exit 0
FAKETMUX16
    chmod +x "$FT16/tmux"
    : > "$FT16/log"
    : > "$FT16/clients_name"; : > "$FT16/clients_tick"
    printf 'vsc-worktree\t%%14\n' > "$FT16/clients_pane"
    printf '%s\n' "$UUID" > "$W16/data/panes/14"

    sess "$W16" PATH="$FT16:$PATH" -- --focus-mark in pts/9 >/dev/null 2>&1
    rc=$?
    report 0 "$rc" "case 16 [in]: exits 0"
    report 1 "$(grep -c . "$W16/data/focus-log.tsv")" "case 16 [in]: appends one focus row"
    report "in	pts/9	vsc-worktree	%14	$UUID" \
        "$(awk -F'\t' 'NR==1{print $2 "\t" $3 "\t" $4 "\t" $5 "\t" $6}' "$W16/data/focus-log.tsv")" \
        "case 16 [in]: the row carries event, client, tmux session, pane and the pane map's session id"
    report yes "$(awk -F'\t' 'NR==1{print $1}' "$W16/data/focus-log.tsv" | grepq -E '^[0-9]{10}\.[0-9]{3}$' && echo yes || echo no)" \
        "case 16 [in]: stamped with millisecond precision"

    : > "$W16/data/focus-log.tsv"
    sess "$W16" PATH="$FT16:$PATH" -- --focus-mark out pts/9 >/dev/null 2>&1
    report "out" "$(awk -F'\t' 'NR==1{print $2}' "$W16/data/focus-log.tsv")" "case 16 [out]: appends an out flank"

    # `switch` logs an "in" only for a client that is actually focused on that
    # tmux session; the stub is the list-clients filter's answer.
    : > "$W16/data/focus-log.tsv"
    printf 'pts/11\n' > "$FT16/clients_name"
    printf 'vsc-main\t%%14\n' > "$FT16/clients_pane"
    sess "$W16" PATH="$FT16:$PATH" -- --focus-mark switch vsc-main >/dev/null 2>&1
    report "in	pts/11	vsc-main" \
        "$(awk -F'\t' 'NR==1{print $2 "\t" $3 "\t" $4}' "$W16/data/focus-log.tsv")" \
        "case 16 [switch]: a focused client's switch logs an in on that tmux session"
    : > "$W16/data/focus-log.tsv"
    : > "$FT16/clients_name"
    sess "$W16" PATH="$FT16:$PATH" -- --focus-mark switch vsc-main >/dev/null 2>&1
    report 0 "$(grep -c . "$W16/data/focus-log.tsv" || true)" \
        "case 16 [switch]: no focused client on that session logs nothing"

    # `tick` (cron, 1/min): one act row per client with input in the last 90 s,
    # stamped with the ACTUAL input time rather than tick time.
    : > "$W16/data/focus-log.tsv"
    NOWI=$(date +%s)
    RECENT=$(( NOWI - 10 )); STALE=$(( NOWI - 200 ))
    printf 'pts/9\tvsc-a\t%%14\t%s\npts/12\tvsc-b\t%%15\t%s\n' "$RECENT" "$STALE" > "$FT16/clients_tick"
    sess "$W16" PATH="$FT16:$PATH" -- --focus-mark tick >/dev/null 2>&1
    report 1 "$(grep -c . "$W16/data/focus-log.tsv" || true)" \
        "case 16 [tick]: only the client with recent input gets a row"
    report "$RECENT	act	pts/9" \
        "$(awk -F'\t' 'NR==1{print $1 "\t" $2 "\t" $3}' "$W16/data/focus-log.tsv")" \
        "case 16 [tick]: stamped with client_activity, not tick time"

    # Without tmux the hook is a silent no-op: it is wired into a tmux hook and
    # a cron line, and neither can show an error to anyone.
    : > "$W16/data/focus-log.tsv"
    NOTMUX16=$(minipath tmux)
    out=$( (sess "$W16" PATH="$NOTMUX16" -- --focus-mark in pts/9 >/dev/null) 2>&1 ); rc=$?
    report 0 "$rc" "case 16: without tmux, --focus-mark exits 0"
    report "" "$out" "case 16: ... silently"
    report 0 "$(grep -c . "$W16/data/focus-log.tsv" || true)" "case 16: ... and logs nothing"

    # The millisecond stamp must not come from `date +%s.%3N`: BSD date has no
    # %N, prints it literally, and every "$1+0" comparison in the reader then
    # reads the row as timestamp 0.
    BSDD=$(mktemp -d "$TMP/bsdd.XXXXXX")
    cat > "$BSDD/date" <<BSDDATE
#!/bin/sh
for a in "\$@"; do
  case "\$a" in
    *%N*) printf '%s.%%3N\n' "\$($(command -v date) +%s)"; exit 0 ;;
  esac
done
exec $(command -v date) "\$@"
BSDDATE
    chmod +x "$BSDD/date"
    : > "$W16/data/focus-log.tsv"
    printf 'vsc-worktree\t%%14\n' > "$FT16/clients_pane"
    sess "$W16" PATH="$BSDD:$FT16:$PATH" -- --focus-mark in pts/9 >/dev/null 2>&1
    report yes "$(awk -F'\t' 'NR==1{print $1}' "$W16/data/focus-log.tsv" | grepq -E '^[0-9]{10}\.[0-9]{3}$' && echo yes || echo no)" \
        "case 16: the millisecond stamp survives a date(1) without %N"

    # A background session (a /fork, a launched job) runs in a daemon process
    # with no TMUX_PANE, so its statusline never writes the pane map. The pane
    # you look at runs `claude attach <job id>`: focus on it resolves through the
    # registry to that session, and the map is written for the readers' fallback.
    BGSID=22222222-2222-2222-2222-222222222222
    printf '{"pid":%s,"sessionId":"%s","jobId":"22222222","kind":"bg"}\n' "$$" "$BGSID" > "$W16/cfg/sessions/bg.json"
    printf '#!/bin/sh\nsleep 30\n' > "$FT16/claude"; chmod +x "$FT16/claude"
    "$FT16/claude" attach 22222222 &
    ATT16=$!
    sleep 0.3
    printf 'vsc-44\t%%44\t%s\n' "$ATT16" > "$FT16/clients_pane"
    printf '%s\n' "$UUID" > "$W16/data/panes/44"   # stale: an earlier session's pane
    : > "$W16/data/focus-log.tsv"
    sess "$W16" PATH="$FT16:$PATH" -- --focus-mark in pts/18 >/dev/null 2>&1
    report "in	pts/18	vsc-44	%44	$BGSID" \
        "$(awk -F'\t' 'NR==1{print $2 "\t" $3 "\t" $4 "\t" $5 "\t" $6}' "$W16/data/focus-log.tsv")" \
        "case 16 [attach]: focus on a pane running claude attach is credited to that background session"
    report "$BGSID" "$(cat "$W16/data/panes/44")" \
        "case 16 [attach]: ... and the pane map now names it"
    : > "$W16/data/focus-log.tsv"
    printf 'pts/18\tvsc-44\t%%44\t%s\t%s\n' "$(date +%s)" "$ATT16" > "$FT16/clients_tick"
    sess "$W16" PATH="$FT16:$PATH" -- --focus-mark tick >/dev/null 2>&1
    report "act	$BGSID" "$(awk -F'\t' 'NR==1{print $2 "\t" $6}' "$W16/data/focus-log.tsv")" \
        "case 16 [attach]: a tick on that pane is credited the same way"
    kill "$ATT16" 2>/dev/null; wait "$ATT16" 2>/dev/null
fi
}

# ── A fixed day, so every reader case is deterministic ───────────────────────
# DAY0 is an exact multiple of 86400, and the harness pins TZ=UTC, so it is that
# day's local midnight. SESSION_NOW puts "now" at noon on it.
DAY0=1787788800
NOON=$(( DAY0 + 43200 ))

sec_case4() {
echo "--- case 4: the turn-start row does not wait for a cache ---"

if ! have jq; then
    skip "case 4: turn start" "no jq"
else
    W4=$(world); mklogin "$W4" me@example.com
    HOOKIN=$(printf '{"session_id":"%s","prompt_id":"p9"}' "$UUID")
    out=$(printf '%s' "$HOOKIN" | sess "$W4" -- --hook 2>/dev/null); rc=$?
    report 0  "$rc"  "case 4: --hook without a cache exits 0"
    report "" "$out" "case 4: ... and injects nothing"
    report 1 "$(grep -c . "$W4/data/turn-log.tsv" 2>/dev/null || echo 0)" \
        "case 4: ... but still logs the turn START (the cache is the statusline's, not the hook's)"
    report "s	p9" "$(awk -F'\t' 'NR==1{print $3 "\t" $4}' "$W4/data/turn-log.tsv" 2>/dev/null || true)" \
        "case 4: ... as an s row carrying the prompt id"

    sleep 1
    printf '%s' "$HOOKIN" | sess "$W4" -- --turn-end >/dev/null 2>&1
    sleep 1   # the day end is `now`, and the comparison against it is strict
    j=$(sess "$W4" -- time --json 2>/dev/null)
    report 1 "$(printf '%s' "$j" | jq -r '.turns')" "case 4: the paired turn is counted"
    report yes "$(printf '%s' "$j" | jq -r 'if .active_s > 0 then "yes" else "no" end')" \
        "case 4: ... with active time, so a cacheless machine still tracks turns"

    # On a terminal the hook must not block on a stdin that will never arrive.
    if script -qec true /dev/null >/dev/null 2>&1; then
        W4b=$(world); mklogin "$W4b" me@example.com
        cat > "$TMP/ttyhook.sh" <<TTYEOF
#!/bin/sh
env -i PATH="\$PATH" HOME="$FH" TZ=UTC CLAUDE_CONFIG_DIR="$W4b/cfg" \\
    SESSION_DATA_DIR="$W4b/data" CLAUDE_CODE_SESSION_ID="$UUID" \\
    bash "$BIN" --hook
echo "rc=\$?" > "$W4b/rc"
TTYEOF
        chmod +x "$TMP/ttyhook.sh"
        # The suite's sections run with stdin at /dev/null, which script hands on
        # to the terminal as end of input: the hook would return on that alone. A
        # fifo held open for reading and writing is a terminal nobody types on.
        mkfifo "$TMP/ttyin"
        timeout 10 script -qec "$TMP/ttyhook.sh" /dev/null <> "$TMP/ttyin" >/dev/null 2>&1
        trc=$?
        report yes "$([ "$trc" != 124 ] && echo yes || echo no)" "case 4: --hook on a terminal returns rather than blocking on stdin"
        report "rc=0" "$(cat "$W4b/rc" 2>/dev/null)" "case 4: ... exiting 0"
        report 0 "$(grep -c . "$W4b/data/turn-log.tsv" 2>/dev/null || echo 0)" \
            "case 4: ... and logging no turn (there is no prompt behind it)"
    else
        skip "case 4: --hook on a terminal" "no script(1) with -qec"
    fi
fi
}

sec_case5() {
echo "--- case 5: the hook logs the turn, ends what a prompt ends, and promotes the title ---"

if ! have jq; then
    skip "case 5: hook" "no jq"
else
    W5=$(world); mklogin "$W5" me@example.com
    HOOKIN5=$(printf '{"session_id":"%s","prompt_id":"p1","transcript_path":"%s"}' "$UUID" "$W5/cfg/projects/-w-x/$UUID.jsonl")
    HOOKIN=$HOOKIN5
    H5ERR="$TMP/h5.err"
    hook5() {  # [VAR=VAL ...] — the prompt payload on stdin, stderr kept separate
        printf '%s' "$HOOKIN" | sess "$W5" "$@" -- --hook 2>"$H5ERR"
    }
    SNAP5="$W5/data/sessions"

    # Nothing to promote: no output, whatever the usage says. The cache is at
    # 95% on both windows and the settings carry an armed waiter.
    NOWI=$(date +%s)
    mkcache "$W5" me@example.com 95 95 $(( NOWI + 600 )) $(( NOWI + 6000 ))
    printf '%s\n' '{"hooks":{"UserPromptSubmit":[{"hooks":[{"type":"command","command":"bash /x/session/session --rewake-waiter","asyncRewake":true}]}]}}' \
        > "$W5/cfg/settings.json"
    out=$(hook5); rc=$?
    report "0 [] []" "$rc [$out] [$(cat "$H5ERR")]" "case 5: a window at 95% injects nothing and writes nothing to stderr"
    report "s	p1" "$(awk -F'\t' 'END{print $3 "\t" $4}' "$W5/data/turn-log.tsv")" \
        "case 5: ... and the turn start is the row it logs"
    report 1 "$(grep -c . "$W5/data/turn-log.tsv")" "case 5: ... exactly one"
    report 0 "$(ls "$SNAP5" | grep -c . || true)" \
        "case 5: ... keeping no state of its own"

    # It reads no usage cache, login, credentials, settings or configuration,
    # so a malformed one of each changes nothing.
    printf '{"rate_limits":{' > "$W5/data/last-status.me@example.com.json"
    printf '{' > "$W5/cfg/.claude.json"
    printf '{' > "$W5/cfg/.credentials.json"
    printf '{' > "$W5/cfg/settings.json"
    : > "$W5/data/turn-log.tsv"
    out=$(hook5 USAGE_WARN_PCT=ninety FIVE_GUARD=lienar WEEK_GUARD=pow:x); rc=$?
    report "0 [] []" "$rc [$out] [$(cat "$H5ERR")]" \
        "case 5: a torn cache, login, credentials, settings, warn threshold and guard specs change nothing"
    report 1 "$(grep -c "	s	p1	" "$W5/data/turn-log.tsv")" "case 5: ... and the turn start is still logged"
    mklogin "$W5" me@example.com
    rm -f "$W5/cfg/.credentials.json" "$W5/cfg/settings.json" "$W5/data/last-status.me@example.com.json"

    # The entry is recognised wherever it stands among the arguments.
    : > "$W5/data/turn-log.tsv"
    out=$(printf '%s' "$HOOKIN" | sess "$W5" -- --file "$W5/data/nothing.json" --hook 2>&1); rc=$?
    report "0 [] 1" "$rc [$out] $(grep -c "	s	p1	" "$W5/data/turn-log.tsv")" \
        "case 5: --hook after another option still logs the turn, exits 0 and says nothing"

    # An operand of another command is never the hook entry, and no row is
    # logged for it.
    : > "$W5/data/turn-log.tsv"
    for sub in id name; do
        out=$(sess "$W5" -- "$sub" --hook </dev/null 2>&1); rc=$?
        report "1 session $sub: no session matching '--hook'" "$rc $out" \
            "case 5: session $sub --hook is a query like any other"
    done
    out=$(printf '%s' "$HOOKIN" | sess "$W5" -- time --hook 2>&1); rc=$?
    report "2 yes 0" "$rc $(printf '%s' "$out" | grepq "unknown arg '--hook'" && echo yes || echo no) $(grep -c . "$W5/data/turn-log.tsv")" \
        "case 5: ... and session time --hook is refused, logging nothing"

    # A payload without a prompt id still logs the start.
    : > "$W5/data/turn-log.tsv"
    printf '{"session_id":"%s"}' "$UUID" | sess "$W5" -- --hook >/dev/null 2>&1
    report "s	-" "$(awk -F'\t' 'END{print $3 "\t" $4}' "$W5/data/turn-log.tsv")" "case 5: no prompt id logs a dash"
    for bad in "" "not json" '{"prompt_id":"p1"}'; do
        : > "$W5/data/turn-log.tsv"
        out=$(printf '%s' "$bad" | sess "$W5" -- --hook 2>&1); rc=$?
        report "0 []" "$rc [$out]" "case 5 [stdin='$bad']: exits 0 and says nothing"
        report 0 "$(grep -c . "$W5/data/turn-log.tsv")" "case 5 [stdin='$bad']: ... and logs no turn"
    done

    # The compaction hold stands only while requests keep asking for it.
    touch "$SNAP5/$UUID.hold" "$SNAP5/$UUID2.hold"
    hook5 >/dev/null
    report "absent present" "$([ -e "$SNAP5/$UUID.hold" ] && echo present || echo absent) $([ -e "$SNAP5/$UUID2.hold" ] && echo present || echo absent)" \
        "case 5: a prompt clears this session's compaction hold and no other session's"

    # A prompt means the session is running again: an authentication waiter has
    # nothing left to wait for, a reset waiter still has its reset.
    printf '4242 auth\n' > "$SNAP5/$UUID.rewaiter"
    hook5 >/dev/null
    report absent "$([ -e "$SNAP5/$UUID.rewaiter" ] && echo present || echo absent)" \
        "case 5: a prompt removes an authentication waiter's pidfile"
    printf '4242 reset\n' > "$SNAP5/$UUID.rewaiter"
    hook5 >/dev/null
    report "4242 reset" "$(cat "$SNAP5/$UUID.rewaiter")" "case 5: ... and leaves a reset waiter's alone"
    printf '4242\n' > "$SNAP5/$UUID.rewaiter"
    hook5 >/dev/null
    report "4242" "$(cat "$SNAP5/$UUID.rewaiter")" "case 5: ... and one written before kinds existed, which is a reset waiter"
    if [ "$(id -u)" != 0 ]; then
        printf '4242 auth\n' > "$SNAP5/$UUID.rewaiter"; chmod 000 "$SNAP5/$UUID.rewaiter"
        out=$(hook5); rc=$?
        report "0 [] []" "$rc [$out] [$(cat "$H5ERR")]" "case 5: a pidfile it cannot read is left alone and says nothing"
        chmod 600 "$SNAP5/$UUID.rewaiter"
    else
        skip "case 5: an unreadable pidfile" "running as root: a mode-000 file is still readable"
    fi
    rm -f "$SNAP5/$UUID.rewaiter"

    # The title is promoted once, by printing the one object Claude Code reads.
    mkdir -p "$W5/cfg/projects/-w-x"
    printf '{"type":"ai-title","aiTitle":"Port the session CLI"}\n' > "$W5/cfg/projects/-w-x/$UUID.jsonl"
    reg5() {  # NAMESOURCE-FIELD — this session's presence record
        printf '{"pid":%d,"sessionId":"%s","name":"w-x"%s,"kind":"interactive","updatedAt":1}\n' \
            "$$" "$UUID" "$1" > "$W5/cfg/sessions/$$.json"
    }
    reg5 ',"nameSource":"derived"'
    out=$(hook5 USAGE_WARN_PCT=ninety FIVE_GUARD=lienar); rc=$?
    report '0 {"suppressOutput":true,"hookSpecificOutput":{"hookEventName":"UserPromptSubmit","sessionTitle":"Port the session CLI"}}' \
        "$rc $out" "case 5: a derived name is promoted to the title in one object, whatever the configuration"
    report "" "$(cat "$H5ERR")" "case 5: ... with nothing on stderr"

    reg5 ',"nameSource":"user"'
    report "" "$(hook5)" "case 5: a name the user chose is left alone"
    reg5 ''
    report "" "$(hook5)" "case 5: ... and so is one whose record carries no source"
    reg5 ',"nameSource":"derived"'
    rm -f "$W5/cfg/projects/-w-x/$UUID.jsonl"
    report "" "$(hook5)" "case 5: a derived name with no title in a transcript yet prints nothing"
    printf '{"type":"ai-title","aiTitle":"Later title"}\n' > "$W5/cfg/projects/-w-x/$UUID.jsonl"

    # The transcript is the one the payload names. The hook never looks for it in
    # the transcript store: that walk alone can outlast the entry's timeout.
    mkdir -p "$W5/elsewhere"
    printf '{"type":"ai-title","aiTitle":"Named by the payload"}\n' > "$W5/elsewhere/t.jsonl"
    HOOKIN=$(printf '{"session_id":"%s","prompt_id":"p1","transcript_path":"%s"}' "$UUID" "$W5/elsewhere/t.jsonl")
    report "Named by the payload" "$(hook5 | jq -r '.hookSpecificOutput.sessionTitle // ""')" \
        "case 5: the title comes from the transcript the payload names, not the store's copy"
    HOOKIN=$(printf '{"session_id":"%s","prompt_id":"p1"}' "$UUID")
    report "0 []" "$(out=$(hook5); printf '%s [%s]' "$?" "$out")" \
        "case 5: a payload naming no transcript promotes nothing, with a titled one in the store"
    HOOKIN=$(printf '{"session_id":"%s","prompt_id":"p1","transcript_path":"%s"}' "$UUID" "$W5/elsewhere/absent.jsonl")
    report "0 []" "$(out=$(hook5); printf '%s [%s]' "$?" "$out")" \
        "case 5: ... and so does one naming a transcript that is not there"
    HOOKIN=$HOOKIN5

    rm -f "$W5/cfg/sessions/$$.json"
    report "" "$(hook5)" "case 5: no presence record prints nothing"

    # The hook is dispatched ahead of the account library, so a tree that has
    # none still runs it.
    NOACC=$(mktemp -d "$TMP/noacc.XXXXXX"); mkdir -p "$NOACC/lib"
    cp "$BIN" "$NOACC/session"; cp "$SDIR/lib/common.sh" "$NOACC/lib/"
    : > "$W5/data/turn-log.tsv"
    printf '%s' "$HOOKIN" | env -i PATH="$PATH" HOME="$FH" TZ=UTC CLAUDE_CONFIG_DIR="$W5/cfg" \
        SESSION_DATA_DIR="$W5/data" bash "$NOACC/session" --hook >/dev/null 2>&1
    report 1 "$(grep -c "	s	p1	" "$W5/data/turn-log.tsv")" "case 5: ... and it needs nothing from the account library"
fi
}

sec_case6() {
echo "--- case 6: the time --json contract ---"

if ! have jq; then
    skip "case 6: time --json" "no jq"
else
    W6=$(world)
    printf '%s\t%s\ts\tp1\t-\t-\n%s\t%s\te\tp1\t-\t-\n' \
        $(( DAY0 + 3600 )) "$UUID" $(( DAY0 + 3660 )) "$UUID" > "$W6/data/turn-log.tsv"
    j=$(sess "$W6" SESSION_NOW=$NOON -- time --json); rc=$?
    report 0 "$rc" "case 6: time --json exits 0"
    report "string" "$(printf '%s' "$j" | jq -r '.date|type')" "case 6: date is a string"
    report "$(fmt_epoch "$DAY0" %F)" "$(printf '%s' "$j" | jq -r '.date')" "case 6: ... the day being reported"
    for k in active_s attended_s watched_s turns longest_s unclosed open_turn_s failed prompts subagents waits_s ended; do
        report "yes" "$(printf '%s' "$j" | jq -r --arg k "$k" 'if (.[$k]|type=="number") and ((.[$k]|floor) == .[$k]) then "yes" else "no" end')" \
            "case 6: $k is an integer"
    done
    report yes "$(printf '%s' "$j" | jq -r 'if (.attended_basis | test("^(focus|active)$")) then "yes" else "no" end')" \
        "case 6: attended_basis is focus or active"

    # No focus log at all: attended is the active time, labelled as such, so a
    # consumer can tell it is the agent's working time, not a measure of attention.
    report "active" "$(printf '%s' "$j" | jq -r '.attended_basis')" "case 6: without a focus log the basis is active"
    report "$(printf '%s' "$j" | jq -r '.active_s')" "$(printf '%s' "$j" | jq -r '.attended_s')" \
        "case 6: ... and attended_s equals active_s"

    # A session with no rows of its own still gets a well-formed zero object.
    j0=$(sess "$W6" CLAUDE_CODE_SESSION_ID="$UUID2" SESSION_NOW=$NOON -- time --json); rc=$?
    report 0 "$rc" "case 6: a session with no rows still exits 0"
    report "0 0 0" "$(printf '%s' "$j0" | jq -r '[.turns,.active_s,.attended_s]|join(" ")')" \
        "case 6: ... with zeros, so a caller can always take the delta"
    report "$UUID2" "$(printf '%s' "$j0" | jq -r '.sid')" "case 6: ... under its own id"

    W6b=$(world)
    out=$( (sess "$W6b" SESSION_NOW=$NOON -- time --json >/dev/null) 2>&1 ); rc=$?
    report 1 "$rc" "case 6: with no turn log at all, time exits 1"
    report yes "$(printf '%s' "$out" | grepq 'no turn log yet' && echo yes || echo no)" "case 6: ... saying so"
fi
}

sec_case7() {
echo "--- case 7: span pairing, and the attended idle cap ---"

if ! have jq; then
    skip "case 7: spans" "no jq"
else
    W7=$(world)
    printf '%s\t%s\ts\tp1\t-\t-\n%s\t%s\te\tp1\t-\t-\n%s\t%s\ts\tp2\t-\t-\n%s\t%s\te\tp2\t-\t-\n' \
        $(( DAY0 + 3600 )) "$UUID" $(( DAY0 + 3660 )) "$UUID" \
        $(( DAY0 + 7200 )) "$UUID" $(( DAY0 + 7500 )) "$UUID" > "$W7/data/turn-log.tsv"
    j=$(sess "$W7" SESSION_NOW=$NOON -- time --json)
    report 2   "$(printf '%s' "$j" | jq -r '.turns')"     "case 7: two closed turns"
    report 360 "$(printf '%s' "$j" | jq -r '.active_s')"  "case 7: active is the sum of the closed spans"
    report 300 "$(printf '%s' "$j" | jq -r '.longest_s')" "case 7: ... and the longest is the longest span"
    report 360 "$(printf '%s' "$j" | jq -r '.attended_s')" "case 7: with no focus log, attended falls back to active"

    # A focus span with one input in it. GRACE=5 means attention accrues for 5s
    # from the focus-in and 5s from the act — not the whole 300s span.
    printf '%s.000\tin\tpts/9\tvsc-a\t%%14\t%s\n%s.000\tact\tpts/9\tvsc-a\t%%14\t%s\n%s.000\tout\tpts/9\tvsc-a\t%%14\t%s\n' \
        $(( DAY0 + 3600 )) "$UUID" $(( DAY0 + 3700 )) "$UUID" $(( DAY0 + 3900 )) "$UUID" \
        > "$W7/data/focus-log.tsv"
    j=$(sess "$W7" SESSION_NOW=$NOON SESSION_ATTEND_GRACE=5 -- time --json)
    report "focus" "$(printf '%s' "$j" | jq -r '.attended_basis')" "case 7: a focus log makes the basis focus"
    report 10 "$(printf '%s' "$j" | jq -r '.attended_s')" \
        "case 7: an idle gap longer than the grace is not attended (2 x 5s, not the 300s span)"
    j=$(sess "$W7" SESSION_NOW=$NOON SESSION_ATTEND_GRACE=600 -- time --json)
    report 300 "$(printf '%s' "$j" | jq -r '.attended_s')" \
        "case 7: a grace longer than the span attends the whole span"
    report 60 "$(printf '%s' "$j" | jq -r '.watched_s')" \
        "case 7: watched is the overlap of the turn spans and the focus span"
fi
}

sec_case8() {
echo "--- case 8: the archive floor ---"

if ! have jq; then
    skip "case 8: archive floor" "no jq"
else
    # Inside the floor the live file alone answers, so a poisoned archive row
    # dated inside the window must never be read.
    W8=$(world); mkdir -p "$W8/data/archive"
    printf '%s\t%s\ts\tp0\t-\t-\n%s\t%s\ts\tp1\t-\t-\n%s\t%s\te\tp1\t-\t-\n' \
        $(( DAY0 - 2 * 86400 )) "$UUID" $(( DAY0 + 3600 )) "$UUID" $(( DAY0 + 3660 )) "$UUID" \
        > "$W8/data/turn-log.tsv"
    printf '%s\t%s\ts\tpz\t-\t-\n%s\t%s\te\tpz\t-\t-\n' \
        $(( DAY0 + 7200 )) "$UUID" $(( DAY0 + 7800 )) "$UUID" > "$W8/data/archive/turn-log.tsv"
    j=$(sess "$W8" SESSION_NOW=$NOON -- time --json)
    report 60 "$(printf '%s' "$j" | jq -r '.active_s')" \
        "case 8: inside the floor the archive is not read (a poisoned in-window archive row is ignored)"

    # The proof that the floor is safe: it holds only while the live file
    # already covers the requested day. A live file whose FIRST row is newer
    # than the requested midnight does not, so the archive is read after all.
    W8b=$(world); mkdir -p "$W8b/data/archive"
    printf '%s\t%s\ts\tp1\t-\t-\n%s\t%s\te\tp1\t-\t-\n' \
        $(( DAY0 + 3600 )) "$UUID" $(( DAY0 + 3660 )) "$UUID" > "$W8b/data/turn-log.tsv"
    printf '%s\t%s\ts\tpz\t-\t-\n%s\t%s\te\tpz\t-\t-\n' \
        $(( DAY0 + 7200 )) "$UUID" $(( DAY0 + 7800 )) "$UUID" > "$W8b/data/archive/turn-log.tsv"
    j=$(sess "$W8b" SESSION_NOW=$NOON -- time --json)
    report 660 "$(printf '%s' "$j" | jq -r '.active_s')" \
        "case 8: a live file that starts after the requested midnight makes the archive read anyway"

    # Far outside the floor, the archive is the only source — and the per-turn
    # tail has to come from the same pair of files as the totals.
    OLD=$(( DAY0 - 30 * 86400 ))
    W8c=$(world); mkdir -p "$W8c/data/archive"
    printf '%s\t%s\ts\tp1\t-\t-\n' $(( DAY0 + 3600 )) "$UUID" > "$W8c/data/turn-log.tsv"
    printf '%s\t%s\ts\tpo\t-\t-\n%s\t%s\te\tpo\t-\t-\n' \
        $(( OLD + 3600 )) "$UUID" $(( OLD + 3660 )) "$UUID" > "$W8c/data/archive/turn-log.tsv"
    out=$(sess "$W8c" SESSION_NOW=$NOON -- time --date "$(fmt_epoch "$OLD" %F)"); rc=$?
    report 0 "$rc" "case 8: --date 30 days back exits 0"
    report yes "$(printf '%s' "$out" | grepq 'turns    1 closed' && echo yes || echo no)" \
        "case 8: ... reading the archive for a day past the retention horizon"
    report 1 "$(printf '%s' "$out" | grep -cE '^    [0-9][0-9]:[0-9][0-9]  ' || true)" \
        "case 8: ... and the per-turn tail comes from the archive too, not just the live file"
fi
}

sec_case9b() {
echo "--- case 9 (continued): the ancestor walk ---"

if ! have jq; then
    skip "case 9: ancestor walk" "no jq"
elif [ ! -d /proc/self ]; then
    skip "case 9: ancestor walk" "no /proc on this host"
else
    W9b=$(world)
    # The var is in THIS shell's environment and removed from the grandchild's,
    # so the only way to answer is to walk up and read the ancestor's environ.
    cat > "$TMP/ancestor.sh" <<'ANCEOF'
# $1 = the session binary, $2 = the config dir, $3 = the data root.
# Deliberately not exec: this process has to stay alive as the parent, holding
# CLAUDE_CODE_SESSION_ID in its own environment.
env -u CLAUDE_CODE_SESSION_ID CLAUDE_CONFIG_DIR="$2" SESSION_DATA_DIR="$3" \
    bash "$1" whoami --id
ANCEOF
    got=$(env -i PATH="$PATH" HOME="$FH" TZ=UTC CLAUDE_CODE_SESSION_ID="$UUID2" \
          bash "$TMP/ancestor.sh" "$BIN" "$W9b/cfg" "$W9b/data")
    report "$UUID2" "$got" "case 9: with the variable unset, the walk finds it in an ancestor's environment"
fi
}

sec_case11b() {
echo "--- case 11 (continued): the CLI without GNU date ---"

if ! have jq; then
    skip "case 11: time without GNU date" "no jq"
elif ! have perl; then
    skip "case 11: time without GNU date" "no perl"
elif ! date -d @0 +%F >/dev/null 2>&1; then
    skip "case 11: time without GNU date" "this host has no GNU date to compare against"
else
    W11=$(world)
    printf '%s\t%s\ts\tp1\t-\t-\n%s\t%s\te\tp1\t-\t-\n%s\t%s\ts\tp2\t-\t-\n%s\t%s\te\tp2\t-\t-\n' \
        $(( DAY0 - 86400 + 3600 )) "$UUID" $(( DAY0 - 86400 + 3900 )) "$UUID" \
        $(( DAY0 + 3600 )) "$UUID" $(( DAY0 + 3660 )) "$UUID" > "$W11/data/turn-log.tsv"
    # BSD date: -d is the DST flag, not a parser. The stub refuses it and passes
    # everything else through, which is exactly what a mac would do.
    BSD11=$(mktemp -d "$TMP/bsd11.XXXXXX")
    printf '#!/bin/sh\ncase "${1:-}" in -d) exit 1;; esac\nexec %s "$@"\n' "$(command -v date)" > "$BSD11/date"
    chmod +x "$BSD11/date"
    for args in "time" "time --yesterday" "time --date $(fmt_epoch $(( DAY0 - 86400 )) %F)"; do
        gnu=$(sess "$W11" SESSION_NOW=$NOON -- $args 2>&1)
        bsd=$(sess "$W11" SESSION_NOW=$NOON PATH="$BSD11:$PATH" -- $args 2>&1)
        report "$gnu" "$bsd" "case 11: \`session $args\` reads the same with and without GNU date"
        report yes "$(printf '%s' "$gnu" | grepq 'session time' && echo yes || echo no)" \
            "case 11: ... and \`session $args\` actually produced a report (not two matching errors)"
    done
fi

# A host with no perl cannot resolve a day boundary at all, and an empty one
# reads as epoch 0 in every window filter — the whole log would be reported as
# today's work. It has to refuse instead.
if have jq; then
    WNP=$(world)
    printf '%s\t%s\ts\tp1\t-\t-\n%s\t%s\te\tp1\t-\t-\n' \
        $(( DAY0 + 3600 )) "$UUID" $(( DAY0 + 3660 )) "$UUID" > "$WNP/data/turn-log.tsv"
    NOPERL=$(minipath perl)
    out=$( (sess "$WNP" PATH="$NOPERL" SESSION_NOW=$NOON -- time >/dev/null) 2>&1 ); rc=$?
    report 2 "$rc" "case 11: without perl, session time refuses rather than reporting all of history as today"
    report yes "$(printf '%s' "$out" | grepq 'day boundary' && echo yes || echo no)" \
        "case 11: ... naming the day boundary as what it could not resolve"
else
    skip "case 11: the no-perl refusal" "no jq"
fi
}

# ── the parent walk, on the ps branch a mac would take ──────────────────
# session_have_proc is the single platform decision point, so the branch is
# forced by giving a COPY of the shipped tree a lib that answers no. The
# code under test is the shipped file, byte for byte.
PSTREE=$(mktemp -d "$TMP/pstree.XXXXXX")
mkdir -p "$PSTREE/lib"
cp "$BIN" "$PSTREE/session"
cp "$SDIR"/lib/*.sh "$PSTREE/lib/"
printf '\nsession_have_proc() { return 1; }\n' >> "$PSTREE/lib/common.sh"

# fake ps: pid -> parent, pid -> command. The claude ancestor's `-p` sits in
# a NON-first position, which is the whole reason proc_cmdline splits the
# ps output into words instead of matching a substring.
mkps() {  # mkps DIR "CMD_OF_1001" "CMD_OF_1002"
    cat > "$1/ps" <<PSEOF
#!/bin/sh
args="\$*"
pid=\${args##*-p }
case "\$args" in
  *ppid=*)
    case "\$pid" in 1001) echo 1002 ;; 1002) echo 1 ;; *) echo 1001 ;; esac ;;
  *command=*)
    case "\$pid" in
      1001) echo "$2" ;;
      1002) echo "$3" ;;
      *) echo "bash session --rewake-waiter" ;;
    esac ;;
esac
exit 0
PSEOF
    chmod +x "$1/ps"
}

psess() {  # psess WORLD PSDIR [VAR=VAL...] -- args
    local w=$1 d=$2; shift 2
    local e=""
    while [ $# -gt 0 ] && [ "$1" != -- ]; do e="$e $1"; shift; done
    [ "${1:-}" = -- ] && shift
    env -i PATH="$d:$PATH" HOME="$FH" TZ=UTC \
        CLAUDE_CONFIG_DIR="$w/cfg" SESSION_DATA_DIR="$w/data" \
        CLAUDE_CODE_SESSION_ID="$UUID" $e timeout 60 bash "$PSTREE/session" "$@"
}

REW=$(printf '{"session_id":"%s","hook_event_name":"StopFailure","error_type":"rate_limit"}' "$UUID")

sec_case17() {
echo "--- case 17: the auto-resume waiter ---"

if ! have jq; then
    skip "case 17: rewake waiter" "no jq"
else
    W17=$(world); mklogin "$W17" me@example.com
    # The waiter arms on a StopFailure alone; the same command spawned from a
    # prompt (REWUPS) is what installs made before that entry was retired still run.
    REWUPS=$(printf '{"session_id":"%s","hook_event_name":"UserPromptSubmit"}' "$UUID")

    NOWI=$(date +%s)

    mkcache "$W17" me@example.com 10 10 $(( NOWI + 3600 )) $(( NOWI + 36000 ))
    out=$(printf '%s' "$REWUPS" | claude_sess "$W17" -- --rewake-waiter 2>&1); rc=$?
    report "0 []" "$rc [$out]" "case 17: spawned from a prompt the waiter exits 0 at once, silently"
    report absent "$([ -e "$W17/data/sessions/$UUID.rewaiter" ] && echo present || echo absent)" \
        "case 17: ... and arms nothing"

    # Even with a window at 95% and a reset a few seconds out, which is what
    # used to arm it from a prompt. A pidfile it finds is not its to touch: the
    # prompt's own hook ends an authentication waiter.
    NOWI=$(date +%s)
    mkcache "$W17" me@example.com 95 95 $(( NOWI + 6 )) $(( NOWI + 8 ))
    printf '4242 auth\n' > "$W17/data/sessions/$UUID.rewaiter"
    out=$(printf '%s' "$REWUPS" | claude_sess "$W17" -- --rewake-waiter 2>&1); rc=$?
    report "0 []" "$rc [$out]" "case 17: ... whatever the windows show"
    report "4242 auth" "$(cat "$W17/data/sessions/$UUID.rewaiter")" "case 17: ... leaving an existing pidfile exactly as it was"
    rm -f "$W17/data/sessions/$UUID.rewaiter"
    for noevent in '{"session_id":"x"}' '{"session_id":"x","hook_event_name":"Stop"}' '' 'not json'; do
        out=$(printf '%s' "$noevent" | claude_sess "$W17" -- --rewake-waiter 2>&1); rc=$?
        report "0 []" "$rc [$out]" "case 17: no StopFailure in the payload ('$noevent') arms nothing"
    done

    # A cap death with the windows warned and a reset a couple of seconds out:
    # the waiter arms, sleeps to it and exits 2 — the exit code that IS the
    # wake-up.
    NOWI=$(date +%s)
    mkcache "$W17" me@example.com 95 10 $(( NOWI + 6 )) $(( NOWI + 8 ))
    err=$( (printf '%s' "$REW" | claude_sess "$W17" -- --rewake-waiter >/dev/null) 2>&1 ); rc=$?
    report 2 "$rc" "case 17: a cap death arms the waiter, which exits 2 at the reset"
    report yes "$(printf '%s' "$err" | grepq 'reset to 0%' && echo yes || echo no)" \
        "case 17: ... with the wake-up text on stderr"
    report absent "$([ -e "$W17/data/sessions/$UUID.rewaiter" ] && echo present || echo absent)" \
        "case 17: ... and clears its pidfile on the way out"

    # One waiter per session: a second spawn that finds a live owner leaves.
    # The owner has to be a live process whose command line carries
    # `rewake-waiter`, which is fiddlier than it looks. `exec -a rewake-waiter
    # sleep 30` dies outside glibc — sleep dispatches on argv[0] and does not
    # know that program. And `bash -c "sleep 30"` under the rename execs sleep
    # straight away (bash's single-command optimisation), taking the new argv[0]
    # with it. A second command defeats the optimisation, so the renamed bash is
    # what stays alive. Verified before being relied on.
    bash -c "exec -a rewake-waiter bash -c 'sleep 30; :'" &
    OWNER=$!
    await_owner "$OWNER"
    printf '%s\n' "$OWNER" > "$W17/data/sessions/$UUID.rewaiter"
    NOWI=$(date +%s)
    mkcache "$W17" me@example.com 95 10 $(( NOWI + 3600 )) $(( NOWI + 36000 ))
    out=$(printf '%s' "$REW" | claude_sess "$W17" -- --rewake-waiter 2>&1); rc=$?
    report 0 "$rc" "case 17: a second spawn with a live owner exits 0"
    report "$OWNER" "$(cat "$W17/data/sessions/$UUID.rewaiter")" "case 17: ... leaving the owner's pidfile alone"
    kill "$OWNER" 2>/dev/null; wait "$OWNER" 2>/dev/null
    rm -f "$W17/data/sessions/$UUID.rewaiter"

    # A StopFailure arms only on a usage cap or an authentication failure.
    NOWI=$(date +%s)
    mkcache "$W17" me@example.com 10 10 $(( NOWI + 3600 )) $(( NOWI + 36000 ))
    out=$(printf '{"session_id":"%s","hook_event_name":"StopFailure","error_type":"api_error"}' "$UUID" \
          | claude_sess "$W17" -- --rewake-waiter 2>&1); rc=$?
    report 0 "$rc" "case 17: StopFailure on a non-cap error does not arm"
    # Both stamps are near, not just the 5h one: if the 5h reset slipped into
    # the past between minting and reading, the arming path falls back to the
    # weekly reset, and a stamp 10 hours out would sleep for 10 hours.
    NOWI=$(date +%s)
    mkcache "$W17" me@example.com 10 10 $(( NOWI + 6 )) $(( NOWI + 8 ))
    err=$( (printf '{"session_id":"%s","hook_event_name":"StopFailure","error_type":"rate_limit"}' "$UUID" \
          | claude_sess "$W17" -- --rewake-waiter >/dev/null) 2>&1 ); rc=$?
    report 2 "$rc" "case 17: StopFailure on a usage cap arms whatever the cached windows show"

    # The same shape with a Fable figure whose own window has already turned
    # over: it is not a reason to wait for anything, so the 5h reset a couple of
    # seconds out still decides. This is the real clock, where the wake-target
    # block's Fable cases run on a simulated one.
    printf '{"fable":{"used_percentage":99,"resets_at":%s}}\n' "$(( NOWI - 10 ))" \
        > "$W17/data/fable.me@example.com.json"
    NOWI=$(date +%s)
    mkcache "$W17" me@example.com 10 10 $(( NOWI + 6 )) $(( NOWI + 8 ))
    err=$( (printf '{"session_id":"%s","hook_event_name":"StopFailure","error_type":"rate_limit"}' "$UUID" \
          | claude_sess "$W17" -- --rewake-waiter >/dev/null) 2>&1 ); rc=$?
    report 2 "$rc" "case 17: a Fable window that has already reset does not retarget the wait"
    report yes "$(printf '%s' "$err" | grepq '5h rate-limit window has reset' && echo yes || echo no)" \
        "case 17: ... which still wakes on the 5h reset"
    rm -f "$W17/data/fable.me@example.com.json"

    NOWI=$(date +%s)
    mkcache "$W17" me@example.com 95 10 $(( NOWI + 3600 )) $(( NOWI + 36000 ))
    PSD=$(mktemp -d "$TMP/psd.XXXXXX")

    mkps "$PSD" "claude --model sonnet -p" "bash -l"
    out=$(printf '%s' "$REW" | psess "$W17" "$PSD" -- --rewake-waiter 2>&1); rc=$?
    report 0 "$rc" "case 17 [ps branch]: a \`claude -p\` parent disarms the waiter"
    report absent "$([ -e "$W17/data/sessions/$UUID.rewaiter" ] && echo present || echo absent)" \
        "case 17 [ps branch]: ... arming nothing"

    # The nearest claude ancestor decides. Without the break the walk would
    # reach an outer `claude -p` (or any ssh -p) and silently never arm.
    mkps "$PSD" "claude --model sonnet" "claude -p outer"
    NOWI=$(date +%s)
    mkcache "$W17" me@example.com 95 10 $(( NOWI + 6 )) $(( NOWI + 8 ))
    err=$( (printf '%s' "$REW" | psess "$W17" "$PSD" -- --rewake-waiter >/dev/null) 2>&1 ); rc=$?
    report 2 "$rc" "case 17 [ps branch]: an interactive claude parent arms, whatever sits above it"
    rm -f "$W17/data/sessions/$UUID.rewaiter"

    # Degraded process inspection must fail closed: never arm a waiter whose
    # parent could not be identified.
    mkps "$PSD" "bash -p something" "init"
    NOWI=$(date +%s)
    mkcache "$W17" me@example.com 95 10 $(( NOWI + 3600 )) $(( NOWI + 36000 ))
    out=$(printf '%s' "$REW" | psess "$W17" "$PSD" -- --rewake-waiter 2>&1); rc=$?
    report 0 "$rc" "case 17 [ps branch]: no claude ancestor at all fails closed"
    report absent "$([ -e "$W17/data/sessions/$UUID.rewaiter" ] && echo present || echo absent)" \
        "case 17 [ps branch]: ... arming nothing"

    # A login switch mid-wait is the wake-up, not the reset.
    if have inotifywait; then
        W17b=$(world); mklogin "$W17b" me@example.com
        NOWI=$(date +%s)
        mkcache "$W17b" me@example.com 95 10 $(( NOWI + 3600 )) $(( NOWI + 36000 ))
        ( printf '%s' "$REW" | claude_sess "$W17b" -- --rewake-waiter >/dev/null 2>"$W17b/err"; echo $? > "$W17b/rc" ) &
        WPID=$!
        wait_exists "$W17b/data/sessions/$UUID.rewaiter" 150
        report present "$([ -e "$W17b/data/sessions/$UUID.rewaiter" ] && echo present || echo absent)" \
            "case 17: a distant reset leaves the waiter armed and sleeping"
        wait_watching "$W17b/data/sessions/$UUID.rewaiter"
        mklogin "$W17b" other@example.com
        wait_exists "$W17b/rc" 250
        wait "$WPID" 2>/dev/null
        report 2 "$(cat "$W17b/rc" 2>/dev/null)" "case 17: a login switch mid-wait exits 2"
        report yes "$(grep -q 'login switched' "$W17b/err" && echo yes || echo no)" \
            "case 17: ... saying the switch is what woke it"
        report yes "$(grep -q 'earlier cap no longer applies' "$W17b/err" && echo yes || echo no)" \
            "case 17: ... and, with no audit row describing a landing tier, saying what it always said"
    else
        skip "case 17: login switch mid-wait" "no inotifywait (the poll fallback would take 15s a turn)"
    fi
fi
}

# ── session borrow ───────────────────────────────────────────────────────────
# The verb repoints a session's borrow link (<D>/cfg beside <D>/home) onto the
# primary config folder and back. Each section below builds its own world with
# borrow_world, so what one moves never reaches another.

sec_borrow_on() {
echo "--- session borrow on ---"

if ! have jq; then
    skip "session borrow on" "no jq"
else
    b=$(borrow_world)
    out=$(bsess "$b" -- borrow on 2>"$b/err"); rc=$?
    report 0 "$rc" "borrow on: exits 0"
    report "session: this session now spends from the primary config folder's login (primary-cfg). Limits, /status, /login, /logout and session account act there, and the conversation is sent under that login's organisation. Its claude.ai connectors are left as they are (no reload). /return-login brings it back." \
        "$out" "borrow on: prints what changed"
    report "" "$(cat "$b/err")" "borrow on: ... and nothing on stderr"
    report yes "$([ "$b/link/cfg" -ef "$b/primary-cfg" ] && echo yes || echo no)" "borrow on: the link now names the primary folder"
    report "$b/home-cfg" "$(readlink "$b/link/home")" "borrow on: the home link does not move"
    report "cfg home" "$(cd "$b/link" && echo *)" "borrow on: no temporary link is left in the link directory"
fi
}

sec_borrow_off() {
echo "--- session borrow off ---"

if ! have jq; then
    skip "session borrow off" "no jq"
else
    b=$(borrow_world)
    bsess "$b" -- borrow on >/dev/null 2>&1
    out=$(bsess "$b" -- borrow off 2>"$b/err"); rc=$?
    report 0 "$rc" "borrow off: exits 0"
    report "session: this session spends from its own login again (home-cfg)." "$out" "borrow off: prints what changed"
    report "" "$(cat "$b/err")" "borrow off: ... and nothing on stderr"
    report yes "$([ "$b/link/cfg" -ef "$b/home-cfg" ] && echo yes || echo no)" "borrow off: the link names the home folder again"
    report "$b/home-cfg" "$(readlink "$b/link/cfg")" "borrow off: ... by the home link's own target"
fi
}

sec_borrow_twice() {
echo "--- session borrow, repeated and misused ---"

if ! have jq; then
    skip "session borrow, repeated" "no jq"
else
    b=$(borrow_world)
    out=$(bsess "$b" -- borrow off 2>&1); rc=$?
    report "0 session: not borrowing: this session spends from its own login (home-cfg)" "$rc $out" \
        "borrow off: at home it says so and exits 0"
    bsess "$b" -- borrow on >/dev/null 2>&1
    out=$(bsess "$b" -- borrow on 2>&1); rc=$?
    report "0 session: already spending from the primary config folder's login (primary-cfg)" "$rc $out" \
        "borrow on: a second time it says so and exits 0"
    report yes "$([ "$b/link/cfg" -ef "$b/primary-cfg" ] && echo yes || echo no)" "borrow on: ... with the link still on the primary folder"
    out=$(bsess "$b" -- borrow 2>&1 >/dev/null); rc=$?
    report "2 usage: session borrow on|off" "$rc $out" "borrow: no word is a usage error"
    out=$(bsess "$b" -- borrow sideways 2>&1 >/dev/null); rc=$?
    report "2 usage: session borrow on|off" "$rc $out" "borrow: an unknown word is a usage error"
fi
}

sec_borrow_refuses_no_link() {
echo "--- session borrow, a session with no borrow link ---"

if ! have jq; then
    skip "session borrow, no link" "no jq"
else
    w=$(world)
    out=$(sess "$w" SESSION_PRIMARY_CFG="$TMP/some-other-dir" -- borrow on 2>&1 >/dev/null); rc=$?
    nolink="session borrow: this session was not started through a borrow link, so its login cannot move. Close it and resume it from a launcher that makes one (README, \"Borrowing the primary folder's login\"); a session started by an editor extension cannot borrow"
    report "1 $nolink" "$rc $out" "borrow on: a plain session is told it has no borrow link"
    out=$(sess "$w" SESSION_PRIMARY_CFG="$TMP/some-other-dir" -- borrow off 2>&1 >/dev/null); rc=$?
    report "1 $nolink" "$rc $out" "borrow off: ... and so is one asked to come back"
    out=$(sess "$w" SESSION_PRIMARY_CFG="$w/cfg" -- borrow on 2>&1 >/dev/null); rc=$?
    report "1 session borrow: this session is already on the primary config folder's login: nothing to borrow" "$rc $out" \
        "borrow on: a session on the primary folder is told there is nothing to borrow"
fi
}

sec_borrow_refuses_dead_login() {
echo "--- session borrow, a primary folder without a usable login ---"

if ! have jq; then
    skip "session borrow, dead login" "no jq"
else
    dead="session borrow: the primary config folder has no usable file login (signed out, ended, or kept in a keychain): nothing was changed"
    b=$(borrow_world)
    rm "$b/primary-cfg/.credentials.json"
    out=$(bsess "$b" -- borrow on 2>&1 >/dev/null); rc=$?
    report "1 $dead" "$rc $out" "borrow on: a primary folder with no credential file is refused"
    report "$b/home-cfg" "$(readlink "$b/link/cfg")" "borrow on: ... and the link has not moved"
    b=$(borrow_world)
    printf '{"claudeAiOauth":{"accessToken":"tok","refreshTokenExpiresAt":1000,"expiresAt":1000}}\n' > "$b/primary-cfg/.credentials.json"
    out=$(bsess "$b" -- borrow on 2>&1 >/dev/null); rc=$?
    report "1 $dead" "$rc $out" "borrow on: a primary login whose sign-in has ended is refused"
    report "$b/home-cfg" "$(readlink "$b/link/cfg")" "borrow on: ... and the link has not moved"
fi
}

sec_borrow_refuses_unshared() {
echo "--- session borrow, folders that do not share their state ---"

if ! have jq; then
    skip "session borrow, unshared state" "no jq"
else
    b=$(borrow_world)
    rm "$b/home-cfg/session-env" "$b/home-cfg/tasks"
    mkdir "$b/home-cfg/session-env" "$b/home-cfg/tasks"
    out=$(bsess "$b" -- borrow on 2>&1 >/dev/null); rc=$?
    report "1 session borrow: the two config folders do not share: session-env tasks. A session moved now would leave that state behind; nothing was changed (README, \"Borrowing the primary folder's login\")" \
        "$rc $out" "borrow on: entries that are separate directories are named, in list order, and refused"
    report "$b/home-cfg" "$(readlink "$b/link/cfg")" "borrow on: ... and the link has not moved"
    b=$(borrow_world)
    rm -r "$b/primary-cfg/plans"
    out=$(bsess "$b" -- borrow on 2>&1 >/dev/null); rc=$?
    report "1 session borrow: the two config folders do not share: plans. A session moved now would leave that state behind; nothing was changed (README, \"Borrowing the primary folder's login\")" \
        "$rc $out" "borrow on: a link at home that dangles is not sharing either"
fi
}

sec_borrow_rename_fails() {
echo "--- session borrow, a link directory that cannot be written ---"

if ! have jq; then
    skip "session borrow, rename fails" "no jq"
elif [ "$(id -u)" = 0 ]; then
    skip "session borrow, rename fails" "root can write a read-only directory"
else
    b=$(borrow_world)
    chmod a-w "$b/link"
    out=$(bsess "$b" -- borrow on 2>&1 >/dev/null); rc=$?
    chmod u+w "$b/link"
    report 1 "$rc" "borrow on: a link directory that cannot be written exits 1"
    report yes "$(case "$out" in "session borrow: could not repoint $b/link/cfg: "*) echo yes ;; *) echo no ;; esac)" "borrow on: ... saying which link it could not repoint"
    report yes "$(case "$out" in *"; nothing was changed") echo yes ;; *) echo no ;; esac)" "borrow on: ... and that nothing was changed"
    report "$b/home-cfg" "$(readlink "$b/link/cfg")" "borrow on: ... and the link has not moved"
    report "cfg home" "$(cd "$b/link" && echo *)" "borrow on: ... and no temporary link is left"
    report "" "$(borrow_locks_left "$b")" "borrow on: ... and none of its locks is left"
fi
}

# The temporary link is named for the verb's pid. One left under that name that
# points at a directory must make the new link fail, not land inside that
# directory and let the rename move the leftover over cfg. The leftover is
# planted from inside the shell that calls the function, which knows the pid.
sec_borrow_leftover_link() {
echo "--- session borrow, a leftover temporary link ---"

b=$(borrow_world); mkdir "$b/decoy"
out=$(bash -c '. "$1"; ln -s "$2" "$3/cfg.borrow.$$"; borrow_repoint "$3" "$4"' _ "$SDIR/lib/borrow.sh" "$b/decoy" "$b/link" "$b/primary-cfg" 2>&1); rc=$?
report 1 "$rc" "borrow repoint: a leftover link to a directory under its temporary name fails it"
report yes "$(case "$out" in "session borrow: could not repoint $b/link/cfg: "*"; nothing was changed") echo yes ;; *) echo no ;; esac)" "borrow repoint: ... saying so"
report "" "$(ls -A "$b/decoy")" "borrow repoint: ... and nothing was made inside that directory"
report "$b/home-cfg cfg home" "$(readlink "$b/link/cfg") $(cd "$b/link" && echo *)" "borrow repoint: ... the link has not moved and the leftover is cleared"
}

# The move waits for every lock Claude Code takes around a credential or config
# write of the folder being left, and refuses when one stays held; the waits are
# the behaviour under test, about a second each at SESSION_LOCK_WAIT=1.
sec_borrow_lock_busy() {
echo "--- session borrow, a renewal or a write under way ---"

if ! have jq; then
    skip "session borrow, locks" "no jq"
else
    for held in home-cfg/.oauth_refresh.lock home-cfg.lock home-cfg/.storage-write.lock home-cfg/.claude.json.lock; do
        b=$(borrow_world)
        bp=$(cd -P "$b" && pwd -P)
        mkdir "$b/$held"
        out=$(bsess "$b" SESSION_LOCK_WAIT=1 -- borrow on 2>&1 >/dev/null); rc=$?
        report "1 session borrow: a token renewal or a credential write is under way in home-cfg ($bp/$held); nothing was changed, try again in a moment" \
            "$rc $out" "borrow on: $held held by someone else refuses, naming it"
        report "$b/home-cfg" "$(readlink "$b/link/cfg")" "borrow on: ... the link has not moved"
        report "$b/$held" "$(borrow_locks_left "$b")" "borrow on: ... the held lock is still there and no other is left"
    done
fi
}

# Going home waits on the folder being left, which is the primary one by then.
sec_borrow_lock_busy_off() {
echo "--- session borrow off, a renewal or a write under way in the folder being left ---"

if ! have jq; then
    skip "session borrow off, lock held" "no jq"
else
    b=$(borrow_world)
    bp=$(cd -P "$b" && pwd -P)
    bsess "$b" -- borrow on >/dev/null 2>&1
    mkdir "$b/primary-cfg/.oauth_refresh.lock"
    out=$(bsess "$b" SESSION_LOCK_WAIT=1 -- borrow off 2>&1 >/dev/null); rc=$?
    report "1 session borrow: a token renewal or a credential write is under way in primary-cfg ($bp/primary-cfg/.oauth_refresh.lock); nothing was changed, try again in a moment" \
        "$rc $out" "borrow off: a lock held in the folder being left refuses, naming it"
    report "$b/primary-cfg" "$(readlink "$b/link/cfg")" "borrow off: ... the link has not moved"
    report "$b/primary-cfg/.oauth_refresh.lock" "$(borrow_locks_left "$b")" "borrow off: ... the held lock is still there and no other is left"
fi
}

# What the move does to the link and when: one rename of a new link over cfg,
# so that no reader finds cfg missing (a delete and a create of cfg in its
# directory would be that), and under the four locks of the folder being left,
# still held when the rename runs. The first is read off an inotifywait on the
# link's directory around the move there and back, the second off a perl that
# notes which lock directories exist when the rename is asked of it.
sec_borrow_one_rename() {
echo "--- session borrow, one rename under its locks ---"

if ! have jq || ! have perl; then
    skip "session borrow, one rename" "no jq or perl"
elif ! have inotifywait; then
    skip "session borrow, one rename" "no inotifywait"
else
    b=$(borrow_world)
    mkdir "$b/shim"
    cat > "$b/shim/perl" <<SHIM
#!/bin/sh
case "\$*" in *rename*)
    for l in home-cfg/.oauth_refresh.lock home-cfg.lock home-cfg/.storage-write.lock home-cfg/.claude.json.lock \\
             primary-cfg/.oauth_refresh.lock primary-cfg.lock primary-cfg/.storage-write.lock primary-cfg/.claude.json.lock; do
        [ -d "$b/\$l" ] && echo "\$l" >> "$b/held-at-rename"
    done
    echo -- >> "$b/held-at-rename" ;;
esac
exec "$(command -v perl)" "\$@"
SHIM
    chmod +x "$b/shim/perl"

    inotifywait -m --format '%e %f' -e create -e delete -e moved_from -e moved_to "$b/link" > "$b/events" 2> "$b/events.err" &
    ipid=$!
    n=0; while ! grepq 'Watches established' "$b/events.err" && [ "$n" -lt 100 ]; do sleep 0.1; n=$((n + 1)); done
    bsess "$b" PATH="$b/shim:$PATH" -- borrow on >/dev/null 2>&1
    bsess "$b" PATH="$b/shim:$PATH" -- borrow off >/dev/null 2>&1
    : > "$b/link/done"
    n=0; while ! grepq '^CREATE done$' "$b/events" && [ "$n" -lt 100 ]; do sleep 0.1; n=$((n + 1)); done
    kill "$ipid"; wait "$ipid"

    report "MOVED_TO MOVED_TO" "$(awk '$2 == "cfg" { printf "%s%s", sep, $1; sep = " " }' "$b/events")" \
        "borrow on and off: the only event on cfg is a new link moved over it, once for each"
    report "home-cfg/.oauth_refresh.lock
home-cfg.lock
home-cfg/.storage-write.lock
home-cfg/.claude.json.lock
--
primary-cfg/.oauth_refresh.lock
primary-cfg.lock
primary-cfg/.storage-write.lock
primary-cfg/.claude.json.lock
--" "$(cat "$b/held-at-rename")" \
        "borrow on and off: all four locks of the folder being left are held when the rename runs"
fi
}

sec_borrow_lock_stale() {
echo "--- session borrow, a lock nobody holds any more ---"

if ! have jq || ! have perl; then
    skip "session borrow, stale lock" "no jq or perl"
else
    b=$(borrow_world)
    mkdir "$b/home-cfg/.oauth_refresh.lock"
    perl -e 'my $t = time - 120; utime $t, $t, $ARGV[0] or die "$!"' "$b/home-cfg/.oauth_refresh.lock"
    bsess "$b" SESSION_LOCK_WAIT=1 -- borrow on >/dev/null 2>&1; rc=$?
    report 0 "$rc" "borrow on: a lock older than a minute is taken over"
    report yes "$([ "$b/link/cfg" -ef "$b/primary-cfg" ] && echo yes || echo no)" "borrow on: ... and the link moved"
    report "" "$(borrow_locks_left "$b")" "borrow on: ... leaving none behind"
fi
}

sec_borrow_lock_released() {
echo "--- session borrow, locks of its own ---"

if ! have jq; then
    skip "session borrow, locks released" "no jq"
else
    b=$(borrow_world)
    bsess "$b" -- borrow on >/dev/null 2>&1
    report "" "$(borrow_locks_left "$b")" "borrow on: no lock of either folder outlives it"
    bsess "$b" -- borrow off >/dev/null 2>&1
    report "" "$(borrow_locks_left "$b")" "borrow off: nor does one outlive the way back"
fi
}

# Where no lock can be made, nothing can be in flight: the way home is not
# refused for a folder that has gone away.
sec_borrow_off_folder_gone() {
echo "--- session borrow off, the folder being left is gone ---"

if ! have jq; then
    skip "session borrow off, folder gone" "no jq"
else
    b=$(borrow_world)
    bsess "$b" -- borrow on >/dev/null 2>&1
    mv "$b/primary-cfg" "$b/primary-moved"
    out=$(bsess "$b" SESSION_LOCK_WAIT=1 -- borrow off 2>&1); rc=$?
    report "0 session: this session spends from its own login again (home-cfg)." "$rc $out" \
        "borrow off: a folder that no longer exists does not keep the session from going home"
    report yes "$([ "$b/link/cfg" -ef "$b/home-cfg" ] && echo yes || echo no)" "borrow off: ... and the link names the home folder"
    report "" "$(borrow_locks_left "$b")" "borrow off: ... leaving no lock behind"
fi
}

# A session parked on its limit has the waiter armed against its own login's
# reset. Moving the session's link is the wake-up: the login that gates it is
# another one now. Without inotifywait the waiter polls every 15 s, which is not
# worth a case.
sec_borrow_waiter() {
echo "--- the rewake waiter and a borrow link ---"

if ! have jq; then
    skip "waiter: a borrow link moving wakes it" "no jq"
elif ! have inotifywait; then
    skip "waiter: a borrow link moving wakes it" "no inotifywait (the poll fallback would take 15s a turn)"
else
    # A waiter armed on the world's home login with its window 10 minutes out,
    # returning once it is blocked on its watch. Its exit status lands in $b/rc
    # and its wake text in $b/err.
    arm_waiter() {  # WORLD
        local w=$1
        mkcache "$w" home@example.com 100 10 $(( $(date +%s) + 600 )) $(( $(date +%s) + 36000 ))
        ( printf '%s' "$REW" | claude_bsess "$w" -- --rewake-waiter >/dev/null 2>"$w/err"; echo $? > "$w/rc" ) &
        wpid=$!
        wait_exists "$w/data/sessions/$UUID.rewaiter" 150
        wait_watching "$w/data/sessions/$UUID.rewaiter"
    }
    # Ends a waiter that is still there, so a wake that never comes costs the
    # case a failure and not the waiter's own minute.
    stop_waiter() {  # WORLD
        local wp
        if [ ! -e "$1/rc" ]; then read -r wp _ < "$1/data/sessions/$UUID.rewaiter"; kill "$wp"; fi
        wait "$wpid"
    }

    b=$(borrow_world)
    arm_waiter "$b"
    bsess "$b" -- borrow on >/dev/null 2>&1
    wait_exists "$b/rc" 50
    rc=$(cat "$b/rc" 2>&1)
    stop_waiter "$b"
    report 2 "$rc" "waiter: a borrow link moving wakes it within 5 s"
    report yes "$(grepq 'login switched (home@example.com → primary@example.com)' "$b/err" && echo yes || echo no)" \
        "waiter: ... with the login-switched wake, naming both logins"

    b=$(borrow_world)
    arm_waiter "$b"
    sleep 3
    report yes "$([ ! -e "$b/rc" ] && [ -e "$b/data/sessions/$UUID.rewaiter" ] && echo yes || echo no)" \
        "waiter: ... and one whose link does not move is still waiting"
    stop_waiter "$b"
fi
}

sec_case18() {
echo "--- case 18: the promoted title is bounded ---"

if ! have jq; then
    skip "case 18: title promotion" "no jq"
else
    W18=$(world); mklogin "$W18" me@example.com
    NOWI=$(date +%s)
    mkcache "$W18" me@example.com 10 10 $(( NOWI + 600 )) $(( NOWI + 6000 ))
    mkdir -p "$W18/cfg/projects/-w-x"
    HOOKIN18=$(printf '{"session_id":"%s","prompt_id":"p1","transcript_path":"%s"}' "$UUID" "$W18/cfg/projects/-w-x/$UUID.jsonl")
    LONG=$(awk 'BEGIN{ s=""; for (i=0;i<300;i++) s = s "x"; print s }')
    jq -cn --arg t "$(printf 'Bad\001title\002here %s' "$LONG")" \
        '{type:"ai-title", aiTitle:$t}' > "$W18/cfg/projects/-w-x/$UUID.jsonl"
    printf '{"pid":%d,"sessionId":"%s","name":"w-x","nameSource":"derived","kind":"interactive","updatedAt":1}\n' \
        "$$" "$UUID" > "$W18/cfg/sessions/$$.json"
    out=$(printf '%s' "$HOOKIN18" | sess "$W18" -- --hook 2>/dev/null)
    t=$(printf '%s' "$out" | jq -r '.hookSpecificOutput.sessionTitle // ""')
    report 80 "$(printf '%s' "$t" | wc -c | tr -d ' ')" "case 18: a 300-character title is promoted at 80 characters"
    report no "$(printf '%s' "$t" | grepq '[[:cntrl:]]' && echo yes || echo no)" \
        "case 18: ... with the control characters stripped"
    report yes "$(printf '%s' "$t" | grepq '^Badtitlehere ' && echo yes || echo no)" \
        "case 18: ... and the readable text kept"

    # The bound is 80 characters, not bytes: a multibyte title is cut between
    # characters, so no character is split into U+FFFD.
    for ch in 漢 é; do
        jq -cn --arg t "$(awk -v c="$ch" 'BEGIN{ for (i=0;i<100;i++) printf "%s", c }')" \
            '{type:"ai-title", aiTitle:$t}' > "$W18/cfg/projects/-w-x/$UUID.jsonl"
        out=$(printf '%s' "$HOOKIN18" | sess "$W18" -- --hook 2>/dev/null)
        t=$(printf '%s' "$out" | jq -r '.hookSpecificOutput.sessionTitle // ""')
        report 80 "$(printf '%s' "$t" | jq -Rrs 'length')" "case 18: a 100-character '$ch' title is cut to 80 characters"
        report 0 "$(printf '%s' "$t" | LC_ALL=C grep -c "$(printf '\357\277\275')" || true)" \
            "case 18: ... without a split character in it"
    done
    # Format and C1 control characters change how a name reads without showing
    # in it: a right-to-left override, a zero-width space, a bidi isolate, NEL.
    jq -cn '{type:"ai-title", aiTitle:"Safe\u202etitle\u200b \u2066here\u2069\u0085!"}' > "$W18/cfg/projects/-w-x/$UUID.jsonl"
    out=$(printf '%s' "$HOOKIN18" | sess "$W18" -- --hook 2>/dev/null)
    report "Safetitle here!" "$(printf '%s' "$out" | jq -r '.hookSpecificOutput.sessionTitle // ""')" \
        "case 18: format and C1 control characters are stripped from the promoted title"
    jq -cn --arg t "$(printf '\001\002\177')" '{type:"ai-title", aiTitle:$t}' > "$W18/cfg/projects/-w-x/$UUID.jsonl"
    out=$(printf '%s' "$HOOKIN18" | sess "$W18" -- --hook 2>/dev/null)
    report "" "$out" "case 18: a title that is nothing but control characters promotes nothing"

    # A session whose name the user already set is never overwritten.
    printf '{"pid":%d,"sessionId":"%s","name":"chosen","kind":"interactive","updatedAt":1}\n' \
        "$$" "$UUID" > "$W18/cfg/sessions/$$.json"
    out=$(printf '%s' "$HOOKIN18" | sess "$W18" -- --hook 2>/dev/null)
    report "" "$out" "case 18: a session with a named source is left alone (no envelope at all)"
fi
}

sec_case12b() {
echo "--- case 12 (continued): --session-end prunes once a day ---"

if ! have jq; then
    skip "case 12: --session-end prune" "no jq"
else
    W12=$(world)
    NOWI=$(date +%s)
    OLDR=$(( NOWI - 10 * 86400 )); NEWR=$(( NOWI - 3600 ))
    for lg in turn-log session-log focus-log; do
        printf '%s\tsid\told\n%s\tsid\tnew\n' "$OLDR" "$NEWR" > "$W12/data/$lg.tsv"
    done
    printf '{"session_id":"%s","reason":"exit"}' "$UUID" | sess "$W12" -- --session-end >/dev/null 2>&1
    report yes "$([ -e "$W12/data/.session-log-pruned" ] && echo yes || echo no)" \
        "case 12: --session-end prunes, so the logs stay bounded without the statusline"
    report "$OLDR	sid	old" "$(cat "$W12/data/archive/turn-log.tsv")" \
        "case 12: ... moving rows past the horizon into the archive"
    report yes "$(grep -q 'new' "$W12/data/turn-log.tsv" && echo yes || echo no)" \
        "case 12: ... and keeping the recent ones live"
    # The session-end row itself is still appended.
    report yes "$(awk -F'\t' '$3=="x"' "$W12/data/turn-log.tsv" | grepq . && echo yes || echo no)" \
        "case 12: ... after logging its own session-end row"
fi
}


B19=$(mktemp -d "$TMP/b19.XXXXXX"); ln -sf "$BIN" "$B19/session"
CW=$(mktemp -d "$TMP/cw19.XXXXXX")          # a cwd carrying no project settings

# doctor19 WORLD CWD [VAR=VAL ...] — the cwd matters: a project settings
# file there overrides the user's statusLine, which is check 6's whole point.
doctor19() {
    local w=$1 c=$2; shift 2
    local e=""
    while [ $# -gt 0 ]; do e="$e $1"; shift; done
    ( cd "$c" && env -i PATH="$B19:$PATH" HOME="$FH" TZ=UTC \
        CLAUDE_CONFIG_DIR="$w/cfg" SESSION_DATA_DIR="$w/data" \
        CLAUDE_CODE_SESSION_ID="$UUID" $e timeout 60 bash "$BIN" doctor 2>&1 )
}

dstate() {  # dstate OUTPUT LABEL -> the state on that check's line
    printf '%s' "$1" | awk -v l="$2" '
        { s=$1; $1=""; sub(/^ +/, "")
          if (index($0, l) == 1) { print s; exit } }'
}

sec_case19() {
echo "--- case 19: session doctor ---"

if ! have jq; then
    skip "case 19: doctor" "no jq"
else

    # ── everything wired ─────────────────────────────────────────────────────
    W19=$(world); mklogin "$W19" me@example.com; chmod 700 "$W19/data"
    NOWI=$(date +%s)
    mkcache "$W19" me@example.com 10 10 $(( NOWI + 600 )) $(( NOWI + 6000 ))
    printf '%s\t%s\ts\tp1\t-\t-\n%s\t%s\te\tp1\t-\t-\n' \
        $(( NOWI - 300 )) "$UUID" $(( NOWI - 240 )) "$UUID" > "$W19/data/turn-log.tsv"
    jq -n --arg sl "bash $SDIR/statusline.sh" --arg rw "bash $SDIR/session --rewake-waiter" \
       '{statusLine: {type:"command", command:$sl, refreshInterval:10},
         hooks: {StopFailure: [{hooks: [{type:"command", command:$rw,
                                         asyncRewake:true, timeout:700000}]}]}}' \
       > "$W19/cfg/settings.json"

    out=$(doctor19 "$W19" "$CW"); rc=$?
    report 0 "$rc" "case 19 [wired]: exits 0"
    report 0 "$(printf '%s' "$out" | grep -c '^  FAIL' || true)" "case 19 [wired]: no FAIL lines"
    for lbl in 'data root' 'on PATH' 'cache' 'turn log' 'time --json' 'statusLine' 'session id' 'auto-resume' 'platform'; do
        report ok "$(dstate "$out" "$lbl")" "case 19 [wired]: $lbl"
    done
    report yes "$(printf '%s' "$out" | grepq '2.1.233' && echo yes || echo no)" \
        "case 19 [wired]: the cache's Claude Code version is printed"
    report yes "$(printf '%s' "$out" | grepq "$W19/data" && echo yes || echo no)" \
        "case 19 [wired]: the resolved data root is printed, so a wrong one is visible"

    # ── a fresh install: pending everywhere, and pending is not a failure ────
    W19b=$(mktemp -d "$TMP/w19b.XXXXXX"); mkdir -p "$W19b/cfg"
    out=$(doctor19 "$W19b" "$CW"); rc=$?
    report 0 "$rc" "case 19 [fresh]: exits 0 — pending is not a failure"
    report 0 "$(printf '%s' "$out" | grep -c '^  FAIL' || true)" "case 19 [fresh]: nothing is marked FAIL"
    for lbl in 'data root' 'cache' 'turn log' 'statusLine' 'auto-resume'; do
        report pending "$(dstate "$out" "$lbl")" "case 19 [fresh]: $lbl is pending"
    done

    # ── a project statusLine in the cwd silently wins, so the check has to
    #    read the EFFECTIVE one, not the user's ────────────────────────────────
    CW2=$(mktemp -d "$TMP/cw19b.XXXXXX"); mkdir -p "$CW2/.claude"
    printf '#!/bin/sh\necho other\n' > "$CW2/other-statusline.sh"; chmod +x "$CW2/other-statusline.sh"
    jq -n --arg sl "bash $CW2/other-statusline.sh" \
       '{statusLine: {type:"command", command:$sl}}' > "$CW2/.claude/settings.json"
    out=$(doctor19 "$W19" "$CW2"); rc=$?
    report 1 "$rc" "case 19 [foreign statusLine]: exits 1"
    report FAIL "$(dstate "$out" statusLine)" "case 19 [foreign statusLine]: the statusLine check fails"
    report yes "$(printf '%s' "$out" | grepq "$CW2/.claude/settings.json" && echo yes || echo no)" \
        "case 19 [foreign statusLine]: naming the file that set it"

    # A statusLine of ours pointing at a file that is not there.
    CW3=$(mktemp -d "$TMP/cw19c.XXXXXX"); mkdir -p "$CW3/.claude"
    jq -n --arg sl "bash $CW3/gone/statusline.sh" '{statusLine: {type:"command", command:$sl}}' \
        > "$CW3/.claude/settings.json"
    out=$(doctor19 "$W19" "$CW3")
    report FAIL "$(dstate "$out" statusLine)" "case 19 [missing statusLine file]: fails"
    report yes "$(printf '%s' "$out" | grepq 'does not exist' && echo yes || echo no)" \
        "case 19 [missing statusLine file]: saying so"

    # ── a cache frozen while a session is live: the statusline is not rendering
    W19c=$(world); mklogin "$W19c" me@example.com; chmod 700 "$W19c/data"
    NOWI=$(date +%s)
    mkcache "$W19c" me@example.com 10 10 $(( NOWI + 600 )) $(( NOWI + 6000 ))
    touch -t 202001010000 "$W19c/data/last-status.me@example.com.json"
    out=$(doctor19 "$W19c" "$CW"); rc=$?
    report 1 "$rc" "case 19 [frozen cache]: exits 1"
    report FAIL "$(dstate "$out" cache)" "case 19 [frozen cache]: the cache check fails inside a live session"
    # ... and the same cache with no session around it is not a failure.
    out=$(doctor19 "$W19c" "$CW" CLAUDE_CODE_SESSION_ID=)
    report ok "$(dstate "$out" cache)" "case 19 [frozen cache]: outside a session an old cache is fine"

    # ── a turn log of ends with no starts is exactly the defect this port fixed
    W19d=$(world); mklogin "$W19d" me@example.com; chmod 700 "$W19d/data"
    NOWI=$(date +%s)
    printf '%s\t%s\te\tp1\t-\t-\n' $(( NOWI - 240 )) "$UUID" > "$W19d/data/turn-log.tsv"
    out=$(doctor19 "$W19d" "$CW"); rc=$?
    report 1 "$rc" "case 19 [ends without starts]: exits 1"
    report FAIL "$(dstate "$out" 'turn log')" "case 19 [ends without starts]: the turn-log check fails"

    # ── a rewake entry without asyncRewake runs synchronously and blocks ─────
    W19e=$(world); mklogin "$W19e" me@example.com; chmod 700 "$W19e/data"
    jq -n --arg rw "bash $SDIR/session --rewake-waiter" \
       '{hooks: {StopFailure: [{hooks: [{type:"command", command:$rw, timeout:700000}]}]}}' \
       > "$W19e/cfg/settings.json"
    out=$(doctor19 "$W19e" "$CW"); rc=$?
    report 1 "$rc" "case 19 [malformed rewake]: exits 1"
    report FAIL "$(dstate "$out" auto-resume)" "case 19 [malformed rewake]: an entry without asyncRewake is a failure, not an absence"

    # The retired prompt-side entry of an earlier install arms nothing and exits
    # at once, so it is neither counted as the waiter nor a failure on its own.
    W19g=$(world); mklogin "$W19g" me@example.com; chmod 700 "$W19g/data"
    jq -n --arg rw "bash $SDIR/session --rewake-waiter" \
       '{hooks: {UserPromptSubmit: [{hooks: [{type:"command", command:$rw, timeout:700000}]}]}}' \
       > "$W19g/cfg/settings.json"
    out=$(doctor19 "$W19g" "$CW"); rc=$?
    report 0 "$rc" "case 19 [prompt entry only]: exits 0"
    report pending "$(dstate "$out" auto-resume)" "case 19 [prompt entry only]: auto-resume is off, whatever that entry says"

    # ── a `time --json` that breaks the contract a task logger reads ─────────
    BAD19=$(mktemp -d "$TMP/bad19.XXXXXX"); mkdir -p "$BAD19/lib"
    sed 's/"attended_s":%d/"attended_s":"%d"/' "$BIN" > "$BAD19/session"; chmod +x "$BAD19/session"
    cp "$SDIR"/lib/*.sh "$BAD19/lib/"
    out=$( cd "$CW" && env -i PATH="$B19:$PATH" HOME="$FH" TZ=UTC \
            CLAUDE_CONFIG_DIR="$W19/cfg" SESSION_DATA_DIR="$W19/data" \
            CLAUDE_CODE_SESSION_ID="$UUID" timeout 60 bash "$BAD19/session" doctor 2>&1 )
    rc=$?
    report 1 "$rc" "case 19 [broken time --json]: exits 1"
    report FAIL "$(dstate "$out" 'time --json')" \
        "case 19 [broken time --json]: a string where the contract says an integer is caught by running it"

    # ── the data root's mode is part of being wired: it holds login-keyed data
    W19f=$(world); mklogin "$W19f" me@example.com; chmod 755 "$W19f/data"
    out=$(doctor19 "$W19f" "$CW"); rc=$?
    report 1 "$rc" "case 19 [world-readable root]: exits 1"
    report FAIL "$(dstate "$out" 'data root')" "case 19 [world-readable root]: mode 755 is a failure"

    # ── two copies of the CLI on one machine ────────────────────────────────
    OTHER=$(mktemp -d "$TMP/other19.XXXXXX"); ln -sf /bin/cat "$OTHER/session"
    out=$(doctor19 "$W19" "$CW" PATH="$OTHER:$PATH"); rc=$?
    report 1 "$rc" "case 19 [foreign session on PATH]: exits 1"
    report FAIL "$(dstate "$out" 'on PATH')" "case 19 [foreign session on PATH]: a different copy is a failure"

    report 2 "$( (doctor19 "$W19" "$CW" >/dev/null; true); (cd "$CW" && env -i PATH="$B19:$PATH" HOME="$FH" \
        CLAUDE_CONFIG_DIR="$W19/cfg" SESSION_DATA_DIR="$W19/data" bash "$BIN" doctor --all >/dev/null 2>&1); echo $? )" \
        "case 19: doctor takes no arguments"
fi


# ═══════════════════════════════════════════════════════════════════════════════
# Review round. Each case below reproduces a defect a reviewer found and names
# what the wrong answer looked like, because every one of them was silent: the
# CLI kept exit 0 and printed a plausible number.
# ═══════════════════════════════════════════════════════════════════════════════
}

sec_f1() {
echo "--- F1: --date yesterday is one day, not two ---"

if ! have jq; then
    skip "F1: --date yesterday" "no jq"
else
    WF1=$(world)
    # One closed hour yesterday, ten closed minutes today.
    printf '%s\t%s\ts\ty1\t-\t-\n%s\t%s\te\ty1\t-\t-\n%s\t%s\ts\tt1\t-\t-\n%s\t%s\te\tt1\t-\t-\n' \
        $(( DAY0 - 86400 + 3600 )) "$UUID" $(( DAY0 - 86400 + 7200 )) "$UUID" \
        $(( DAY0 + 3600 ))         "$UUID" $(( DAY0 + 4200 ))         "$UUID" \
        > "$WF1/data/turn-log.tsv"

    flag=$(sess "$WF1" SESSION_NOW=$NOON -- time --yesterday --json)
    word=$(sess "$WF1" SESSION_NOW=$NOON -- time --date yesterday --json)
    dated=$(sess "$WF1" SESSION_NOW=$NOON -- time --date "$(fmt_epoch $(( DAY0 - 86400 )) %F)" --json)

    report "$flag" "$word" "F1: \`--date yesterday\` and \`--yesterday\` report the same day, byte for byte"
    report 3600 "$(printf '%s' "$word" | jq -r '.active_s')" \
        "F1: ... one day's active time, not two days' (the +1 day was free-texting to now)"
    report 1 "$(printf '%s' "$word" | jq -r '.turns')" "F1: ... and one day's turns"
    # The control that says the window itself was always right for a spelled-out
    # date — only the relative word built a two-day window.
    report "$flag" "$dated" "F1: a spelled-out date agrees with the flag too (the control)"

    # The label the JSON carries has to name the day it actually reported.
    report yesterday "$(printf '%s' "$word" | jq -r '.day')" "F1: the day field names yesterday"
    report "$(fmt_epoch $(( DAY0 - 30 * 86400 )) %F)" \
        "$(sess "$WF1" SESSION_NOW=$NOON -- time --date "$(fmt_epoch $(( DAY0 - 30 * 86400 )) %F)" --json | jq -r '.day')" \
        "F1: ... and a distant day names itself rather than \"today\""
fi
}

sec_f2() {
echo "--- F2: the attended basis follows the data that was read ---"

if ! have jq; then
    skip "F2: attended basis" "no jq"
else
    OLDD=$(( DAY0 - 30 * 86400 ))
    WF2=$(world); mkdir -p "$WF2/data/archive"
    # The day being audited is past the retention horizon, so both halves are
    # read; the live focus log is empty, which is what a machine looks like
    # after focus tracking has been off for longer than the live window.
    printf '%s\t%s\ts\tp1\t-\t-\n' $(( DAY0 + 3600 )) "$UUID" > "$WF2/data/turn-log.tsv"
    printf '%s\t%s\ts\tpo\t-\t-\n%s\t%s\te\tpo\t-\t-\n' \
        $(( OLDD + 3600 )) "$UUID" $(( OLDD + 4200 )) "$UUID" > "$WF2/data/archive/turn-log.tsv"
    printf '%s.000\tin\tpts/9\tvsc-a\t%%14\t%s\n%s.000\tout\tpts/9\tvsc-a\t%%14\t%s\n' \
        $(( OLDD + 3600 )) "$UUID" $(( OLDD + 3700 )) "$UUID" > "$WF2/data/archive/focus-log.tsv"

    j=$(sess "$WF2" SESSION_NOW=$NOON -- time --date "$(fmt_epoch "$OLDD" %F)" --json)
    report focus "$(printf '%s' "$j" | jq -r '.attended_basis')" \
        "F2: focus rows in the archive are a focus measurement, whatever the live file holds"
    report 100 "$(printf '%s' "$j" | jq -r '.attended_s')" \
        "F2: ... and the measured figure is the one reported (not the active time)"
    report 100 "$(printf '%s' "$j" | jq -r '.watched_s')" \
        "F2: ... which watched_s, computed from the same spans, agrees with"
    # The same invocation's other two renderings already agreed; now all three do.
    report yes "$(sess "$WF2" SESSION_NOW=$NOON -- time --date "$(fmt_epoch "$OLDD" %F)" \
        | grepq 'attended 1m40s' && echo yes || echo no)" \
        "F2: ... and the text view still says the same thing"

    # A machine that is tracking focus but saw no focused minute in the window
    # (the morning before anyone sits down, a headless run) measured zero: the
    # active time is agent time, never attention.
    WF2b=$(world)
    printf '%s\t%s\ts\tp1\t-\t-\n%s\t%s\te\tp1\t-\t-\n' \
        $(( DAY0 + 3600 )) "$UUID" $(( DAY0 + 4200 )) "$UUID" > "$WF2b/data/turn-log.tsv"
    printf '%s.000\tin\tpts/9\tvsc-a\t%%14\t%s\n' $(( DAY0 - 5 * 86400 )) "$UUID" \
        > "$WF2b/data/focus-log.tsv"
    j=$(sess "$WF2b" SESSION_NOW=$NOON -- time --json)
    report focus "$(printf '%s' "$j" | jq -r '.attended_basis')" \
        "F2: a live focus log with nothing in the window is a measured zero — the basis is focus"
    report "600 0" "$(printf '%s' "$j" | jq -r '[.active_s,.attended_s]|join(" ")')" \
        "F2: ... and attended is 0, not the active time"

    # Only a machine whose live focus log is empty (tracking off for longer than
    # the live window) and whose read found no spans reports the active time.
    WF2c=$(world); mkdir -p "$WF2c/data/archive"
    printf '%s\t%s\ts\tp1\t-\t-\n%s\t%s\te\tp1\t-\t-\n' \
        $(( DAY0 + 3600 )) "$UUID" $(( DAY0 + 4200 )) "$UUID" > "$WF2c/data/turn-log.tsv"
    printf '%s.000\tin\tpts/9\tvsc-a\t%%14\t%s\n%s.000\tout\tpts/9\tvsc-a\t%%14\t%s\n' \
        $(( OLDD + 3600 )) "$UUID" $(( OLDD + 3700 )) "$UUID" > "$WF2c/data/archive/focus-log.tsv"
    j=$(sess "$WF2c" SESSION_NOW=$NOON -- time --json)
    report active "$(printf '%s' "$j" | jq -r '.attended_basis')" \
        "F2: an empty live focus log and no spans in the window — the basis is active"
    report "$(printf '%s' "$j" | jq -r '.active_s')" "$(printf '%s' "$j" | jq -r '.attended_s')" \
        "F2: ... and attended falls back to the active time"
fi
}

sec_f3() {
echo "--- F3: a focus row without a timestamp is never written, and never hides the archive ---"

if ! have jq; then
    skip "F3: timestamp-less focus row" "no jq"
else
    WF3=$(world)
    FT3=$(mktemp -d "$TMP/ft3.XXXXXX")
    cat > "$FT3/tmux" <<FAKETMUX3
#!/bin/sh
case "\${1:-}" in list-clients) printf 'vsc-a\t%%14\n' ;; esac
exit 0
FAKETMUX3
    chmod +x "$FT3/tmux"
    NOPERL3=$(minipath perl)
    # A host with tmux and without perl: epoch_ms is the only perl call on this
    # path, and a row stamped with nothing is worse than no row at all.
    out=$( (sess "$WF3" PATH="$FT3:$NOPERL3" -- --focus-mark in pts/9 >/dev/null) 2>&1 ); rc=$?
    report 0 "$rc" "F3: without perl, --focus-mark still exits 0 (it is a hook)"
    report 0 "$(grep -c . "$WF3/data/focus-log.tsv" 2>/dev/null || echo 0)" \
        "F3: ... and writes no row rather than a row with an empty timestamp"
    # Positive control: the same fixture with perl present does write one.
    sess "$WF3" PATH="$FT3:$PATH" -- --focus-mark in pts/9 >/dev/null 2>&1
    report 1 "$(grep -c . "$WF3/data/focus-log.tsv" 2>/dev/null || echo 0)" \
        "F3: ... while with perl the same call writes exactly one (the control)"

    # The second half: a first row whose timestamp reads as 0 must not license
    # the archive skip. printf %d of an empty field is 0, and 0 is older than
    # any midnight, so the live file would "provably" cover everything.
    WF3b=$(world); mkdir -p "$WF3b/data/archive"
    { printf '\n'
      printf '%s\t%s\ts\tp1\t-\t-\n%s\t%s\te\tp1\t-\t-\n' \
          $(( DAY0 + 3600 )) "$UUID" $(( DAY0 + 3660 )) "$UUID"
    } > "$WF3b/data/turn-log.tsv"
    printf '%s\t%s\ts\tpz\t-\t-\n%s\t%s\te\tpz\t-\t-\n' \
        $(( DAY0 + 7200 )) "$UUID" $(( DAY0 + 7800 )) "$UUID" > "$WF3b/data/archive/turn-log.tsv"
    report 660 "$(sess "$WF3b" SESSION_NOW=$NOON -- time --json | jq -r '.active_s')" \
        "F3: a blank first line does not convince log_srcs that the live file covers the day"
    # Likewise a first row whose first field is empty and whose second is
    # digits: the empty field is the timestamp, not the digits behind it.
    { printf '\t5\tx\n'
      printf '%s\t%s\ts\tp1\t-\t-\n%s\t%s\te\tp1\t-\t-\n' \
          $(( DAY0 + 3600 )) "$UUID" $(( DAY0 + 3660 )) "$UUID"
    } > "$WF3b/data/turn-log.tsv"
    report 660 "$(sess "$WF3b" SESSION_NOW=$NOON -- time --json | jq -r '.active_s')" \
        "F3: ... nor does a first row with an empty timestamp and a numeric second field"
fi
}

sec_f4() {
echo "--- F4: the doctor does not blame the turn log for someone else's failure ---"

if ! have jq; then
    skip "F4: doctor time --json wording" "no jq"
else
    WF4=$(world); mklogin "$WF4" me@example.com; chmod 700 "$WF4/data"
    NOWI=$(date +%s)
    printf '%s\t%s\ts\tp1\t-\t-\n%s\t%s\te\tp1\t-\t-\n' \
        $(( NOWI - 300 )) "$UUID" $(( NOWI - 240 )) "$UUID" > "$WF4/data/turn-log.tsv"
    NOPERL4=$(minipath perl)
    # `time --json` fails here because the day boundary needs perl — nothing to
    # do with the turn log, which has rows and which check 4 reports as ok.
    out=$(doctor19 "$WF4" "$CW" PATH="$NOPERL4:$B19")
    report FAIL "$(dstate "$out" 'time --json')" "F4: a failing time --json is a FAIL, not a pending"
    report no "$(printf '%s' "$out" | grepq 'no turn log to report on' && echo yes || echo no)" \
        "F4: ... and the doctor does not claim there is no turn log over a populated one"
    report ok "$(dstate "$out" 'turn log')" "F4: ... which the turn-log check on the same run calls ok"
fi
}

sec_f5() {
echo "--- F5: a config file nothing can parse is a failure, not an absence ---"

if ! have jq; then
    skip "F5: unparseable config" "no jq"
else
    WF5=$(world); mklogin "$WF5" me@example.com; chmod 700 "$WF5/data"
    printf '{ this is not json\n' > "$WF5/cfg/settings.json"
    out=$(doctor19 "$WF5" "$CW"); rc=$?
    report 1 "$rc" "F5: a settings.json jq cannot parse exits 1"
    report FAIL "$(dstate "$out" settings)" "F5: ... reported as a FAIL on the settings line"
    report no "$(printf '%s' "$out" | grepq -E '^  pending +statusLine +none configured' && echo yes || echo no)" \
        "F5: ... and the statusLine check no longer reads as \"nothing configured yet\""
    report FAIL "$(dstate "$out" auto-resume)" "F5: ... nor auto-resume as \"off\""

    # The sibling misdiagnosis: an unreadable settings.json is not "invalid JSON"
    # (found by the installer suite's unreadable-settings case — the
    # doctor's line leaked into the install output and matched its grep).
    if [ "$(id -u)" = 0 ]; then
        skip "F5: an unreadable settings.json" "root reads mode-000 files"
    else
        WF5c=$(world); mklogin "$WF5c" me@example.com; chmod 700 "$WF5c/data"
        printf '{"model":"opus"}\n' > "$WF5c/cfg/settings.json"
        chmod 000 "$WF5c/cfg/settings.json"
        out=$(doctor19 "$WF5c" "$CW")
        chmod 600 "$WF5c/cfg/settings.json"
        report FAIL "$(dstate "$out" settings)" "F5: an unreadable settings.json is a FAIL"
        report no "$(grep -q 'not valid JSON' <<<"$out" && echo yes || echo no)" "F5: ... not diagnosed as invalid JSON"
        report yes "$(grep -qi 'cannot be read' <<<"$out" && echo yes || echo no)" "F5: ... but as unreadable"
        # The sibling check reading the same file: a settings.json that exists
        # and cannot be read is not one that has not been created yet.
        report FAIL "$(dstate "$out" auto-resume)" "F5: ... and the auto-resume check does not call it absent"
    fi

    # A session.conf that is not valid shell is the same class: the lib sources
    # it, and a syntax error there silently leaves every path at its default.
    WF5b=$(world); mklogin "$WF5b" me@example.com; chmod 700 "$WF5b/data"
    printf 'SESSION_DATA_DIR="${SESSION_DATA_DIR:-/x\n' > "$WF5b/cfg/session.conf"
    out=$(doctor19 "$WF5b" "$CW"); rc=$?
    report 1 "$rc" "F5: a session.conf that is not valid shell exits 1"
    report yes "$(printf '%s' "$out" | grepq -E '^  FAIL +session.conf' && echo yes || echo no)" \
        "F5: ... on its own line"
    # Control: a well-formed conf is not flagged.
    printf 'SESSION_DATA_DIR="${SESSION_DATA_DIR:-%s}"\n' "$WF5b/data" > "$WF5b/cfg/session.conf"
    out=$(doctor19 "$WF5b" "$CW")
    report no "$(printf '%s' "$out" | grepq -E '^  FAIL +session.conf' && echo yes || echo no)" \
        "F5: ... and a well-formed one is not (the control)"
fi
}

sec_doctor_conf() {
echo "--- doctor conf line: the doctor can say that session.conf was ignored, not absent ---"

if ! have jq; then
    skip "doctor conf line: an untrusted session.conf" "no jq"
else
    # The lib skips a conf that is group- or world-writable and says so on the
    # stderr a statusline render discards, so the only symptom left was every
    # path silently on its default — with check 1 reporting "the default under
    # the config dir", which is the truth of that moment and indistinguishable
    # from "no conf exists". This is the one failure the conf gate creates, and
    # the doctor is the tool whose job is naming it. Mode, not permission
    # enforcement, so the case is real as root too.
    WW2=$(world); mklogin "$WW2" me@example.com; chmod 700 "$WW2/data"
    printf 'SESSION_DATA_DIR="${SESSION_DATA_DIR:-%s}"\n' "$WW2/data" > "$WW2/cfg/session.conf"
    chmod 664 "$WW2/cfg/session.conf"
    out=$(doctor19 "$WW2" "$CW"); rc=$?
    report 1 "$rc" "doctor conf line: a conf the lib skips exits 1"
    report FAIL "$(dstate "$out" 'session.conf')" "doctor conf line: ... on the session.conf line"
    report yes "$(grep -q 'mode 664' <<<"$out" && echo yes || echo no)" "doctor conf line: ... naming the mode"

    chmod 600 "$WW2/cfg/session.conf"
    out=$(doctor19 "$WW2" "$CW"); rc=$?
    report 0 "$rc" "doctor conf line: a 600 conf exits 0 (the control)"
    report no "$(grep -qE '^  FAIL +session.conf' <<<"$out" && echo yes || echo no)" \
        "doctor conf line: ... with no session.conf line at all"

    # An unreadable conf is the settings.json misdiagnosis in the other file:
    # `bash -n` cannot open it and reports it as bad shell, which sends the
    # reader to edit a file whose contents are fine.
    if [ "$(id -u)" = 0 ]; then
        skip "doctor conf line: an unreadable session.conf" "root reads mode-000 files"
    else
        chmod 000 "$WW2/cfg/session.conf"
        out=$(doctor19 "$WW2" "$CW"); rc=$?
        chmod 600 "$WW2/cfg/session.conf"
        report 1 "$rc" "doctor conf line: an unreadable conf exits 1"
        report FAIL "$(dstate "$out" 'session.conf')" "doctor conf line: ... on the session.conf line"
        report no "$(grep -q 'not valid shell' <<<"$out" && echo yes || echo no)" \
            "doctor conf line: ... without blaming contents nobody could read"
    fi
fi
}

sec_s6() {
echo "--- S6: hooks without a statusline is a supported install, not a fault ---"

if ! have jq; then
    skip "S6: hooks-only install" "no jq"
else
    WS6=$(world); mklogin "$WS6" me@example.com; chmod 700 "$WS6/data"
    NOWI=$(date +%s)
    printf '%s\t%s\ts\tp1\t-\t-\n%s\t%s\te\tp1\t-\t-\n' \
        $(( NOWI - 300 )) "$UUID" $(( NOWI - 240 )) "$UUID" > "$WS6/data/turn-log.tsv"
    out=$(doctor19 "$WS6" "$CW"); rc=$?
    report 0 "$rc" "S6: an install with the hooks and no statusline exits 0"
    report pending "$(dstate "$out" cache)" "S6: ... with the missing cache pending, not failing"

    # And the FAIL it is scoped to still fires: our statusLine is configured,
    # the rows are arriving, and no cache has appeared.
    jq -n --arg sl "bash $SDIR/statusline.sh" '{statusLine:{type:"command",command:$sl}}' \
        > "$WS6/cfg/settings.json"
    out=$(doctor19 "$WS6" "$CW"); rc=$?
    report 1 "$rc" "S6: with our statusLine configured and still no cache, that is a FAIL"
    report FAIL "$(dstate "$out" cache)" "S6: ... on the cache line"
fi
}

sec_f6() {
echo "--- F6: a large argv does not invert the waiter's ancestor checks ---"

if ! have jq; then
    skip "F6: large argv" "no jq"
else
    # Reproduced through the ps branch, where the fake ps can hand back an argv
    # of any size. Under pipefail, `proc_cmdline | head -1 | grep -q` takes
    # SIGPIPE once the write exceeds the pipe buffer (65536 here) and returns
    # 141 — which reads as "no claude ancestor", and the fail-closed rule then
    # never arms the waiter for the life of the session.
    W17=$(world); mklogin "$W17" me@example.com
    BIGARG=$(awk 'BEGIN{ s=""; for (i=0;i<20000;i++) s = s "yyyyyyyyyy"; print s }')
    PSD6=$(mktemp -d "$TMP/psd6.XXXXXX")
    NOWI=$(date +%s)
    mkcache "$W17" me@example.com 95 10 $(( NOWI + 6 )) $(( NOWI + 8 ))
    mkps "$PSD6" "claude --model sonnet $BIGARG" "bash -l"
    err=$( (printf '%s' "$REW" | psess "$W17" "$PSD6" -- --rewake-waiter >/dev/null) 2>&1 ); rc=$?
    report 2 "$rc" "F6: a claude ancestor with a 200 KB argv still arms the waiter"
    rm -f "$W17/data/sessions/$UUID.rewaiter"

    # The other direction, same mechanism: the -p check must not read as absent.
    NOWI=$(date +%s)
    mkcache "$W17" me@example.com 95 10 $(( NOWI + 3600 )) $(( NOWI + 36000 ))
    # -p near the head: grep -qx exits at its match, and only then does the
    # writer take SIGPIPE. With -p last, grep reads to EOF and the inversion
    # never happens — which is why the first fixture puts the blob after it.
    mkps "$PSD6" "claude -p --model sonnet $BIGARG" "bash -l"
    out=$(printf '%s' "$REW" | psess "$W17" "$PSD6" -- --rewake-waiter 2>&1); rc=$?
    report 0 "$rc" "F6: a \`claude -p\` parent with a 200 KB argv still disarms it"
    report absent "$([ -e "$W17/data/sessions/$UUID.rewaiter" ] && echo present || echo absent)" \
        "F6: ... arming nothing"

    # A -p that is only a substring of another argument is still not a -p.
    NOWI=$(date +%s)
    mkcache "$W17" me@example.com 95 10 $(( NOWI + 6 )) $(( NOWI + 8 ))
    mkps "$PSD6" "claude --model sonnet-p --resume x-p" "bash -l"
    err=$( (printf '%s' "$REW" | psess "$W17" "$PSD6" -- --rewake-waiter >/dev/null) 2>&1 ); rc=$?
    report 2 "$rc" "F6: a -p inside another word does not disarm the waiter (the control)"
    rm -f "$W17/data/sessions/$UUID.rewaiter"
fi
}

sec_f7() {
echo "--- F7: resume --scan does not offer a transcript it could not stat ---"

if ! have jq; then
    skip "F7: scan ordering" "no jq"
else
    WF7=$(world)
    FT7=$(mktemp -d "$TMP/ft7.XXXXXX")
    printf '#!/bin/sh\nexit 0\n' > "$FT7/tmux"; chmod +x "$FT7/tmux"
    D7=$(mktemp -d "$TMP/rd7.XXXXXX")
    SLUG7=$(printf '%s' "$D7" | tr '/.' '--')
    mkdir -p "$WF7/cfg/projects/$SLUG7"
    S7A=aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa
    S7B=bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb
    for s in "$S7A" "$S7B"; do
        printf '{"type":"user","cwd":"%s"}\n' "$D7" > "$WF7/cfg/projects/$SLUG7/$s.jsonl"
    done
    # Older, but still inside --scan's window: a fixture outside it is filtered
    # by find and never reaches the ordering under test.
    touch -t "$(fmt_epoch $(( $(date +%s) - 172800 )) %Y%m%d%H%M)" "$WF7/cfg/projects/$SLUG7/$S7B.jsonl"
    # A stat that refuses exactly one file: the transcript vanishing between
    # find and stat is the real shape, and it cannot be raced deterministically.
    STATSTUB=$(mktemp -d "$TMP/statstub.XXXXXX")
    cat > "$STATSTUB/stat" <<STATEOF
#!/bin/sh
for a in "\$@"; do
  case "\$a" in *"$S7A.jsonl") exit 1 ;; esac
done
exec $(command -v stat) "\$@"
STATEOF
    chmod +x "$STATSTUB/stat"
    out=$(sess "$WF7" PATH="$STATSTUB:$FT7:$PATH" -- resume --scan 999 -n 2>&1)
    report 1 "$(printf '%s' "$out" | grep -c 'would reopen' || true)" \
        "F7: a transcript whose mtime cannot be read is skipped, not offered"
    report yes "$(printf '%s' "$out" | grepq "${S7B%%-*}" && echo yes || echo no)" \
        "F7: ... and the one that can be read is still offered"
    # Control: with a working stat both are offered, newest first.
    out=$(sess "$WF7" PATH="$FT7:$PATH" -- resume --scan 999 -n 2>&1)
    report 2 "$(printf '%s' "$out" | grep -c 'would reopen' || true)" \
        "F7: ... while a working stat offers both (the control)"
    report yes "$(printf '%s' "$out" | awk '/would reopen/ && !n++' | grepq "${S7A%%-*}" && echo yes || echo no)" \
        "F7: ... newest first"
fi
}

sec_s2() {
echo "--- S2: reboot and resume answer -h without tmux ---"

if ! have jq; then
    skip "S2: help without tmux" "no jq"
else
    WS2=$(world)
    printf '{"pid":%d,"sessionId":"%s","name":"n","status":"idle","tmux":"","messagingSocketPath":"","kind":"interactive","cwd":"%s","updatedAt":2}\n' \
        "$$" "$UUID" "$TMP" > "$WS2/cfg/sessions/$$.json"
    NOTMUX2=$(minipath tmux)
    out=$( (sess "$WS2" PATH="$NOTMUX2" -- reboot -h >/dev/null) 2>&1 ); rc=$?
    report 0 "$rc" "S2: reboot -h answers without tmux"
    report yes "$(printf '%s' "$out" | grepq 'Usage: session reboot' && echo yes || echo no)" \
        "S2: ... with its usage"
    out=$( (sess "$WS2" PATH="$NOTMUX2" -- resume -h >/dev/null) 2>&1 ); rc=$?
    report 0 "$rc" "S2: resume -h answers without tmux"

    # A real reboot still refuses, and the reason it gives is now true: the
    # sessions live in the presence registry, not in tmux — what needs tmux is
    # the replay.
    out=$( (sess "$WS2" PATH="$NOTMUX2" -- reboot -y >/dev/null) 2>&1 ); rc=$?
    report 1 "$rc" "S2: a real reboot without tmux still refuses"
    report yes "$(printf '%s' "$out" | grepq 'session resume' && echo yes || echo no)" \
        "S2: ... naming the replay as what needs it"
    report no "$(printf '%s' "$out" | grepq 'live in it' && echo yes || echo no)" \
        "S2: ... and no longer claiming the sessions live in tmux"
fi
}

sec_s3() {
echo "--- S3: the producers write no shell errors to a hook's stderr ---"

if ! have jq; then
    skip "S3: silent producers" "no jq"
else
    NW3=$(mktemp -d "$TMP/nw3.XXXXXX"); mkdir -p "$NW3/cfg"
    err=$( (printf '{"session_id":"%s"}' "$UUID" | sess "$NW3" -- --turn-end >/dev/null) 2>&1 ); rc=$?
    report 0  "$rc"  "S3: a lifecycle mode with no data root exits 0"
    report "" "$err" "S3: ... and writes nothing to stderr"
    err=$( (printf '{"session_id":"%s","prompt_id":"p1"}' "$UUID" | sess "$NW3" -- --hook >/dev/null) 2>&1 ); rc=$?
    report 0  "$rc"  "S3: --hook with no data root exits 0"
    report "" "$err" "S3: ... and writes nothing to stderr (it runs on every prompt)"
fi
}

sec_l1_1() {
echo "--- L1-1: one error path for an unresolvable day ---"

if ! have jq; then
    skip "L1-1: --date diagnosis" "no jq"
else
    WT1=$(world)
    printf '%s\t%s\ts\tp1\t-\t-\n%s\t%s\te\tp1\t-\t-\n' \
        $(( DAY0 + 3600 )) "$UUID" $(( DAY0 + 3660 )) "$UUID" > "$WT1/data/turn-log.tsv"
    NOPERL1=$(minipath perl)
    # The date is fine and perl is missing, but --date carried a second, older
    # refusal that fired first and blamed the date — on the one path a person
    # reaches when auditing a past day.
    out=$( (sess "$WT1" PATH="$NOPERL1" SESSION_NOW=$NOON -- time --date 2026-08-01 >/dev/null) 2>&1 ); rc=$?
    report 2 "$rc" "L1-1: --date on a host that cannot resolve a day exits 2"
    report no "$(printf '%s' "$out" | grepq 'is not a date I can parse' && echo yes || echo no)" \
        "L1-1: ... without blaming a date that is fine"
    report yes "$(printf '%s' "$out" | grepq 'day boundary' && echo yes || echo no)" \
        "L1-1: ... naming the day boundary as what could not be resolved"
    report yes "$(printf '%s' "$out" | grepq -- "--date '2026-08-01'" && echo yes || echo no)" \
        "L1-1: ... and the day it was asked for"
    # Control: the same date on a host that can resolve it is answered.
    report 60 "$(sess "$WT1" SESSION_NOW=$NOON -- time --date "$(fmt_epoch "$DAY0" %F)" --json | jq -r '.active_s')" \
        "L1-1: ... while a resolvable --date still reports (the control)"

    # Free text without GNU date: the lib's refusal names the accepted shapes,
    # and the second line now points at it instead of contradicting it.
    BSDT=$(mktemp -d "$TMP/bsdt.XXXXXX")
    printf '#!/bin/sh\ncase "${1:-}" in -d) exit 1;; esac\nexec %s "$@"\n' "$(command -v date)" > "$BSDT/date"
    chmod +x "$BSDT/date"
    out=$( (sess "$WT1" PATH="$BSDT:$PATH" SESSION_NOW=$NOON -- time --date 'three fridays hence' >/dev/null) 2>&1 )
    report yes "$(printf '%s' "$out" | grepq "YYYY-MM-DD" && echo yes || echo no)" \
        "L1-1: free text without GNU date still names the shapes that are accepted"
    report no "$(printf '%s' "$out" | grepq 'is not a date I can parse' && echo yes || echo no)" \
        "L1-1: ... and is not followed by a vaguer second opinion"

    # Those shapes are --date's, not the lib's. epoch_of takes five and
    # --date takes two of them, so a message written in the lib's vocabulary
    # sent whoever was already wrong to try four spellings this flag rejects —
    # quoting back a string they never typed, because the caller appends
    # " 00:00" before asking. The lib's own message is unchanged for anyone
    # calling epoch_of directly (case 11 pins it).
    out=$( (sess "$WT1" SESSION_NOW=$NOON -- time --date 2026-02-30 >/dev/null) 2>&1 ); rc=$?
    first=$(printf '%s\n' "$out" | sed -n '1p')
    report 2 "$rc" "date refusal: an impossible date exits 2"
    report yes "$(grep -q -- "--date '2026-02-30'" <<<"$first" && echo yes || echo no)" \
        "date refusal: the refusal echoes the string the user typed"
    report no "$(grep -q '00:00' <<<"$out" && echo yes || echo no)" \
        "date refusal: ... never the ' 00:00' the caller built, nor the lib's own shapes"
    report yes "$(grep -q 'YYYY-MM-DD' <<<"$first" && echo yes || echo no)" \
        "date refusal: ... and names the shapes --date accepts"
    report no "$(grep -q -- '+1 day' <<<"$out" && echo yes || echo no)" \
        "date refusal: ... not the internal ones it does not"
    # Control: a date this flag does accept still answers.
    report 60 "$(sess "$WT1" SESSION_NOW=$NOON -- time --date "$(fmt_epoch "$DAY0" %F)" --json | jq -r '.active_s')" \
        "date refusal: ... while a real YYYY-MM-DD still reports (the control)"
fi
}

sec_l1_2() {
echo "--- L1-2: the doctor does not attribute a provenance it cannot know ---"

if ! have jq; then
    skip "L1-2: data-root provenance" "no jq"
else
    WT2=$(world); mklogin "$WT2" me@example.com; chmod 700 "$WT2/data"
    CONFROOT="$TMP/confroot-t2"; mkdir -p "$CONFROOT"; chmod 700 "$CONFROOT"
    printf 'SESSION_DATA_DIR="${SESSION_DATA_DIR:-%s}"\n' "$CONFROOT" > "$WT2/cfg/session.conf"
    # The conf names one root and the environment another. Sourcing the conf
    # sets the variable either way, so after the fact the two are
    # indistinguishable — and the old wording asserted the conf had won while
    # printing the environment's root beside it.
    out=$(doctor19 "$WT2" "$CW" SESSION_DATA_DIR="$WT2/data")
    report yes "$(printf '%s' "$out" | grepq -E "^  ok +data root +$WT2/data " && echo yes || echo no)" \
        "L1-2: the data-root line names the root that actually resolved"
    report no "$(printf '%s' "$out" | grepq 'set by .*session.conf' && echo yes || echo no)" \
        "L1-2: ... without claiming session.conf is what set it"
    report yes "$(printf '%s' "$out" | grepq 'also sets' && echo yes || echo no)" \
        "L1-2: ... while still naming session.conf as a candidate"
    # Control: with no conf at all, the environment is named on its own.
    rm -f "$WT2/cfg/session.conf"
    out=$(doctor19 "$WT2" "$CW" SESSION_DATA_DIR="$WT2/data")
    report yes "$(printf '%s' "$out" | grepq 'from SESSION_DATA_DIR' && echo yes || echo no)" \
        "L1-2: with no conf, the variable is named on its own (the control)"
    report no "$(printf '%s' "$out" | grepq 'also sets' && echo yes || echo no)" \
        "L1-2: ... and no candidate is invented"
fi
}

sec_prologue_cdpath() {
echo "--- prologue: CDPATH and a symlink loop ---"

# The walk runs before anything else in the file, so a wrong answer here picks
# a different lib and every path in the CLI moves with it. The CLI is invoked
# as `<dir>/session` from the clone's parent, whatever the clone is named: a
# bare directory operand is the shape `cd` consults CDPATH for.
DECOY=$(mktemp -d "$TMP/decoy.XXXXXX")
SNAME=${SDIR##*/}
mkdir -p "$DECOY/$SNAME"
( cd "$SDIR/.." && out=$(env -i PATH="$PATH" HOME="$FH" TZ=UTC CDPATH="$DECOY" \
      CLAUDE_CODE_SESSION_ID="$UUID" timeout 30 bash "$SNAME/session" whoami --id 2>&1); rc=$?
  printf '%s\n%s\n' "$rc" "$out" ) > "$TMP/cdpath.out"
report 0 "$(sed -n '1p' "$TMP/cdpath.out")" "prologue: a CDPATH in the environment does not redirect the lib lookup"
report "$UUID" "$(sed -n '2p' "$TMP/cdpath.out")" "prologue: ... and the CLI answers normally"

# The walk is bounded at 40 hops like realpath_of. A chain longer than that is
# refused by the kernel before bash opens the script at all (measured: 45 links
# is ELOOP, and a true loop never reaches the walk), so the bound costs nothing
# a real install could want — what it must not do is break a legal chain.
CHAIN=$(mktemp -d "$TMP/chain.XXXXXX")
prev="$SDIR/session"
for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
    ln -s "$prev" "$CHAIN/link$i"; prev="$CHAIN/link$i"
done
report "$UUID" "$(env -i PATH="$PATH" HOME="$FH" TZ=UTC CLAUDE_CODE_SESSION_ID="$UUID" \
    timeout 30 bash "$prev" whoami --id 2>&1)" \
    "prologue: a 20-link chain to the CLI still finds its lib"
out=$( (timeout 20 bash "$CHAIN/loop" whoami --id >/dev/null) 2>&1 ); rc=$?
report yes "$([ "$rc" != 124 ] && echo yes || echo no)" \
    "prologue: a path that cannot be opened fails fast rather than spinning"

}

# ═══════════════════════════════════════════════════════════════════════════════
# Coverage the port shipped without: tiers that are documented and touched by
# the port, but that no case ever ran. Smoke depth on purpose — these
# assert that each tier produces its shape and its integers, not golden values.
# ═══════════════════════════════════════════════════════════════════════════════

# A session-log row is 21 columns; only a few carry meaning to these readers.
# 1 ts · 2 sid · 3 cumulative $ · 4 5h% · 5 wk% · 6 5h resets_at · 7 wk resets_at
# 8 cumulative api ms · 21 login (the attribution filter).
slog_row() {  # TS SID COST FIVE_PCT WK_PCT FIVE_RESET WK_RESET APIMS LOGIN
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s' "$1" "$2" "$3" "$4" "$5" "$6" "$7" "$8"
    printf '\t-%.0s' 9 10 11 12 13 14 15 16 17 18 19 20
    printf '\t%s\n' "$9"
}

sec_cov_wait() {
echo "--- cov: --wait ---"

if ! have jq; then
    skip "cov: --wait" "no jq"
else
    WCW=$(world); mklogin "$WCW" me@example.com
    NOWI=$(date +%s)
    # A target already in the past: the wait returns at once and says the window
    # it was armed against had already turned over. This is the documented
    # behaviour, and the only way to exercise the block without sleeping.
    mkcache "$WCW" me@example.com 90 20 $(( NOWI - 600 )) $(( NOWI - 6000 ))
    out=$(sess "$WCW" -- --wait 5h); rc=$?
    report 0 "$rc" "cov: --wait 5h with a target already past returns at once"
    report yes "$(printf '%s' "$out" | grepq '5-hour usage window reset' && echo yes || echo no)" \
        "cov: ... naming the window"
    report yes "$(printf '%s' "$out" | grepq 'already past it' && echo yes || echo no)" \
        "cov: ... and saying the snapshot was already past it rather than implying it waited"
    out=$(sess "$WCW" -- --wait week); rc=$?
    report 0 "$rc" "cov: --wait week likewise"
    report yes "$(printf '%s' "$out" | grepq 'weekly usage window reset' && echo yes || echo no)" \
        "cov: ... naming the weekly window"

    # No reset timestamp at all: there is nothing to wait for, and guessing
    # would block for a day.
    mkcache "$WCW" me@example.com 90 20 0 0
    out=$( (sess "$WCW" -- --wait 5h >/dev/null) 2>&1 ); rc=$?
    report 1 "$rc" "cov: --wait with no reset timestamp in the cache refuses"
    report yes "$(printf '%s' "$out" | grepq 'cannot wait' && echo yes || echo no)" \
        "cov: ... saying so"
fi
}

sec_cov_usage() {
echo "--- cov: usage attribution ---"

if ! have jq; then
    skip "cov: usage" "no jq"
else
    WCU=$(world); mklogin "$WCU" me@example.com
    NOWI=$(date +%s); FR=$(( NOWI + 600 )); WR=$(( NOWI + 6000 ))
    mkcache "$WCU" me@example.com 50 20 "$FR" "$WR"
    { slog_row $(( NOWI - 300 )) "$UUID"  1.0 10 5 "$FR" "$WR" 1000 me@example.com
      slog_row $(( NOWI - 100 )) "$UUID"  3.0 30 9 "$FR" "$WR" 2000 me@example.com
      slog_row $(( NOWI - 200 )) "$UUID2" 4.0 20 7 "$FR" "$WR" 1500 me@example.com
      slog_row $(( NOWI - 150 )) "$UUID2" 5.0 25 8 "$FR" "$WR" 1800 me@example.com
      slog_row $(( NOWI - 120 )) "$UUID2" 9.0 26 8 "$FR" "$WR" 1900 other@example.com
      # A login whose name contains the invoking one: a different account, so
      # neither its spend nor its higher %s (which would raise the baseline)
      # may count, which a substring match on column 21 would let through.
      slog_row $(( NOWI - 250 )) 44444444-4444-4444-4444-444444444444 100.0 45 15 "$FR" "$WR" 1000 me@example.com+team
      slog_row $(( NOWI - 50 ))  44444444-4444-4444-4444-444444444444 150.0 46 16 "$FR" "$WR" 2000 me@example.com+team
    } > "$WCU/data/session-log.tsv"

    j=$(sess "$WCU" -- usage --json); rc=$?
    report 0 "$rc" "cov: usage --json exits 0"
    report "me@example.com" "$(printf '%s' "$j" | jq -r '.account')" "cov: ... keyed by the invoking login"
    report "$UUID" "$(printf '%s' "$j" | jq -r '.id')" "cov: ... for the invoking session"
    report true "$(printf '%s' "$j" | jq -r '.five_hour.tracked_usd == 2')" \
        "cov: ... counting this session's in-window cost deltas"
    report true "$(printf '%s' "$j" | jq -r '.five_hour.tracked_total_usd == 3')" \
        "cov: ... against the tracked total, which excludes the other logins' rows"
    # 50% live less the 30% baseline (the max over the first 5 minutes of
    # coverage), times this session's 2 of the 3 tracked dollars.
    report 13.3 "$(printf '%s' "$j" | jq -r '.five_hour.est_pct_of_limit')" \
        "cov: ... with an estimated share from this login's baseline alone"

    a=$(sess "$WCU" -- usage --all --json); rc=$?
    report 0 "$rc" "cov: usage --all --json exits 0"
    report 2 "$(printf '%s' "$a" | jq -r '.sessions|length')" \
        "cov: ... one row per tracked session of this login, and only this login"
    report "true" "$(printf '%s' "$a" | jq -r --arg s "$UUID" '.sessions[]|select(.id==$s)|.current')" \
        "cov: ... marking the invoking one"
    report 0 "$(printf '%s' "$a" | grep -c 'ro''ost' || true)" "cov: ... and naming no host path"

    out=$(sess "$WCU" -- usage); rc=$?
    report 0 "$rc" "cov: the text rendering exits 0"
    report yes "$(printf '%s' "$out" | grepq "$UUID" && echo yes || echo no)" "cov: ... naming the session"
    out=$(sess "$WCU" -- usage --all); rc=$?
    report 0 "$rc" "cov: usage --all exits 0"
    report yes "$(printf '%s' "$out" | grepq 'tracked' && echo yes || echo no)" "cov: ... with the tracked totals row"

    # A log with rows, none of them this login's: nothing tracked, which is
    # not the same as no log at all.
    slog_row $(( NOWI - 120 )) "$UUID2" 9.0 26 8 "$FR" "$WR" 1900 other@example.com > "$WCU/data/session-log.tsv"
    j=$(sess "$WCU" -- usage --json); rc=$?
    report "0 true" "$rc $(printf '%s' "$j" | jq -r '.five_hour.tracked_total_usd == 0')" \
        "cov: a log holding only other logins' rows tracks nothing for this one, and says so with exit 0"
fi
}

sec_cov_usage_two_logins() {
echo "--- cov: usage attribution for a session that spent on two logins ---"

if ! have jq; then
    skip "cov: usage two logins" "no jq"
else
    # One session, one process (its clock only grows), the login column
    # alternating a, b, a: the rows both a borrowed round trip and an ordinary
    # `session account use` swap leave. Each cost delta belongs to the login on
    # the row that carries it, so the 2.0 between the first two rows is b's and
    # the 3.0 after is a's. Matching rows into a stream per login instead would
    # hand b's stretch to a's next row.
    NOWI=$(date +%s); FR=$(( NOWI + 600 )); WR=$(( NOWI + 6000 ))
    WCL=$(world); mklogin "$WCL" a@example.com
    mkcache "$WCL" a@example.com 50 20 "$FR" "$WR"
    { slog_row $(( NOWI - 300 )) "$UUID" 1.0 10 5 "$FR" "$WR" 1000 a@example.com
      slog_row $(( NOWI - 200 )) "$UUID" 3.0 30 9 "$FR" "$WR" 2000 b@example.com
      slog_row $(( NOWI - 100 )) "$UUID" 6.0 40 9 "$FR" "$WR" 3000 a@example.com
    } > "$WCL/data/session-log.tsv"
    j=$(sess "$WCL" -- usage --json); rc=$?
    report 0 "$rc" "cov: usage --json for a session that spent on two logins exits 0"
    report true "$(printf '%s' "$j" | jq -r '.five_hour.tracked_usd == 3')" \
        "cov: ... credits login a only the delta its own row carries"
    report true "$(printf '%s' "$j" | jq -r '.five_hour.tracked_total_usd == 3')" \
        "cov: ... and a's tracked total agrees"
    report true "$(printf '%s' "$j" | jq -r '.seven_day.tracked_usd == 3')" \
        "cov: ... and in the weekly window too"

    WCM=$(world); mklogin "$WCM" b@example.com
    mkcache "$WCM" b@example.com 50 20 "$FR" "$WR"
    cp "$WCL/data/session-log.tsv" "$WCM/data/session-log.tsv"
    j=$(sess "$WCM" -- usage --json); rc=$?
    report 0 "$rc" "cov: ... the same log read as login b exits 0"
    report true "$(printf '%s' "$j" | jq -r '.five_hour.tracked_usd == 2')" \
        "cov: ... credits login b the stretch its own row carries"
    report true "$(printf '%s' "$j" | jq -r '.seven_day.tracked_usd == 2')" \
        "cov: ... and in the weekly window too"
fi
}

sec_cov_usage2() {
echo "--- cov: usage attribution with two processes on one session id ---"

if ! have jq; then
    skip "cov: usage two processes" "no jq"
else
    # A `--resume` started beside the live original: two processes render under
    # one session id, each with its own cumulative cost, and both log every
    # render. Column 8 is each process's cumulative wall clock. The original
    # (clock ~100000 ms, cost 40 → 40.5 → 41) and the newcomer (clock ~1000 ms,
    # cost 0 → 0.2 → 0.4) interleave; the real in-window spend is 1.0 + 0.4 =
    # 1.4. A delta taken per sid instead of per process would book 40 + 40 +
    # 40.3 + ... of alternations — the shape that once reported $617,590 for one
    # session.
    WCP=$(world); mklogin "$WCP" me@example.com
    NOWI=$(date +%s); FR=$(( NOWI + 600 )); WR=$(( NOWI + 6000 ))
    mkcache "$WCP" me@example.com 50 20 "$FR" "$WR"
    { slog_row $(( NOWI - 300 )) "$UUID" 40.0 10 5 "$FR" "$WR" 100000 me@example.com
      slog_row $(( NOWI - 290 )) "$UUID"  0.0 10 5 "$FR" "$WR"   1000 me@example.com
      slog_row $(( NOWI - 280 )) "$UUID" 40.5 10 5 "$FR" "$WR" 110000 me@example.com
      slog_row $(( NOWI - 270 )) "$UUID"  0.2 10 5 "$FR" "$WR"   2000 me@example.com
      slog_row $(( NOWI - 260 )) "$UUID" 41.0 10 5 "$FR" "$WR" 120000 me@example.com
      slog_row $(( NOWI - 250 )) "$UUID"  0.4 10 5 "$FR" "$WR"   3000 me@example.com
    } > "$WCP/data/session-log.tsv"
    j=$(sess "$WCP" -- usage --json); rc=$?
    report 0 "$rc" "cov: usage --json with two processes on one sid exits 0"
    report true "$(printf '%s' "$j" | jq -r '.five_hour.tracked_usd == 1.4')" \
        "cov: ... counting each process's own growth (1.0 + 0.4), never the alternation between them"
    report true "$(printf '%s' "$j" | jq -r '.five_hour.tracked_total_usd == 1.4')" \
        "cov: ... and the tracked total agrees"
    # Rows from the older schema carry no clock: they fall into one stream, which
    # is the per-sid rule they were logged under.
    { slog_row $(( NOWI - 300 )) "$UUID" 1.0 10 5 "$FR" "$WR" "" me@example.com
      slog_row $(( NOWI - 200 )) "$UUID" 3.0 10 5 "$FR" "$WR" "" me@example.com
    } > "$WCP/data/session-log.tsv"
    j=$(sess "$WCP" -- usage --json)
    report true "$(printf '%s' "$j" | jq -r '.five_hour.tracked_usd == 2')" \
        "cov: ... rows without a clock still sum as one stream"
fi
}

sec_cov_time_all() {
echo "--- cov: time --all, --spans, and the rows nothing read back ---"

if ! have jq; then
    skip "cov: time --all/--spans" "no jq"
else
    WCT=$(world)
    # A turn carrying every intra-turn event the lifecycle dispatcher writes:
    # a subagent pair and a permission prompt. Case 2 writes these rows; until
    # now nothing checked that `session time` reads them back.
    printf '%s\t%s\ts\tp1\t-\t-\n%s\t%s\ta\tp1\texplore\tag1\n%s\t%s\tz\tp1\texplore\tag1\n%s\t%s\tp\tp1\t-\t-\n%s\t%s\te\tp1\t-\t-\n' \
        $(( DAY0 + 3600 )) "$UUID" $(( DAY0 + 3620 )) "$UUID" $(( DAY0 + 3680 )) "$UUID" \
        $(( DAY0 + 3700 )) "$UUID" $(( DAY0 + 3900 )) "$UUID" > "$WCT/data/turn-log.tsv"
    printf '%s\t%s\ts\tq1\t-\t-\n%s\t%s\te\tq1\t-\t-\n' \
        $(( DAY0 + 5000 )) "$UUID2" $(( DAY0 + 5100 )) "$UUID2" >> "$WCT/data/turn-log.tsv"
    printf '%s.000\tin\tpts/9\tvsc-a\t%%14\t%s\n%s.000\tout\tpts/9\tvsc-a\t%%14\t%s\n' \
        $(( DAY0 + 3600 )) "$UUID" $(( DAY0 + 3800 )) "$UUID" > "$WCT/data/focus-log.tsv"

    j=$(sess "$WCT" SESSION_NOW=$NOON SESSION_ATTEND_GRACE=600 -- time --json)
    report 1   "$(printf '%s' "$j" | jq -r '.subagents')" "cov: a subagent start/stop pair is counted"
    report 60  "$(printf '%s' "$j" | jq -r '.waits_s')"   "cov: ... and its duration summed"
    report 1   "$(printf '%s' "$j" | jq -r '.prompts')"   "cov: a permission prompt is counted"
    report 300 "$(printf '%s' "$j" | jq -r '.active_s')"  "cov: ... without any of them ending the turn"

    out=$(sess "$WCT" SESSION_NOW=$NOON SESSION_ATTEND_GRACE=600 -- time --all); rc=$?
    report 0 "$rc" "cov: time --all exits 0"
    report 2 "$(printf '%s' "$out" | grep -cE '^  [0-9a-f]{8} ' || true)" \
        "cov: ... one row per session with turns today"
    report yes "$(printf '%s' "$out" | grepq '^  you ' && echo yes || echo no)" \
        "cov: ... plus the wall-clock union row"

    out=$(sess "$WCT" SESSION_NOW=$NOON SESSION_ATTEND_GRACE=600 -- time --spans); rc=$?
    report 0 "$rc" "cov: time --spans exits 0"
    report "$UUID	$(( DAY0 + 3600 )).000	$(( DAY0 + 3800 )).000" \
        "$(printf '%s' "$out" | awk 'NR==1{printf "%s\t%s\t%s", $1, $2, $3}')" \
        "cov: ... printing the attended interval as sid, start, end"

    # A session with focus but no turns today still gets a row in --all.
    printf '%s.000\tin\tpts/12\tvsc-b\t%%15\t%s\n%s.000\tout\tpts/12\tvsc-b\t%%15\t%s\n' \
        $(( DAY0 + 6000 )) 33333333-3333-3333-3333-333333333333 \
        $(( DAY0 + 6100 )) 33333333-3333-3333-3333-333333333333 >> "$WCT/data/focus-log.tsv"
    out=$(sess "$WCT" SESSION_NOW=$NOON SESSION_ATTEND_GRACE=600 -- time --all)
    report yes "$(printf '%s' "$out" | grepq '^  33333333 ' && echo yes || echo no)" \
        "cov: an attended-only session still gets a row"
fi
}

sec_cov_interrupted() {
echo "--- cov: an interrupted turn is credited to its last evidence ---"

if ! have jq; then
    skip "cov: g evidence" "no jq"
else
    WCG=$(world)
    # An unpaired start: no Stop hook fires on an interrupt, so the turn never
    # closes. The recovery credits it up to the last statusline sample whose
    # cumulative API duration grew — proof the model was still producing.
    printf '%s\t%s\ts\tp1\t-\t-\n' $(( DAY0 + 3600 )) "$UUID" > "$WCG/data/turn-log.tsv"
    j=$(sess "$WCG" SESSION_NOW=$NOON -- time --json)
    report 0 "$(printf '%s' "$j" | jq -r '.active_s')" \
        "cov: an unpaired start with no evidence beside it credits nothing"

    { slog_row $(( DAY0 + 3650 )) "$UUID" 1.0 10 5 0 0 100 me@example.com
      slog_row $(( DAY0 + 3700 )) "$UUID" 2.0 10 5 0 0 200 me@example.com
      slog_row $(( DAY0 + 3800 )) "$UUID" 3.0 10 5 0 0 300 me@example.com
    } > "$WCG/data/session-log.tsv"
    j=$(sess "$WCG" SESSION_NOW=$NOON -- time --json)
    report 200 "$(printf '%s' "$j" | jq -r '.active_s')" \
        "cov: a growing API duration is evidence, and the turn is credited to the last one"
    report 0 "$(printf '%s' "$j" | jq -r '.turns')" "cov: ... while still counting as no closed turn"

    # A sample whose cumulative duration did NOT grow is not evidence.
    { slog_row $(( DAY0 + 3650 )) "$UUID" 1.0 10 5 0 0 100 me@example.com
      slog_row $(( DAY0 + 3900 )) "$UUID" 2.0 10 5 0 0 100 me@example.com
    } > "$WCG/data/session-log.tsv"
    report 0 "$(sess "$WCG" SESSION_NOW=$NOON -- time --json | jq -r '.active_s')" \
        "cov: ... and a flat one is not (the control)"
fi
}

sec_time_sample_baseline() {
echo "--- time: an interrupted turn's evidence is compared against the session's earlier samples ---"

if ! have jq; then
    skip "time: sample baseline" "no jq"
else
    # The first sample inside the day is compared with the session's last
    # earlier sample, however long before: the log is never read from the day's
    # midnight alone.
    WTB=$(world)
    printf '%s\t%s\ts\tp1\t-\t-\n' $(( DAY0 + 3600 )) "$UUID" > "$WTB/data/turn-log.tsv"
    { slog_row $(( DAY0 - 3 * 86400 )) "$UUID" 1.0 10 5 0 0 100 me@example.com
      slog_row $(( DAY0 + 3700 )) "$UUID" 2.0 10 5 0 0 150 me@example.com
    } > "$WTB/data/session-log.tsv"
    report 100 "$(sess "$WTB" SESSION_NOW=$NOON -- time --json | jq -r '.active_s')" \
        "time: a sample days before the day is the baseline, and growth against it is evidence"
    { slog_row $(( DAY0 - 3 * 86400 )) "$UUID" 1.0 10 5 0 0 300 me@example.com
      slog_row $(( DAY0 + 3700 )) "$UUID" 2.0 10 5 0 0 150 me@example.com
    } > "$WTB/data/session-log.tsv"
    report 0 "$(sess "$WTB" SESSION_NOW=$NOON -- time --json | jq -r '.active_s')" \
        "time: ... and a smaller cumulative figure than that baseline is not (the control)"

    # Another session's samples are a baseline for that session only.
    { slog_row $(( DAY0 - 3 * 86400 )) "$UUID" 1.0 10 5 0 0 100 me@example.com
      slog_row $(( DAY0 - 3 * 86400 )) "$UUID2" 1.0 10 5 0 0 900 me@example.com
      slog_row $(( DAY0 + 3700 )) "$UUID2" 2.0 10 5 0 0 950 me@example.com
      slog_row $(( DAY0 + 3800 )) "$UUID" 2.0 10 5 0 0 150 me@example.com
    } > "$WTB/data/session-log.tsv"
    j=$(sess "$WTB" SESSION_NOW=$NOON -- time --json)
    report 200 "$(printf '%s' "$j" | jq -r '.active_s')" \
        "time: a session's baseline is its own samples, whatever the others log"
    report 1 "$(sess "$WTB" SESSION_NOW=$NOON -- time --all | grep -cE '^  [0-9a-f]{8} ')" \
        "time: a session that only logs samples, with no turn, gets no row"

    # Of several samples before the day, the latest is the baseline (not the
    # first, not the largest), and a tie in the second is decided by the line.
    WTS2=$(world)
    printf '%s\t%s\ts\tp1\t-\t-\n' $(( DAY0 + 3600 )) "$UUID" > "$WTS2/data/turn-log.tsv"
    { slog_row $(( DAY0 - 2 * 86400 )) "$UUID" 1.0 10 5 0 0 300 me@example.com
      slog_row $(( DAY0 - 86400 )) "$UUID" 1.0 10 5 0 0 100 me@example.com
      slog_row $(( DAY0 + 3700 )) "$UUID" 2.0 10 5 0 0 200 me@example.com
    } > "$WTS2/data/session-log.tsv"
    report 100 "$(sess "$WTS2" SESSION_NOW=$NOON -- time --json | jq -r '.active_s')" \
        "time: of several earlier samples the latest is the baseline, not the first"
    { slog_row $(( DAY0 - 100 )) "$UUID" 1.0 10 5 0 0 100 me@example.com
      slog_row $(( DAY0 - 100 )) "$UUID" 1.0 10 5 0 0 300 me@example.com
      slog_row $(( DAY0 + 3700 )) "$UUID" 2.0 10 5 0 0 200 me@example.com
    } > "$WTS2/data/session-log.tsv"
    report 0 "$(sess "$WTS2" SESSION_NOW=$NOON -- time --json | jq -r '.active_s')" \
        "time: ... and of two in one second the one that sorts last (api 300 after api 100), so 200 is no growth"

    # A row of fewer than 8 fields has no cumulative figure: it is neither a
    # sample to compare nor a baseline, inside the day or before it.
    printf '%s\t%s\t5.0\n' $(( DAY0 + 3650 )) "$UUID" > "$TMP/slog-short"
    { slog_row $(( DAY0 - 86400 )) "$UUID" 1.0 10 5 0 0 100 me@example.com
      cat "$TMP/slog-short"
      slog_row $(( DAY0 + 3700 )) "$UUID" 2.0 10 5 0 0 200 me@example.com
    } > "$WTS2/data/session-log.tsv"
    report 100 "$(sess "$WTS2" SESSION_NOW=$NOON -- time --json | jq -r '.active_s')" \
        "time: a short row inside the day is not a sample (growth is still measured from the real one before it)"
    printf '%s\t%s\t5.0\n' $(( DAY0 - 3600 )) "$UUID" > "$TMP/slog-short"
    { slog_row $(( DAY0 - 86400 )) "$UUID" 1.0 10 5 0 0 100 me@example.com
      cat "$TMP/slog-short"
      slog_row $(( DAY0 + 3700 )) "$UUID" 2.0 10 5 0 0 200 me@example.com
    } > "$WTS2/data/session-log.tsv"
    report 100 "$(sess "$WTS2" SESSION_NOW=$NOON -- time --json | jq -r '.active_s')" \
        "time: ... and a short row after the baseline does not replace it"
    # Nor is it an event of the session: the last-event column reads the turn
    # log's rows only.
    printf '%s\t%s\ts\tp1\t-\t-\n%s\t%s\te\tp1\t-\t-\n' \
        $(( DAY0 + 3600 )) "$UUID" $(( DAY0 + 3660 )) "$UUID" > "$WTS2/data/turn-log.tsv"
    printf '%s\t%s\t5.0\n' $(( DAY0 + 9000 )) "$UUID" > "$WTS2/data/session-log.tsv"
    report 01:01 "$(sess "$WTS2" SESSION_NOW=$NOON -- time --all | awk -v p="${UUID%%-*}" '$1==p { print $NF }')" \
        "time: ... and a short row inside the day does not move the session's last event"

    # The baseline may be in the archive: a live log that starts inside the day
    # does not cover it.
    WTA=$(world); mkdir -p "$WTA/data/archive"
    printf '%s\t%s\ts\tp1\t-\t-\n' $(( DAY0 + 3600 )) "$UUID" > "$WTA/data/turn-log.tsv"
    slog_row $(( DAY0 - 5 * 86400 )) "$UUID" 1.0 10 5 0 0 100 me@example.com > "$WTA/data/archive/session-log.tsv"
    slog_row $(( DAY0 + 3700 )) "$UUID" 2.0 10 5 0 0 150 me@example.com > "$WTA/data/session-log.tsv"
    report 100 "$(sess "$WTA" SESSION_NOW=$NOON -- time --json | jq -r '.active_s')" \
        "time: a baseline in the archive counts when the live log starts inside the day"
    slog_row $(( DAY0 - 5 * 86400 )) "$UUID" 1.0 10 5 0 0 300 me@example.com > "$WTA/data/archive/session-log.tsv"
    report 0 "$(sess "$WTA" SESSION_NOW=$NOON -- time --json | jq -r '.active_s')" \
        "time: ... and a larger archived figure leaves the day's sample as no evidence (the control)"

    # Two samples with one timestamp are taken in the byte order of their
    # lines, not the order they were appended in.
    WTT=$(world)
    printf '%s\t%s\ts\tp1\t-\t-\n' $(( DAY0 + 3600 )) "$UUID" > "$WTT/data/turn-log.tsv"
    { slog_row $(( DAY0 - 86400 )) "$UUID" 1.0 10 5 0 0 250 me@example.com
      slog_row $(( DAY0 + 3700 )) "$UUID" 2.0 10 5 0 0 200 me@example.com
      slog_row $(( DAY0 + 3700 )) "$UUID" 2.0 10 5 0 0 100 me@example.com
    } > "$WTT/data/session-log.tsv"
    report 100 "$(sess "$WTT" SESSION_NOW=$NOON -- time --json | jq -r '.active_s')" \
        "time: samples of one second are read in line order (100 then 200 grows; appended 200 then 100 would not)"

    # Likewise a start and an end of one second: the end's line sorts first, so
    # it finds no open turn and the start stays open.
    WTE=$(world)
    printf '%s\t%s\ts\tp1\t-\t-\n%s\t%s\te\tp1\t-\t-\n' \
        $(( DAY0 + 3600 )) "$UUID" $(( DAY0 + 3600 )) "$UUID" > "$WTE/data/turn-log.tsv"
    j=$(sess "$WTE" SESSION_NOW=$NOON -- time --json)
    report 0 "$(printf '%s' "$j" | jq -r '.turns')" \
        "time: a start and an end of one second pair in line order, so the end finds no open turn"
    report 39600 "$(printf '%s' "$j" | jq -r '.open_turn_s')" \
        "time: ... and the start stays open"
fi
}

sec_time_scratch() {
echo "--- time: the scratch it works in ---"

if ! have jq; then
    skip "time: scratch" "no jq"
else
    # Nothing is left in TMPDIR after a read, with a focus log or without one,
    # and a TMPDIR that cannot hold its scratch is refused by name before any
    # figure is printed.
    WTS=$(world); mkdir -p "$WTS/scratch"
    printf '%s\t%s\ts\tp1\t-\t-\n%s\t%s\te\tp1\t-\t-\n' \
        $(( DAY0 + 3600 )) "$UUID" $(( DAY0 + 3660 )) "$UUID" > "$WTS/data/turn-log.tsv"
    sess "$WTS" TMPDIR="$WTS/scratch" SESSION_NOW=$NOON -- time --all >/dev/null
    report "" "$(ls -A "$WTS/scratch")" "time: no scratch is left behind (no focus log)"
    printf '%s.000\tin\tpts/9\tvsc-a\t%%14\t%s\n%s.000\tout\tpts/9\tvsc-a\t%%14\t%s\n' \
        $(( DAY0 + 3600 )) "$UUID" $(( DAY0 + 3800 )) "$UUID" > "$WTS/data/focus-log.tsv"
    sess "$WTS" TMPDIR="$WTS/scratch" SESSION_NOW=$NOON -- time --json >/dev/null
    report "" "$(ls -A "$WTS/scratch")" "time: ... nor with a focus log"
    : > "$WTS/blocker"
    for form in --json --all --spans; do
        out=$(sess "$WTS" TMPDIR="$WTS/blocker/x" SESSION_NOW=$NOON -- time $form 2>&1); rc=$?
        report "1 yes" "$rc $(printf '%s' "$out" | grep -q 'cannot write under' && echo yes || echo no)" \
            "time: $form where TMPDIR cannot hold the scratch exits 1 and says so"
    done
    rm -f "$WTS/data/focus-log.tsv"
    out=$(sess "$WTS" TMPDIR="$WTS/blocker/x" SESSION_NOW=$NOON -- time --json 2>&1); rc=$?
    report 1 "$rc" "time: ... also without a focus log"
fi
}

sec_cov_lookup() {
echo "--- cov: the cross-session lookup's transcript fallback ---"

if ! have jq; then
    skip "cov: lookup slow path" "no jq"
else
    WCL=$(world)
    # No usage snapshot for this id, so the lookup falls through to the
    # transcript store — the path whose find the port rewrote off -printf.
    mkdir -p "$WCL/cfg/projects/-w-x"
    printf '{"type":"ai-title","aiTitle":"Routing evaluation"}\n' \
        > "$WCL/cfg/projects/-w-x/$UUID2.jsonl"
    report "Routing evaluation" "$(sess "$WCL" -- name "$UUID2")" \
        "cov: session name falls back to the transcript store when no snapshot matches"
    report "Routing evaluation" "$(sess "$WCL" -- name "${UUID2%%-*}")" \
        "cov: ... by id prefix too"
    report 1 "$( (sess "$WCL" -- name 00000000 >/dev/null 2>&1); echo $? )" \
        "cov: ... and still exits 1 when the store has no such id (the control)"

    # The title query's fallback is an index over the store, not a rescan: it
    # is built on the first query, refreshed only for transcripts modified
    # since, and served as-is for the rest.
    IDX="$WCL/data/title-index.tsv"
    report "$UUID2" "$(sess "$WCL" -- id 'routing eval' 2>/dev/null)" \
        "cov: session id resolves a title through the transcript store"
    report present "$([ -s "$IDX" ] && echo present || echo absent)" \
        "cov: ... which builds the title index under the data root"
    # /rename after the auto-title: custom wins, as it does for whoami/name.
    printf '{"type":"custom-title","customTitle":"Judge routing","sessionId":"%s"}\n' "$UUID2" \
        >> "$WCL/cfg/projects/-w-x/$UUID2.jsonl"
    report "$UUID2" "$(sess "$WCL" -- id 'judge routing' 2>/dev/null)" \
        "cov: a transcript modified since the index was built is re-read"
    report 1 "$( (sess "$WCL" -- id 'routing eval' >/dev/null 2>&1); echo $? )" \
        "cov: ... and its custom title replaces the auto-title for id queries too"
    # A title entry glued to the previous record on one line (seen once in a
    # real store): the title is still found.
    UUID3=3e000000-0000-0000-0000-000000000000
    printf '{"type":"assistant","message":{"content":[{"type":"text","text":"hi"}]}}{"type":"ai-title","aiTitle":"Concatenated entry","sessionId":"%s"}\n' "$UUID3" \
        > "$WCL/cfg/projects/-w-x/$UUID3.jsonl"
    report "$UUID3" "$(sess "$WCL" -- id 'concatenated' 2>/dev/null)" \
        "cov: a title entry sharing its line with the previous record is still indexed"
    # Same content rewritten under the OLD mtime: the index answers, the
    # transcript is not re-read — the property that makes the query cheap.
    touch -r "$WCL/cfg/projects/-w-x/$UUID3.jsonl" "$TMP/tidx-ref"
    printf '{"type":"ai-title","aiTitle":"Rewritten quietly","sessionId":"%s"}\n' "$UUID3" \
        > "$WCL/cfg/projects/-w-x/$UUID3.jsonl"
    touch -r "$TMP/tidx-ref" "$WCL/cfg/projects/-w-x/$UUID3.jsonl"
    report "$UUID3" "$(sess "$WCL" -- id 'concatenated' 2>/dev/null)" \
        "cov: a transcript whose mtime has not moved is served from the index, not re-read"
    rm -f "$WCL/cfg/projects/-w-x/$UUID3.jsonl"
    report 1 "$( (sess "$WCL" -- id 'concatenated' >/dev/null 2>&1); echo $? )" \
        "cov: a transcript that is gone drops out of the index"
    # A backslash in a title (a pasted path) is matched by typing it: the
    # index stores the title raw and the query is not escape-processed.
    printf '{"type":"custom-title","customTitle":"Fix C:\\\\Users\\\\path bug","sessionId":"%s"}\n' "$UUID3" \
        > "$WCL/cfg/projects/-w-x/$UUID3.jsonl"
    report "$UUID3" "$(sess "$WCL" -- id 'C:\Users\path' 2>/dev/null)" \
        "cov: a backslash in a title is matched by a query containing it"
    # A store with no titled transcript yet: the empty index it builds is the
    # answer, not a reason to scan the store again on every query.
    WCE=$(world); mkdir -p "$WCE/cfg/projects/-w-y"
    printf '{"type":"user","message":"hi"}\n' > "$WCE/cfg/projects/-w-y/$UUID3.jsonl"
    sess "$WCE" -- id 'anything' >/dev/null 2>&1
    report present "$([ -f "$WCE/data/title-index.tsv" ] && echo present || echo absent)" \
        "cov: a store with no titled transcript still writes its (empty) index"
    report 0 "$(sess "$WCE" -- id 'anything' 2>&1 >/dev/null | grep -c 'building the title index')" \
        "cov: ... and the next query does not rebuild it"
fi
}

sec_cov_shared_projects() {
echo "--- cov: two config dirs sharing one transcript store through a symlinked projects ---"

if ! have jq; then
    skip "cov: title_index_through_linked_projects" "no jq"
else
    # A second config dir whose projects (and sessions) are symlinks to the first
    # one's, both on one data root. find does not follow a symlink it is handed
    # as its starting point unless the path ends in a slash, so a store reached
    # through one read as empty, and the refresh dropped every row of the shared
    # index.
    WLP=$(world); mkdir -p "$WLP/cfg/projects/-w-x" "$WLP/cfgB"
    LPA=a0000000-0000-0000-0000-00000000000a
    LPB=b0000000-0000-0000-0000-00000000000b
    printf '{"type":"ai-title","aiTitle":"Linked store alpha"}\n' > "$WLP/cfg/projects/-w-x/$LPA.jsonl"
    printf '{"type":"ai-title","aiTitle":"Linked store beta"}\n'  > "$WLP/cfg/projects/-w-x/$LPB.jsonl"
    ln -s "$WLP/cfg/projects" "$WLP/cfgB/projects"
    ln -s "$WLP/cfg/sessions" "$WLP/cfgB/sessions"
    LPIDX="$WLP/data/title-index.tsv"
    lp_rows() { wc -l < "$LPIDX" | tr -d ' '; }

    report "$LPA" "$(sess "$WLP" -- id 'store alpha' 2>"$TMP/lp-err")" \
        "title_index_through_linked_projects: the real config dir resolves a title"
    report 2 "$(lp_rows)" "title_index_through_linked_projects: ... and indexes both transcripts"
    report "$LPB" "$(sess "$WLP" CLAUDE_CONFIG_DIR="$WLP/cfgB" -- id 'store beta' 2>"$TMP/lp-err")" \
        "title_index_through_linked_projects: a config dir whose projects is a symlink resolves a title"
    report 2 "$(lp_rows)" "title_index_through_linked_projects: ... and the shared index keeps its rows"
    report "$LPA" "$(sess "$WLP" -- id 'store alpha' 2>"$TMP/lp-err")" \
        "title_index_through_linked_projects: the real config dir still resolves its title afterwards"

    # The other walks of the store: a title written after the index was built
    # (the refresh's -newer pass), a lookup by id prefix, and a resume scan.
    printf '{"type":"custom-title","customTitle":"Linked store gamma","sessionId":"%s"}\n' "$LPB" \
        >> "$WLP/cfg/projects/-w-x/$LPB.jsonl"
    report "$LPB" "$(sess "$WLP" CLAUDE_CONFIG_DIR="$WLP/cfgB" -- id 'store gamma' 2>"$TMP/lp-err")" \
        "title_index_through_linked_projects: a title written since the index was built is re-read through the link"
    report "Linked store gamma" "$(sess "$WLP" CLAUDE_CONFIG_DIR="$WLP/cfgB" -- name "${LPB%%-*}" 2>"$TMP/lp-err")" \
        "title_index_through_linked_projects: session name finds a transcript by id prefix through the link"
    LPD=$(mktemp -d "$TMP/lpd.XXXXXX")
    LPC=c0000000-0000-0000-0000-00000000000c
    LPSLUG=$(printf '%s' "$LPD" | tr '/.' '--')
    mkdir -p "$WLP/cfg/projects/$LPSLUG" "$TMP/ftlp"
    printf '{"type":"user","cwd":"%s"}\n' "$LPD" > "$WLP/cfg/projects/$LPSLUG/$LPC.jsonl"
    printf '#!/bin/sh\nexit 0\n' > "$TMP/ftlp/tmux"; chmod +x "$TMP/ftlp/tmux"
    report 1 "$(sess "$WLP" CLAUDE_CONFIG_DIR="$WLP/cfgB" PATH="$TMP/ftlp:$PATH" -- resume --scan 999 -n 2>&1 \
                    | grep -c "would reopen  ${LPC%%-*}" || true)" \
        "title_index_through_linked_projects: resume --scan offers a transcript found through the link"
fi
}

sec_cov_file() {
echo "--- cov: --file, a malformed guard spec, and --compact over a real cache ---"

if ! have jq; then
    skip "cov: --file/valid_spec/--compact" "no jq"
else
    WCM=$(world); mklogin "$WCM" me@example.com
    NOWI=$(date +%s)
    mkcache "$WCM" me@example.com 50 20 $(( NOWI + 600 )) $(( NOWI + 6000 ))

    # --file is the deliberate substitute for the unkeyed cache override the port deleted.
    ALT="$TMP/alt-cache.json"
    printf '{"rate_limits":{"five_hour":{"used_percentage":77,"resets_at":%s},"seven_day":{"used_percentage":11,"resets_at":%s}},"context_window":{"used_percentage":5},"model":{"display_name":"Fable 5"}}\n' \
        $(( NOWI + 600 )) $(( NOWI + 6000 )) > "$ALT"
    report 77 "$(sess "$WCM" -- --file "$ALT" --json | jq -r '.rate_limits.five_hour.used_percentage')" \
        "cov: --file reads the cache it is given, not the login's"
    report 50 "$(sess "$WCM" -- --json | jq -r '.rate_limits.five_hour.used_percentage')" \
        "cov: ... and without it the login's cache is still what is read (the control)"

    # A typo in a guard spec has to error rather than silently disable pacing.
    out=$( (sess "$WCM" FIVE_GUARD=lienar -- --guard >/dev/null) 2>&1 ); rc=$?
    report 2 "$rc" "cov: a malformed FIVE_GUARD exits 2"
    report yes "$(printf '%s' "$out" | grepq 'invalid FIVE_GUARD' && echo yes || echo no)" \
        "cov: ... naming the variable and the accepted forms"
    out=$( (sess "$WCM" WEEK_GUARD='pow:x' -- --guard >/dev/null) 2>&1 ); rc=$?
    report 2 "$rc" "cov: a malformed power curve exits 2 too"
    report 0 "$( (sess "$WCM" FIVE_GUARD='pow:0.5' WEEK_GUARD=off -- --guard >/dev/null) 2>&1; echo $? )" \
        "cov: ... while a well-formed one runs (the control)"

    # --compact over a populated cache: the frugal one-line read of the limits.
    out=$(sess "$WCM" -- --compact); rc=$?
    report 0 "$rc" "cov: --compact over a populated cache exits 0"
    report yes "$(printf '%s' "$out" | grepq '5h 50% used' && echo yes || echo no)" \
        "cov: ... carrying the five-hour percentage"
    report yes "$(printf '%s' "$out" | grepq 'wk 20% used' && echo yes || echo no)" \
        "cov: ... and the weekly one"
    report yes "$(printf '%s' "$out" | grepq 'resets to 0% in' && echo yes || echo no)" \
        "cov: ... with the countdown worded as a reset, not a deadline"
    report yes "$(printf '%s' "$out" | grepq '· account me@example.com' && echo yes || echo no)" \
        "cov: ... and the account tag, since this config dir is not the primary one"
    report 1 "$(printf '%s' "$out" | grep -c . )" "cov: ... on exactly one line"
fi
}

sec_warn_thr() {
echo "--- warn-thr: the waiter's 90% is a constant, and a USAGE_WARN_PCT left behind is ignored ---"

if ! have jq; then
    skip "warn-thr: the waiter's threshold" "no jq"
else
    WWT=$(world); mklogin "$WWT" me@example.com
    WTREW=$(printf '{"session_id":"%s","hook_event_name":"StopFailure","error_type":"rate_limit"}' "$UUID")

    # The waiter fails closed without a claude ancestor, so reaching its use of
    # the threshold at all needs one. Same shape as case 17's, kept local so this
    # block stands on its own.
    cat > "$TMP/wt-asclaude.sh" <<'WTEOF'
b=$1; shift
timeout 60 bash "$b" "$@"
WTEOF
    wt_rewake() {  # [VAR=VAL ...] -- <session args>
        local e=""
        while [ $# -gt 0 ] && [ "$1" != -- ]; do e="$e $1"; shift; done
        [ "${1:-}" = -- ] && shift
        env -i PATH="$PATH" HOME="$FH" TZ=UTC \
            CLAUDE_CONFIG_DIR="$WWT/cfg" SESSION_DATA_DIR="$WWT/data" \
            CLAUDE_CODE_SESSION_ID="$UUID" $e \
            bash -c 'exec -a claude bash "$@"' _ "$TMP/wt-asclaude.sh" "$BIN" "$@"
    }
    # What a cap death wakes on, and with what.
    wt_wake() {  # [VAR=VAL ...] — "<exit status> <window the wake-up names>"
        local err rc
        err=$( (printf '%s' "$WTREW" | wt_rewake "$@" -- --rewake-waiter >/dev/null) 2>&1 ); rc=$?
        printf '%s %s' "$rc" "$(printf '%s' "$err" | sed -n 's/^The Claude \(.*\) rate-limit window has reset.*/\1/p')"
    }

    # Both windows are over 90% and the weekly one resets first, so a waiter
    # that reads both as near their caps sleeps to the weekly reset and says so.
    # A threshold of 99 taken from anywhere would leave neither near, and the
    # fall-through would send the wait to the 5h reset an hour away.
    NOWI=$(date +%s)
    mkcache "$WWT" me@example.com 95 92 $(( NOWI + 3600 )) $(( NOWI + 5 ))
    report "2 weekly (7-day)" "$(wt_wake)" "warn-thr: with nothing set, 92% counts as near the cap and the earlier reset wins"
    NOWI=$(date +%s)
    mkcache "$WWT" me@example.com 95 92 $(( NOWI + 3600 )) $(( NOWI + 5 ))
    report "2 weekly (7-day)" "$(wt_wake USAGE_WARN_PCT=99)" "warn-thr: a USAGE_WARN_PCT of 99 in the environment changes nothing"
    NOWI=$(date +%s)
    mkcache "$WWT" me@example.com 95 92 $(( NOWI + 3600 )) $(( NOWI + 5 ))
    report "2 weekly (7-day)" "$(wt_wake USAGE_WARN_PCT=ninety)" "warn-thr: ... nor does one that is not a number, and nothing is refused"
    printf 'USAGE_WARN_PCT="${USAGE_WARN_PCT:-99}"\n' > "$WWT/cfg/session.conf"
    chmod 600 "$WWT/cfg/session.conf"
    NOWI=$(date +%s)
    mkcache "$WWT" me@example.com 95 92 $(( NOWI + 3600 )) $(( NOWI + 5 ))
    report "2 weekly (7-day)" "$(wt_wake)" "warn-thr: ... nor does a line in session.conf"
    rm -f "$WWT/cfg/session.conf"

    # The other consumers of a usage figure never read it.
    NOWI=$(date +%s)
    out=$(sess "$WWT" USAGE_WARN_PCT=ninety -- --compact); rc=$?
    report "0 yes" "$rc $(printf '%s' "$out" | grepq '5h 95% used' && echo yes || echo no)" \
        "warn-thr: --compact prints its line whatever USAGE_WARN_PCT holds"
fi
}

sec_guard_scope() {
echo "--- guard-scope: a malformed guard spec stops only the paths that read it ---"

if ! have jq; then
    skip "guard-scope" "no jq"
else
    WGS=$(world); mklogin "$WGS" me@example.com
    NOWI=$(date +%s)
    mkcache "$WGS" me@example.com 95 20 $(( NOWI - 600 )) $(( NOWI + 6000 ))
    slog_row $(( NOWI - 100 )) "$UUID" 3.0 30 9 $(( NOWI + 600 )) $(( NOWI + 6000 )) 2000 me@example.com > "$WGS/data/session-log.tsv"
    printf '%s\t%s\ts\tp1\t-\t-\n%s\t%s\te\tp1\t-\t-\n' $(( NOWI - 60 )) "$UUID" $(( NOWI - 30 )) "$UUID" > "$WGS/data/turn-log.tsv"
    WGSREW=$(printf '{"session_id":"%s","hook_event_name":"StopFailure","error_type":"rate_limit"}' "$UUID")
    # The waiter fails closed without a claude ancestor; same shape as case 17's.
    cat > "$TMP/gs-asclaude.sh" <<'GSEOF'
b=$1; shift
timeout 60 bash "$b" "$@"
GSEOF

    for bad in FIVE_GUARD=lienar WEEK_GUARD=pow:x; do
        var=${bad%%=*}
        # The paths that print or apply a guard cap refuse, naming the variable.
        for args in "--guard" "--json" "" "--wait guard"; do
            err=$( (sess "$WGS" "$bad" -- $args >/dev/null) 2>&1 ); rc=$?
            report "2 yes" "$rc $(printf '%s' "$err" | grepq "invalid $var=" && echo yes || echo no)" \
                "guard-scope: $bad refuses ${args:-the overview}, naming the variable"
        done
        # The ones that never read a spec go on.
        for args in "--compact" "--wait 5h" "usage" "usage --all --json" "time --json" "whoami --id"; do
            out=$( (sess "$WGS" "$bad" -- $args) 2>&1 ); rc=$?
            report "0 no" "$rc $(printf '%s' "$out" | grepq 'invalid' && echo yes || echo no)" \
                "guard-scope: $bad does not stop $args"
        done
        # The prompt hook logs its turn.
        : > "$WGS/data/turn-log.tsv"
        out=$(printf '{"session_id":"%s","prompt_id":"p1"}' "$UUID" | sess "$WGS" "$bad" -- --hook 2>&1); rc=$?
        report "0 [] 1" "$rc [$out] $(grep -c '	s	p1	' "$WGS/data/turn-log.tsv")" "guard-scope: $bad does not stop the hook logging the turn"
        # And the waiter still arms and wakes, with the wake-up alone on its channel.
        NOWI=$(date +%s)
        mkcache "$WGS" me@example.com 95 20 $(( NOWI + 5 )) $(( NOWI + 6000 ))
        err=$( (printf '%s' "$WGSREW" | env -i PATH="$PATH" HOME="$FH" TZ=UTC \
                CLAUDE_CONFIG_DIR="$WGS/cfg" SESSION_DATA_DIR="$WGS/data" \
                CLAUDE_CODE_SESSION_ID="$UUID" $bad \
                bash -c 'exec -a claude bash "$@"' _ "$TMP/gs-asclaude.sh" "$BIN" --rewake-waiter >/dev/null) 2>&1 ); rc=$?
        report "2 1" "$rc $(printf '%s\n' "$err" | grep -c .)" "guard-scope: $bad does not stop the waiter, whose wake-up is the only line on its channel"
        report yes "$(printf '%s' "$err" | grepq '5h rate-limit window has reset' && echo yes || echo no)" "guard-scope: ... and it names the window"
        mkcache "$WGS" me@example.com 95 20 $(( NOWI - 600 )) $(( NOWI + 6000 ))
        printf '%s\t%s\ts\tp1\t-\t-\n%s\t%s\te\tp1\t-\t-\n' $(( NOWI - 60 )) "$UUID" $(( NOWI - 30 )) "$UUID" > "$WGS/data/turn-log.tsv"
    done

    # The control: well-formed specs run.
    report 0 "$( (sess "$WGS" FIVE_GUARD=pow:0.5 WEEK_GUARD=off -- --json >/dev/null) 2>&1; echo $? )" "guard-scope: well-formed specs are accepted"

    # With no cache at all a malformed spec is still refused with the documented
    # 2, ahead of the "no cache" exit 1 that a good spec gets.
    WGN=$(world); mklogin "$WGN" me@example.com
    for args in "--guard" "--json" "" "--wait guard"; do
        err=$( (sess "$WGN" FIVE_GUARD=lienar -- $args >/dev/null) 2>&1 ); rc=$?
        report "2 yes" "$rc $(printf '%s' "$err" | grepq "invalid FIVE_GUARD=" && echo yes || echo no)" \
            "guard-scope: with no cache a malformed spec refuses ${args:-the overview} with 2"
        (sess "$WGN" -- $args >/dev/null 2>&1); rc=$?
        report 1 "$rc" "guard-scope: ... where a good one gets the no-cache exit 1"
    done
    out=$( (sess "$WGN" FIVE_GUARD=lienar -- --compact) 2>&1 ); rc=$?
    report "0 no" "$rc $(printf '%s' "$out" | grepq 'invalid' && echo yes || echo no)" "guard-scope: ... and --compact, which reads no spec, still answers"
fi
}

sec_case14_swap() {
echo "--- case 14 [swap]: the credential swap is confirmed against the file it wrote ---"

if ! have jq; then
    skip "case 14 [swap]: the swap post-condition" "no jq"
else
    # A write that reports success and lands something else is not a swap, and
    # the post-condition is what makes that visible: it reads .credentials.json
    # back and compares the
    # installed claudeAiOauth with the vault entry's — the credential itself, not
    # the login name, because the name lives in .claude.json, which a concurrent
    # session rewrites from memory and which this fixture leaves correct on
    # purpose: a check against it would confirm a swap that did not land.
    W14s=$(world); VS="$W14s/vault"
    mklogin "$W14s" a@example.com
    printf '{"claudeAiOauth":{"accessToken":"tok-a","expiresAt":1},"mcpOAuth":{"granola":"keep-me"}}\n' > "$W14s/cfg/.credentials.json"
    sess "$W14s" SESSION_ACCOUNTS_DIR="$VS" -- account save >/dev/null 2>&1
    mklogin "$W14s" b@example.com
    printf '{"claudeAiOauth":{"accessToken":"tok-b","expiresAt":2},"mcpOAuth":{"granola":"keep-me"}}\n' > "$W14s/cfg/.credentials.json"
    sess "$W14s" SESSION_ACCOUNTS_DIR="$VS" -- account save >/dev/null 2>&1

    # The control: an untampered swap, so the case below is about the check and
    # not about the fixture.
    out=$(sess "$W14s" SESSION_ACCOUNTS_DIR="$VS" -- account use a@ 2>&1); rc=$?
    report 0 "$rc" "case 14 [swap]: an untampered swap exits 0"
    report "tok-a" "$(jq -r '.claudeAiOauth.accessToken' "$W14s/cfg/.credentials.json")" \
        "case 14 [swap]: ... installing the vault entry's credential"
    report "$(printf 'from=b@example.com\nto=a@example.com\nreason=session account use')" \
        "$(cat "$W14s/cfg/.session-login-switch" 2>&1)" \
        "case 14 [swap]: ... and leaving the switch marker the plugin's hooks module watches, naming the logins moved from and to and saying a person asked"
    report "" "$(ls -a "$W14s/cfg" | grep '^\.session-login-switch\.' || true)" \
        "case 14 [swap]: ... written whole through a temp file, so a poll never reads half of it, and none left behind"
    # Removed, so every refusal below can show it wrote none: a failed or refused
    # swap moved no session, so no session may reload over it.
    rm -f "$W14s/cfg/.session-login-switch"

    # A jq that rewrites the one filter the credential swap uses and passes every
    # other call through: the write succeeds, the wrong token lands.
    TJ=$(mktemp -d "$TMP/tamperjq.XXXXXX")
    { printf '#!/usr/bin/env bash\nRJQ=%s\n' "$(command -v jq)"
      cat <<'TAMPEREOF'
args=()
for x in "$@"; do
    [ "$x" = '.claudeAiOauth = $v[0].claudeAiOauth' ] && \
        x='.claudeAiOauth = ($v[0].claudeAiOauth | .accessToken = "tok-tampered")'
    args+=("$x")
done
exec "$RJQ" "${args[@]}"
TAMPEREOF
    } > "$TJ/jq"
    chmod +x "$TJ/jq"

    out=$( (sess "$W14s" PATH="$TJ:$PATH" SESSION_ACCOUNTS_DIR="$VS" -- account use b@) 2>&1 ); rc=$?
    report 1 "$rc" "case 14 [swap]: a write that lands a different credential exits 1"
    report yes "$(printf '%s' "$out" | grepq 'did not land' && echo yes || echo no)" \
        "case 14 [swap]: ... saying the swap was not observed"
    report no "$(printf '%s' "$out" | grepq -E 'tok-b|tok-tampered' && echo yes || echo no)" \
        "case 14 [swap]: ... and rendering no token value while saying so"
    report "b@example.com" "$(jq -r '.oauthAccount.emailAddress' "$W14s/cfg/.claude.json")" \
        "case 14 [swap]: ... although the identity file names the incoming login (what makes it the wrong witness)"

    # An entry with no claudeAiOauth key at all carries no token either, so it
    # is refused on the same ground as an empty one and installs nothing.
    cp "$W14s/cfg/.credentials.json" "$TMP/creds.before.nokey"
    printf '{"email":"c@example.com","login":"c@example.com","oauthAccount":{"emailAddress":"c@example.com"}}\n' \
        > "$VS/c@example.com.json"
    out=$( (sess "$W14s" SESSION_ACCOUNTS_DIR="$VS" -- account use c@) 2>&1 ); rc=$?
    report 1 "$rc" "case 14 [swap]: a vault entry carrying no credential at all exits 1"
    report yes "$(printf '%s' "$out" | grepq '/login' && echo yes || echo no)" \
        "case 14 [swap]: ... refused as unusable rather than announced as a switch"
    report yes "$(cmp -s "$TMP/creds.before.nokey" "$W14s/cfg/.credentials.json" && echo yes || echo no)" \
        "case 14 [swap]: ... with the live credentials byte-identical"

    # The write-failure arm: nothing is installed and the message names the write.
    FJ=$(mktemp -d "$TMP/failjq.XXXXXX")
    { printf '#!/usr/bin/env bash\nRJQ=%s\n' "$(command -v jq)"
      cat <<'FAILEOF'
for x in "$@"; do
    [ "$x" = '.claudeAiOauth = $v[0].claudeAiOauth' ] && exit 5
done
exec "$RJQ" "$@"
FAILEOF
    } > "$FJ/jq"
    chmod +x "$FJ/jq"
    cp "$W14s/cfg/.credentials.json" "$TMP/creds.before"
    out=$( (sess "$W14s" PATH="$FJ:$PATH" SESSION_ACCOUNTS_DIR="$VS" -- account use a@) 2>&1 ); rc=$?
    report 1 "$rc" "case 14 [swap]: a credentials write that fails exits 1"
    report yes "$(printf '%s' "$out" | grepq 'failed to write credentials' && echo yes || echo no)" \
        "case 14 [swap]: ... naming the write as what failed"
    report yes "$(cmp -s "$TMP/creds.before" "$W14s/cfg/.credentials.json" && echo yes || echo no)" \
        "case 14 [swap]: ... leaving the live credentials byte-identical"
    report "" "$(ls -a "$W14s/cfg" | grep '\.swap\.' || true)" \
        "case 14 [swap]: ... and no temp file behind"

    # A vault entry that cannot authenticate is refused before anything is
    # written, not after. Installing it is how a human turns one dead login
    # into a machine with nothing left able to authenticate, and it is reached
    # by hand exactly during the outage that makes them reach for it: five
    # entries with a zero-length accessToken are on this machine already.
    cp "$W14s/cfg/.credentials.json" "$TMP/creds.before.dead"
    cp "$W14s/cfg/.claude.json" "$TMP/claude.before.dead"
    live14s=$(jq -r '.oauthAccount.emailAddress' "$W14s/cfg/.claude.json")
    printf '{"email":"d@example.com","login":"d@example.com","oauthAccount":{"emailAddress":"d@example.com"},"claudeAiOauth":{"accessToken":"","refreshToken":"","expiresAt":0}}\n' \
        > "$VS/d@example.com.json"
    out=$( (sess "$W14s" SESSION_ACCOUNTS_DIR="$VS" -- account use d@) 2>&1 ); rc=$?
    report 1 "$rc" "case 14 [swap]: a vault entry whose accessToken is empty exits 1"
    report yes "$(printf '%s' "$out" | grepq 'd@example.com' && echo yes || echo no)" \
        "case 14 [swap]: ... naming the login whose entry is unusable"
    report yes "$(printf '%s' "$out" | grepq '/login' && echo yes || echo no)" \
        "case 14 [swap]: ... and pointing at /login, since a retry cannot help"
    report no "$(printf '%s' "$out" | grepq 'failed to write' && echo yes || echo no)" \
        "case 14 [swap]: ... rather than blaming the write, which never ran"
    report yes "$(cmp -s "$TMP/creds.before.dead" "$W14s/cfg/.credentials.json" && echo yes || echo no)" \
        "case 14 [swap]: ... leaving the live credentials byte-identical"
    report yes "$(cmp -s "$TMP/claude.before.dead" "$W14s/cfg/.claude.json" && echo yes || echo no)" \
        "case 14 [swap]: ... and the identity file untouched, so the live login does not move"
    report "$live14s" "$(jq -r '.oauthAccount.emailAddress' "$W14s/cfg/.claude.json")" \
        "case 14 [swap]: ... which still names the login it named before"

    # The null shape, which is also on this machine: a claudeAiOauth that is
    # not an object at all carries no token to install either.
    printf '{"email":"e@example.com","login":"e@example.com","oauthAccount":{"emailAddress":"e@example.com"},"claudeAiOauth":null}\n' \
        > "$VS/e@example.com.json"
    out=$( (sess "$W14s" SESSION_ACCOUNTS_DIR="$VS" -- account use e@) 2>&1 ); rc=$?
    report 1 "$rc" "case 14 [swap]: a vault entry whose claudeAiOauth is null exits 1 the same way"
    report yes "$(printf '%s' "$out" | grepq 'e@example.com' && echo yes || echo no)" \
        "case 14 [swap]: ... naming that login too"
    report yes "$(cmp -s "$TMP/creds.before.dead" "$W14s/cfg/.credentials.json" && echo yes || echo no)" \
        "case 14 [swap]: ... and installing nothing"
    report no "$([ -e "$W14s/cfg/.session-login-switch" ] && echo yes || echo no)" \
        "case 14 [swap]: none of the refused or unobserved swaps above left a switch marker"
fi
}

sec_case14_locks() {
echo "--- case 14 [locks]: the swap holds Claude Code's credential locks ---"

if ! have jq || ! have perl; then
    skip "case 14 [locks]: the credential locks" "needs jq and perl"
else
    # Claude Code writes the credential under lock directories: a lock is a
    # directory made with mkdir, and its mtime is the holder's proof of life.
    # A token refresh holds .oauth_refresh.lock and the twin <real config dir>.lock
    # (stale after 60 s), and every write of .credentials.json holds
    # .storage-write.lock (stale after 15 s). A swap landing between a refresh's
    # read and its write is lost, or leaves the outgoing login's refresh token
    # spent after the vault took a copy of it.
    lkworld() {  # -> a world with a@ vaulted and b@ live
        local w; w=$(world)
        mklogin "$w" a@example.com
        printf '{"claudeAiOauth":{"accessToken":"tok-a","expiresAt":1},"mcpOAuth":{"granola":"keep-me"}}\n' > "$w/cfg/.credentials.json"
        sess "$w" -- account save >/dev/null 2>&1
        mklogin "$w" b@example.com
        printf '{"claudeAiOauth":{"accessToken":"tok-b","expiresAt":2},"mcpOAuth":{"granola":"keep-me"}}\n' > "$w/cfg/.credentials.json"
        sess "$w" -- account save >/dev/null 2>&1
        printf '%s\n' "$w"
    }
    lkreal() { (cd -P "$1" && pwd -P); }
    # A jq that notes which of the given directories exist at the moment the
    # credential is written, then runs the real one.
    lkjq() {  # OUTFILE DIR... -> a bin directory
        local d out="$1"; shift
        d=$(mktemp -d "$TMP/lkjq.XXXXXX")
        { printf '#!/usr/bin/env bash\nRJQ=%s\nOUT=%s\nDIRS=(' "$(command -v jq)" "$out"
          printf '%q ' "$@"; printf ')\n'
          cat <<'LKEOF'
for x in "$@"; do
    if [ "$x" = '.claudeAiOauth = $v[0].claudeAiOauth' ]; then
        for p in "${DIRS[@]}"; do
            if [ -d "$p" ]; then echo "held $p"; else echo "free $p"; fi
        done >> "$OUT"
    fi
done
exec "$RJQ" "$@"
LKEOF
        } > "$d/jq"
        chmod +x "$d/jq"
        printf '%s\n' "$d"
    }
    lkage() {  # DIR SECONDS — backdate a lock directory the way a dead holder leaves one
        perl -e '$t = time - $ARGV[1]; utime $t, $t, $ARGV[0] or die "utime: $!"' "$1" "$2"
    }
    lkleft() {  # WORLD — which lock directories are still there
        local w="$1" p
        for p in "$w/cfg/.oauth_refresh.lock" "$(lkreal "$w/cfg").lock" "$w/cfg/.storage-write.lock"; do
            [ -d "$p" ] && printf '%s ' "$p"
        done
        true
    }

    WL=$(lkworld); RCL=$(lkreal "$WL/cfg")
    LKJ=$(lkjq "$WL/seen" "$WL/cfg/.oauth_refresh.lock" "$RCL.lock" "$WL/cfg/.storage-write.lock")
    out=$(sess "$WL" PATH="$LKJ:$PATH" -- account use a@ 2>&1); rc=$?
    report 0 "$rc" "case 14 [locks]: a swap nothing contends with exits 0"
    report "tok-a" "$(jq -r '.claudeAiOauth.accessToken' "$WL/cfg/.credentials.json")" \
        "case 14 [locks]: ... installing the vault entry's credential"
    report "held $WL/cfg/.oauth_refresh.lock|held $RCL.lock|held $WL/cfg/.storage-write.lock" \
        "$(paste -s -d '|' "$WL/seen")" \
        "case 14 [locks]: ... with the refresh lock, its twin beside the config dir and the storage-write lock all held while the credential is written"
    report "" "$(lkleft "$WL")" "case 14 [locks]: ... and none of them left behind"

    # Claude Code names the twin after the config dir with symlinks resolved.
    WLS=$(lkworld); RCS=$(lkreal "$WLS/cfg"); ln -s "$WLS/cfg" "$WLS/cfglink"
    LKJS=$(lkjq "$WLS/seen" "$RCS.lock" "$WLS/cfglink.lock")
    out=$(sess "$WLS" CLAUDE_CONFIG_DIR="$WLS/cfglink" PATH="$LKJS:$PATH" -- account use a@ 2>&1); rc=$?
    report 0 "$rc" "case 14 [locks]: a swap through a symlinked config dir exits 0"
    report "held $RCS.lock|free $WLS/cfglink.lock" "$(paste -s -d '|' "$WLS/seen")" \
        "case 14 [locks]: ... taking the twin lock under the resolved path, as Claude Code does"

    # A holder that is still alive: wait for it, within a bound, and never break it.
    WLW=$(lkworld)
    mkdir "$WLW/cfg/.oauth_refresh.lock"
    ( sleep 2; rmdir "$WLW/cfg/.oauth_refresh.lock" ) &
    out=$(sess "$WLW" SESSION_LOCK_WAIT=10 -- account use a@ 2>&1); rc=$?
    wait
    report 0 "$rc" "case 14 [locks]: a swap waits out a refresh that finishes inside the wait"
    report "tok-a" "$(jq -r '.claudeAiOauth.accessToken' "$WLW/cfg/.credentials.json")" \
        "case 14 [locks]: ... and then installs the credential"

    WLH=$(lkworld); RCH=$(lkreal "$WLH/cfg")
    for lk in "$WLH/cfg/.oauth_refresh.lock" "$RCH.lock" "$WLH/cfg/.storage-write.lock"; do
        mkdir "$lk"
        cp "$WLH/cfg/.credentials.json" "$TMP/lk.creds.before"
        cp "$WLH/cfg/.claude.json" "$TMP/lk.claude.before"
        t0=$(date +%s)
        out=$( (sess "$WLH" SESSION_LOCK_WAIT=1 -- account use a@ >/dev/null) 2>&1 ); rc=$?
        t1=$(date +%s)
        report 1 "$rc" "case 14 [locks]: a swap exits 1 while ${lk##*/} stays held"
        report yes "$(printf '%s' "$out" | grepq -F -- "$lk" && echo yes || echo no)" \
            "case 14 [locks]: ... naming the lock it could not take"
        report yes "$([ $(( t1 - t0 )) -le 12 ] && echo yes || echo no)" \
            "case 14 [locks]: ... after waiting the bound and not for ever"
        report yes "$(cmp -s "$TMP/lk.creds.before" "$WLH/cfg/.credentials.json" && echo yes || echo no)" \
            "case 14 [locks]: ... leaving the live credentials byte-identical"
        report yes "$(cmp -s "$TMP/lk.claude.before" "$WLH/cfg/.claude.json" && echo yes || echo no)" \
            "case 14 [locks]: ... and the identity file"
        report no "$([ -e "$WLH/cfg/.session-login-switch" ] && echo yes || echo no)" \
            "case 14 [locks]: ... and leaving no switch marker"
        report "$lk " "$(lkleft "$WLH")" \
            "case 14 [locks]: ... releasing the locks it did take and leaving the holder's alone"
        rmdir "$lk"
    done

    # Staleness is the mtime alone, per lock: a refresh lock a dead holder left
    # is taken over after 60 s, the storage-write lock after 15 s.
    lkcase() {  # DIR_RELATIVE_TO_WORLD AGE EXPECT_RC LABEL — DIR is cfg/<name> or twin
        local w r d; w=$(lkworld); r=$(lkreal "$w/cfg")
        case "$1" in twin) d="$r.lock" ;; *) d="$w/cfg/$1" ;; esac
        mkdir "$d"; lkage "$d" "$2"
        out=$( (sess "$w" SESSION_LOCK_WAIT=1 -- account use a@ >/dev/null) 2>&1 ); rc=$?
        report "$3" "$rc" "case 14 [locks]: $4"
        if [ "$3" = 0 ]; then
            report "tok-a" "$(jq -r '.claudeAiOauth.accessToken' "$w/cfg/.credentials.json")" \
                "case 14 [locks]: ... installing the credential"
            report "" "$(lkleft "$w")" "case 14 [locks]: ... and leaving no lock behind, the dead holder's included"
        fi
    }
    lkcase .oauth_refresh.lock 120 0 "a refresh lock untouched for 120 s is a dead holder's and is taken over"
    lkcase twin                120 0 "... and so is the twin"
    lkcase .storage-write.lock  30 0 "a storage-write lock untouched for 30 s is taken over"
    lkcase .oauth_refresh.lock  30 1 "a refresh lock untouched for 30 s is still held"
    lkcase twin                 30 1 "... and so is the twin"
    lkcase .storage-write.lock  10 1 "a storage-write lock untouched for 10 s is still held"

    # The locks come off on every way out of the swap.
    WLF=$(lkworld)
    LKF=$(mktemp -d "$TMP/lkfail.XXXXXX")
    { printf '#!/usr/bin/env bash\nRJQ=%s\n' "$(command -v jq)"
      cat <<'LKFEOF'
for x in "$@"; do
    [ "$x" = '.claudeAiOauth = $v[0].claudeAiOauth' ] && exit 5
done
exec "$RJQ" "$@"
LKFEOF
    } > "$LKF/jq"
    chmod +x "$LKF/jq"
    out=$( (sess "$WLF" PATH="$LKF:$PATH" -- account use a@ >/dev/null) 2>&1 ); rc=$?
    report 1 "$rc" "case 14 [locks]: a credentials write that fails exits 1"
    report "" "$(lkleft "$WLF")" "case 14 [locks]: ... with every lock released"
    WLT=$(lkworld)
    LKT=$(mktemp -d "$TMP/lktamper.XXXXXX")
    { printf '#!/usr/bin/env bash\nRJQ=%s\n' "$(command -v jq)"
      cat <<'LKTEOF'
args=()
for x in "$@"; do
    [ "$x" = '.claudeAiOauth = $v[0].claudeAiOauth' ] && \
        x='.claudeAiOauth = ($v[0].claudeAiOauth | .accessToken = "tok-tampered")'
    args+=("$x")
done
exec "$RJQ" "${args[@]}"
LKTEOF
    } > "$LKT/jq"
    chmod +x "$LKT/jq"
    out=$( (sess "$WLT" PATH="$LKT:$PATH" -- account use a@ >/dev/null) 2>&1 ); rc=$?
    report 1 "$rc" "case 14 [locks]: a swap whose post-condition fails exits 1"
    report "" "$(lkleft "$WLT")" "case 14 [locks]: ... with every lock released"

    # Claude Code ignores a twin lock it cannot create, and so does the swap.
    if [ "$(id -u)" = 0 ]; then
        skip "case 14 [locks]: an uncreatable twin lock" "running as root, which creates it anyway"
    else
        WLU=$(lkworld); chmod 555 "$WLU"
        out=$(sess "$WLU" -- account use a@ 2>&1); rc=$?
        chmod 755 "$WLU"
        report 0 "$rc" "case 14 [locks]: a twin lock that cannot be created does not stop the swap"
        report "tok-a" "$(jq -r '.claudeAiOauth.accessToken' "$WLU/cfg/.credentials.json")" \
            "case 14 [locks]: ... which installs the credential"
    fi
fi
}

# Recorded five times in two months: .credentials.json holds a complete
# claudeAiOauth object — every key present, every type right — whose
# accessToken is "". The autosave vaulted it over the last working copy of
# that login, it went live, and nothing on the box could authenticate for
# 10.5 hours. Both recorded shapes are here: expiresAt 0, and expiresAt
# absent, both with the refresh token blanked alongside. The keys are the
# seven Claude Code writes, in the order it writes them.
blank() {  # WORLD EXPIRES_FRAGMENT — the live credential, token blank
    printf '{"claudeAiOauth":{"accessToken":"","refreshToken":"",%s"refreshTokenExpiresAt":0,"scopes":["user:inference","user:profile"],"subscriptionType":"max","rateLimitTier":"default"},"mcpOAuth":{"granola":"keep-me"}}\n' \
        "$2" > "$1/cfg/.credentials.json"
}

sec_case14_blank() {
echo "--- case 14 [blank credential]: an empty accessToken is never vaulted ---"

if ! have jq; then
    skip "case 14 [blank credential]" "no jq"
else
    WBC=$(world); VBC="$WBC/vault"; VFBC="$VBC/a@example.com.json"
    mklogin "$WBC" a@example.com
    printf '{"claudeAiOauth":{"accessToken":"tok-good","refreshToken":"rt-a","expiresAt":1,"refreshTokenExpiresAt":0,"scopes":["user:inference","user:profile"],"subscriptionType":"max","rateLimitTier":"default"},"mcpOAuth":{"granola":"keep-me"}}\n' \
        > "$WBC/cfg/.credentials.json"
    sess "$WBC" SESSION_ACCOUNTS_DIR="$VBC" -- account save >/dev/null 2>&1
    report yes "$([ -s "$VFBC" ] && echo yes || echo no)" \
        "case 14 [blank]: a working login vaults (the control)"
    KEEP=$(cat "$VFBC")

    blank "$WBC" '"expiresAt":0,'
    out=$( (sess "$WBC" SESSION_ACCOUNTS_DIR="$VBC" -- account save >/dev/null) 2>&1 ); rc=$?
    report 1 "$rc" "case 14 [blank]: save exits 1 on an empty accessToken with expiresAt 0"
    report yes "$([ "$KEEP" = "$(cat "$VFBC")" ] && echo yes || echo no)" \
        "case 14 [blank]: ... leaving the vault entry byte-identical"
    report 0 "$(ls -1 "$VBC/.history" 2>/dev/null | grep -c . || true)" \
        "case 14 [blank]: ... and rotating nothing into .history"
    report yes "$(printf '%s' "$out" | grepq 'accessToken' && echo yes || echo no)" \
        "case 14 [blank]: ... saying on stderr why nothing was saved"

    blank "$WBC" ''
    out=$( (sess "$WBC" SESSION_ACCOUNTS_DIR="$VBC" -- account save >/dev/null) 2>&1 ); rc=$?
    report 1 "$rc" "case 14 [blank]: save exits 1 on an empty accessToken with no expiresAt at all"
    report yes "$([ "$KEEP" = "$(cat "$VFBC")" ] && echo yes || echo no)" \
        "case 14 [blank]: ... leaving the vault entry byte-identical here too"

    # A null claudeAiOauth is the same refusal on the same test — it too has
    # been written to the vault on this machine, one second after a healthy
    # save. A token that is absent rather than empty vaults nothing usable.
    printf '{"claudeAiOauth":null,"mcpOAuth":{"granola":"keep-me"}}\n' > "$WBC/cfg/.credentials.json"
    out=$( (sess "$WBC" SESSION_ACCOUNTS_DIR="$VBC" -- account save >/dev/null) 2>&1 ); rc=$?
    report 1 "$rc" "case 14 [blank]: save exits 1 on a null claudeAiOauth"
    report yes "$([ "$KEEP" = "$(cat "$VFBC")" ] && echo yes || echo no)" \
        "case 14 [blank]: ... leaving the vault entry byte-identical there too"

    # Only the empty token is refused. A token with no expiresAt beside it is a
    # valid live shape and still vaults, so the refusal cannot widen into one.
    printf '{"claudeAiOauth":{"accessToken":"tok-new"}}\n' > "$WBC/cfg/.credentials.json"
    out=$(sess "$WBC" SESSION_ACCOUNTS_DIR="$VBC" -- account save 2>&1); rc=$?
    report 0 "$rc" "case 14 [blank]: a non-empty token with no expiresAt still vaults"
    report "tok-new" "$(jq -r '.claudeAiOauth.accessToken' "$VFBC")" \
        "case 14 [blank]: ... replacing the entry"

    # `doctor` is where a human sees the state while it is happening, so it has
    # to name the entry the refusal is protecting.
    BBC=$(mktemp -d "$TMP/bbc.XXXXXX"); ln -sf "$BIN" "$BBC/session"
    chmod 700 "$WBC/data"
    dbc() {  # WORLD VAULT -> doctor output
        ( cd "$TMP" && env -i PATH="$BBC:$PATH" HOME="$FH" TZ=UTC \
            CLAUDE_CONFIG_DIR="$1/cfg" SESSION_DATA_DIR="$1/data" \
            SESSION_ACCOUNTS_DIR="$2" CLAUDE_CODE_SESSION_ID="$UUID" \
            timeout 60 bash "$BIN" doctor 2>&1 )
    }
    out=$(dbc "$WBC" "$VBC"); rc=$?
    report 0 "$rc" "case 14 [blank]: doctor over a working live credential exits 0"
    report 0 "$(printf '%s' "$out" | awk '$2 == "credentials"' | grep -c . || true)" \
        "case 14 [blank]: ... and prints no credentials line (nothing to report)"

    blank "$WBC" '"expiresAt":0,'
    out=$(dbc "$WBC" "$VBC"); rc=$?
    report 1 "$rc" "case 14 [blank]: doctor exits 1 while the live credential is blank"
    report FAIL "$(printf '%s' "$out" | awk '$2 == "credentials" { print $1; exit }')" \
        "case 14 [blank]: ... failing the credentials line"
    report yes "$(printf '%s' "$out" | grepq -F -- "$VFBC" && echo yes || echo no)" \
        "case 14 [blank]: ... naming the vault entry it is preserving"

    # The restore doctor and the push advise is `use` on the login that is
    # still named live, so it must not stop at "already on".
    out=$(sess "$WBC" SESSION_ACCOUNTS_DIR="$VBC" -- account use a@example.com 2>&1); rc=$?
    report 0 "$rc" "case 14 [blank]: use on the live login while its token is blank exits 0"
    report "$(jq -r '.claudeAiOauth.accessToken' "$VFBC")" "$(jq -r '.claudeAiOauth.accessToken' "$WBC/cfg/.credentials.json")" \
        "case 14 [blank]: ... and reinstalls the saved copy rather than saying it is already on it"
    blank "$WBC" '"expiresAt":0,'

    # The same blank with nothing vaulted for that login: there is no copy to
    # restore from, and saying so is the whole content of the report.
    WBC2=$(world); chmod 700 "$WBC2/data"; mklogin "$WBC2" c@example.com
    blank "$WBC2" '"expiresAt":0,'
    out=$(dbc "$WBC2" "$WBC2/vault"); rc=$?
    report FAIL "$(printf '%s' "$out" | awk '$2 == "credentials" { print $1; exit }')" \
        "case 14 [blank]: doctor fails the credentials line with an empty vault too"
    report yes "$(printf '%s' "$out" | grepq 'no vaulted copy' && echo yes || echo no)" \
        "case 14 [blank]: ... and says there is no copy to restore from"

    # A vault entry that is itself blank was reachable before this refusal
    # existed, and pointing a human at it during an outage would reinstall the
    # blank. Existing is not the same as usable, and the line must not say it is.
    mkdir -p "$WBC2/vault"
    printf '{"login":"c@example.com","claudeAiOauth":{"accessToken":"","expiresAt":0}}\n' \
        > "$WBC2/vault/c@example.com.json"
    out=$(dbc "$WBC2" "$WBC2/vault")
    report yes "$(printf '%s' "$out" | grepq 'no vaulted copy' && echo yes || echo no)" \
        "case 14 [blank]: a vault entry whose own token is empty is not offered as the copy to restore"
    report no "$(printf '%s' "$out" | grepq 'last working copy' && echo yes || echo no)" \
        "case 14 [blank]: ... and is not called a working copy"
fi
}

sec_case14_order() {
echo "--- case 14 [vault order]: an older login is never saved over a newer one ---"

if ! have jq; then
    skip "case 14 [vault order]" "no jq"
else
    # A login's age is its sign-in end first (refreshTokenExpiresAt, set by
    # /login) and the access token's expiry second (moved by every renewal). A
    # credential that sorts before the vault entry's is an earlier state of the
    # login, and vaulting it destroys the newer copy. The sign-in end of one
    # sign-in is not constant to the millisecond: real vault history holds
    # renewals whose sign-in ends differ by a second, so ends within a minute
    # are one sign-in. A field either side lacks orders nothing. Values are epoch
    # milliseconds, as Claude Code writes them.
    VE=1790100000000; VR=1792000000000; VH=3600000; VD=86400000
    WVO=$(world); VVO="$WVO/vault"; VFO="$VVO/a@example.com.json"
    mklogin "$WVO" a@example.com
    vocred() {  # TOKEN EXPIRES_AT SIGNIN_END — the live credential
        printf '{"claudeAiOauth":{"accessToken":"%s","refreshToken":"rt","expiresAt":%s,"refreshTokenExpiresAt":%s},"mcpOAuth":{}}\n' \
            "$1" "$2" "$3" > "$WVO/cfg/.credentials.json"
    }
    vosave() { sess "$WVO" SESSION_ACCOUNTS_DIR="$VVO" -- account save 2>&1; }
    vorefuse() {  # LABEL — save must exit 1 and leave the entry byte-identical
        local out rc
        out=$( (sess "$WVO" SESSION_ACCOUNTS_DIR="$VVO" -- account save >/dev/null) 2>&1 ); rc=$?
        report 1 "$rc" "case 14 [vault order]: $1 exits 1"
        report yes "$([ "$KEEPO" = "$(cat "$VFO")" ] && echo yes || echo no)" \
            "case 14 [vault order]: ... leaving the vault entry byte-identical"
        VOOUT=$out
    }

    vocred tok-v $VE $VR
    vosave >/dev/null
    report tok-v "$(jq -r '.claudeAiOauth.accessToken' "$VFO")" "case 14 [vault order]: the first save vaults (the control)"
    KEEPO=$(cat "$VFO")

    vocred tok-old $(( VE + 8 * VH )) $(( VR - VD ))
    vorefuse "a credential from an earlier sign-in, whatever its access token's expiry,"
    report 0 "$(ls -1 "$VVO/.history" 2>/dev/null | grep -c . || true)" "case 14 [vault order]: ... rotating nothing into .history"
    report yes "$(printf '%s' "$VOOUT" | grepq -i 'older' && echo yes || echo no)" "case 14 [vault order]: ... saying on stderr that the live credential is older"
    report "refuse a@example.com - manual older-credential live=$(( VR - VD ))/$(( VE + 8 * VH ));vault=$VR/$VE" \
        "$(awk -F'\t' '$2 == "refuse" { print $2, $3, $4, $5, $6, $8; exit }' "$WVO/data/switch-log.tsv")" \
        "case 14 [vault order]: ... and writing the audit row that says why, with both sides' figures"
    report no "$([ "$WVO/cfg/.credentials.json" -nt "$VFO" ] && echo yes || echo no)" \
        "case 14 [vault order]: ... marking the credentials captured, so the status line's autosave does not run the save on every render"

    # `account list` and every swap save as well, so the same refusal comes round
    # for as long as the state lasts; the audit log is never pruned.
    vorefuse "the same refusal repeated"
    report 1 "$(grep -c 'older-credential' "$WVO/data/switch-log.tsv")" \
        "case 14 [vault order]: ... without writing a second audit row for it"

    vocred tok-lag $(( VE - 8 * VH )) $VR
    vorefuse "the same sign-in with an earlier access token expiry"
    report 2 "$(grep -c 'older-credential' "$WVO/data/switch-log.tsv")" \
        "case 14 [vault order]: ... and a different credential's refusal gets its own audit row"
    vocred tok-lag-jitter $(( VE - 8 * VH )) $(( VR - 1000 ))
    vorefuse "an earlier access token expiry beside a sign-in end a second lower (one sign-in, not an earlier one)"

    vocred tok-login $(( VE - 8 * VH )) $(( VR + VD ))
    vosave >/dev/null
    report tok-login "$(jq -r '.claudeAiOauth.accessToken' "$VFO")" \
        "case 14 [vault order]: a later sign-in vaults although its access token expires sooner (a fresh /login)"
    # The renewal that follows records the same sign-in end a second lower, as
    # real vault history shows renewals doing.
    vocred tok-renew $(( VE + 8 * VH )) $(( VR + VD - 1000 ))
    vosave >/dev/null
    report tok-renew "$(jq -r '.claudeAiOauth.accessToken' "$VFO")" \
        "case 14 [vault order]: a renewal that records its sign-in end a second lower still vaults"
    KEEPO=$(cat "$VFO")
    printf '{"claudeAiOauth":{"accessToken":"tok-noend","expiresAt":%s}}\n' $(( VE )) > "$WVO/cfg/.credentials.json"
    vorefuse "a credential with no sign-in end and an earlier access token expiry than the vault entry's"
    printf '{"claudeAiOauth":{"accessToken":"tok-noend","expiresAt":%s}}\n' $(( VE + 16 * VH )) > "$WVO/cfg/.credentials.json"
    vosave >/dev/null
    report tok-noend "$(jq -r '.claudeAiOauth.accessToken' "$VFO")" \
        "case 14 [vault order]: ... while one with a later access token expiry vaults"
    printf '{"claudeAiOauth":{"accessToken":"tok-bare"}}\n' > "$WVO/cfg/.credentials.json"
    vosave >/dev/null
    report tok-bare "$(jq -r '.claudeAiOauth.accessToken' "$VFO")" \
        "case 14 [vault order]: a credential carrying neither field orders nothing and vaults"

    # A refusal for age is not a blank-credential outage, and the two keep
    # separate records: the outage's one-row-per-cooldown rate limit must not
    # be started by an older credential's row.
    vocred tok-v2 $VE $(( VR + 2 * VD ))
    vosave >/dev/null
    vocred tok-old2 $(( VE - 8 * VH )) $VR
    vosave >/dev/null
    printf '{"claudeAiOauth":{"accessToken":"","refreshToken":"","expiresAt":0,"refreshTokenExpiresAt":0}}\n' > "$WVO/cfg/.credentials.json"
    vosave >/dev/null
    report 1 "$(awk -F'\t' '$2 == "refuse" && $6 == "blank-credential"' "$WVO/data/switch-log.tsv" | grep -c . || true)" \
        "case 14 [vault order]: a blank credential right after an older one still writes its own refusal row"

    # The swap vaults the login it replaces; an older live copy of it must not
    # take the newer vault entry's place on the way out.
    WVS=$(world); VVS="$WVS/vault"
    mklogin "$WVS" a@example.com
    # a's sign-in has not ended, or `use` would refuse to switch to it.
    printf '{"claudeAiOauth":{"accessToken":"tok-a","expiresAt":1,"refreshTokenExpiresAt":4000000000000}}\n' > "$WVS/cfg/.credentials.json"
    sess "$WVS" SESSION_ACCOUNTS_DIR="$VVS" -- account save >/dev/null 2>&1
    mklogin "$WVS" b@example.com
    printf '{"claudeAiOauth":{"accessToken":"tok-b-new","expiresAt":2000,"refreshTokenExpiresAt":9000}}\n' > "$WVS/cfg/.credentials.json"
    sess "$WVS" SESSION_ACCOUNTS_DIR="$VVS" -- account save >/dev/null 2>&1
    printf '{"claudeAiOauth":{"accessToken":"tok-b-old","expiresAt":1000,"refreshTokenExpiresAt":9000}}\n' > "$WVS/cfg/.credentials.json"
    out=$(sess "$WVS" SESSION_ACCOUNTS_DIR="$VVS" -- account use a@ 2>&1); rc=$?
    report 0 "$rc" "case 14 [vault order]: a swap away from a login whose live copy is the older one still exits 0"
    report tok-a "$(jq -r '.claudeAiOauth.accessToken' "$WVS/cfg/.credentials.json")" "case 14 [vault order]: ... installing the target's credential"
    report tok-b-new "$(jq -r '.claudeAiOauth.accessToken' "$VVS/b@example.com.json")" \
        "case 14 [vault order]: ... and keeping the newer copy of the login it left"
fi
}

sec_case14_expiry() {
echo "--- case 14 [expiry]: a sign-in's end is announced before it arrives ---"

# `refreshTokenExpiresAt` is a fixed end that renewal does not move; past it
# the login stops working until a fresh /login. `account expiry --notify` warns
# once two days ahead and once six hours ahead, per login and per end.
if ! have jq || ! have perl; then
    skip "case 14 [expiry]" "needs jq and perl"
else
    XN=1790000000
    WX=$(world); VX="$WX/vault"; mkdir -p "$VX"; chmod 700 "$WX/data"
    mklogin "$WX" a@example.com
    xent() {  # LOGIN REFRESH_END_EPOCH|- — a vault entry
        local r=""; [ "$2" = - ] || r=",\"refreshTokenExpiresAt\":${2}000"
        printf '{"login":"%s","email":"%s","claudeAiOauth":{"accessToken":"tok-%s","expiresAt":%s000%s}}\n' \
            "$1" "$1" "$1" $(( XN + 3600 )) "$r" > "$VX/$1.json"
    }
    xent a@example.com $(( XN + 10 * 86400 ))
    xent b@example.com $(( XN + 47 * 3600 ))
    xent c@example.com $(( XN - 3600 ))
    xent d@example.com -
    XNOTE="$TMP/expiry-notified"; XNOTIFY="$TMP/expiry-notify.sh"
    printf '#!/bin/sh\nprintf "%%s\\n" "$1" >> "%s"\n' "$XNOTE" > "$XNOTIFY"; chmod 755 "$XNOTIFY"
    xrun() {  # EPOCH [args] — one expiry run
        local t=$1; shift
        sess "$WX" SESSION_ACCOUNTS_DIR="$VX" SESSION_SWITCH_NOTIFY="$XNOTIFY" SESSION_NOW="$t" \
            -- account expiry "$@" 2>&1
    }
    xwait() {  # LINES
        local n=0 have
        while have=$(grep -c . "$XNOTE" 2>/dev/null); [ "${have:-0}" -lt "$1" ] && [ "$n" -lt 25 ]; do
            sleep 0.2 2>/dev/null || sleep 1; n=$(( n + 1 ))
        done
    }

    out=$(xrun "$XN"); rc=$?
    report 0 "$rc" "case 14 [expiry]: the listing exits 0"
    report yes "$(printf '%s\n' "$out" | grep 'b@example.com' | grepq '1d23h' && echo yes || echo no)" \
        "case 14 [expiry]: ... showing how long each sign-in has left"
    report yes "$(printf '%s\n' "$out" | grep 'c@example.com' | grepq 'ended' && echo yes || echo no)" \
        "case 14 [expiry]: ... an ended one as ended"
    report yes "$(printf '%s\n' "$out" | grep 'd@example.com' | grepq 'unknown' && echo yes || echo no)" \
        "case 14 [expiry]: ... and one with no recorded end as unknown"
    report no "$([ -e "$XNOTE" ] && echo yes || echo no)" \
        "case 14 [expiry]: ... and pushes nothing without --notify"

    xrun "$XN" --notify >/dev/null; xwait 1
    report 1 "$(grep -c . "$XNOTE" 2>/dev/null || true)" \
        "case 14 [expiry]: --notify pushes once, for the one login inside two days"
    report yes "$(grep 'b@example.com' "$XNOTE" | grepq '/login' && echo yes || echo no)" \
        "case 14 [expiry]: ... naming it and the /login that renews it"
    xrun $(( XN + 3600 )) --notify >/dev/null; sleep 1
    report 1 "$(grep -c . "$XNOTE")" "case 14 [expiry]: an hour later it does not repeat"
    xrun $(( XN + 42 * 3600 )) --notify >/dev/null; xwait 2
    report 2 "$(grep -c . "$XNOTE")" "case 14 [expiry]: inside six hours it warns a second time"
    xrun $(( XN + 43 * 3600 )) --notify >/dev/null; sleep 1
    report 2 "$(grep -c . "$XNOTE")" "case 14 [expiry]: ... and only once"

    # A fresh /login gives the login a new end, which is announced afresh.
    xent b@example.com $(( XN + 44 * 3600 + 40 * 3600 ))
    xrun $(( XN + 44 * 3600 )) --notify >/dev/null; xwait 3
    report 3 "$(grep -c . "$XNOTE")" "case 14 [expiry]: a new sign-in end is warned about again"
fi
}

sec_case20() {
echo "--- case 20: the pure selector ---"

# Pure functions: no files, no clock, no network, nothing read from a global.
# So the case drives every predicate from literals (lib/account.sh, sourced
# above) — no world, no vault, no curl stub, no subprocess `session`.

# ── acct_num: the cell vocabulary, asserted by value ────────────────────────
# `~0%` is the one that must be checked by value rather than "an integer or
# -1": it is what a window whose reset has already passed renders as, which
# makes that login the BEST candidate, and reading it as the unknown sentinel
# would make the best candidate inadmissible while every other criterion
# stayed green. The subshell's exit status is asserted on every spelling
# because under `set -u` an arithmetic expansion of a non-numeric cell
# re-expands it as a variable name and kills the process silently.
while IFS='|' read -r n20in n20want; do
    n20got=$(acct_num "$n20in"); rc=$?
    report "$n20want" "$n20got" "case 20: acct_num [$n20in]"
    report 0 "$rc" "case 20: ... and returns 0, so the spelling does not kill the shell"
done <<'NUM20EOF'
12%|12
~0%|0
n/a|-1
-|-1
?|-1
102|102
~0|0
100%|100
|-1
abc|-1
5h|-1
12.5%|-1
-1|-1
NUM20EOF

# ── acct_blocked: which windows are spent, in canonical order ───────────────
report fable  "$(acct_blocked 90:90:90 2 65 100 0)"   "case 20: acct_blocked names the Fable window alone"
report -      "$(acct_blocked 90:90:90 2 65 40 0)"    "case 20: ... and a dash when nothing is spent"
report 5h     "$(acct_blocked 90:90:90 103 31 54 0)"  "case 20: ... a five-hour window over 100%"
report 5h,week,fable "$(acct_blocked 90:90:90 95 95 95 0)" "case 20: ... all three in canonical order"
report 5h     "$(acct_blocked 90:90:90 90 10 10 0)"   "case 20: ... at the threshold, not merely above it"
report fable  "$(acct_blocked 90:90:90 '~0%' '65%' '100%' 0)" "case 20: ... over raw table cells as well as integers"
report 5h     "$(acct_blocked 90:90:90 -1 10 10 1)"   "case 20: an unknown window blocks when UNKNOWN_BLOCKS=1"
report -      "$(acct_blocked 90:90:90 -1 10 10 0)"   "case 20: ... and does not when it is 0"
report fable  "$(acct_blocked 90:90:90 10 10 -1 1)"   "case 20: ... which is what caps an unknown-Fable candidate at tier 1"
report -      "$(acct_blocked 101:101:101 100 100 100 0)" "case 20: a threshold above every figure blocks nothing"
# Each window against its own bar: FIVE:WEEK:FABLE, as the decision passes them.
report 5h,week,fable "$(acct_blocked 10:20:30 10 20 30 0)" "case 20: each window is spent at its own threshold in FIVE:WEEK:FABLE order"
report -      "$(acct_blocked 10:20:30 9 19 29 0)"  "case 20: ... and none is spent one under it"
report -      "$(acct_blocked 98:99:98 97 98 97 0)" "case 20: with the decision's bars, each window one under its own is not spent"
report 5h     "$(acct_blocked 98:99:98 98 10 10 0)" "case 20: ... the five-hour window is spent at 98"
report -      "$(acct_blocked 98:99:98 10 98 10 0)" "case 20: ... the weekly window is not spent at 98"
report week   "$(acct_blocked 98:99:98 10 99 10 0)" "case 20: ... but is at 99"
report fable  "$(acct_blocked 98:99:98 10 10 98 0)" "case 20: ... and the Fable window is spent at 98"
report 5h,week,fable "$(acct_blocked 98:99:98 98 99 98 0)" "case 20: ... all three at their own bars"
report week   "$(acct_blocked 98:99:98 10 -1 10 1)" "case 20: an unknown window still blocks under per-window bars when UNKNOWN_BLOCKS=1"

# ── acct_tier: the capability ladder ────────────────────────────────────────
report 2 "$(acct_tier -)"             "case 20: acct_tier 2 — nothing blocked, every model served"
report 1 "$(acct_tier fable)"         "case 20: acct_tier 1 — only Fable blocked, still good for Opus"
report 0 "$(acct_tier 5h)"            "case 20: acct_tier 0 — a spent five-hour window serves nothing"
report 0 "$(acct_tier week)"          "case 20: ... same for the weekly"
report 0 "$(acct_tier 5h,fable)"      "case 20: ... and a general window drags a Fable block down with it"
report 0 "$(acct_tier week,fable)"    "case 20: ... in either combination"
report 0 "$(acct_tier 5h,week,fable)" "case 20: ... and when all three are spent"
report 2 "$(acct_tier '')" "case 20: an empty list is the same empty list a dash spells"

# ── acct_admissible: a switch has to climb the ladder ───────────────────────
adm() { acct_admissible "$1" "$2" && echo yes || echo no; }
report yes "$(adm - fable)"     "case 20: tier 2 over a Fable-spent live login is admissible"
report yes "$(adm fable 5h)"    "case 20: a Fable-spent candidate over a tier-0 live login is admissible"
report yes "$(adm - 5h)"        "case 20: ... as is a clean one"
report no  "$(adm fable fable)" "case 20: an equal tier is refused"
report no  "$(adm - -)"         "case 20: ... at the top of the ladder too"
report no  "$(adm fable -)"     "case 20: and a lower tier is refused outright"
report no  "$(adm 5h fable)"    "case 20: ... including a candidate that serves nothing"

# ── acct_rank and the whole policy, over a real account table ──────────────
# The four figures per row are a real vault's, captured 2026-09-22 while the
# live login stood at 5h 2% / week 65% / Fable 100%; only the names are
# anonymised. Three of the four logins had spent their Fable weekly while
# their general windows read healthy, and the one login with Fable headroom
# was over its own five-hour cap — "no candidate is clean on every window" is
# the ordinary state of this box, not an edge case, which is the whole reason
# the policy is a ladder rather than a set. Row 2 keeps the organisation-seat
# name shape, where the bare email is a prefix of the seat's name.
TBL20=$(printf '%s\t%s\t%s\t%s\t%s\n' \
    'one@example.com'     'probe' 21  52 100 \
    'one@example.com+org' 'probe' 103 31 54  \
    'two@example.com'     'probe' 52  54 100)

# What the decision verb does with these five functions: rank the candidates,
# then admit the winner — the winner carries the highest tier, so it is
# admissible iff any candidate is. UNKNOWN_BLOCKS=1 because these are
# candidates: an unknown general window fails them closed, and an unknown Fable
# window caps them at tier 1.
pick20() {  # LIVE_BLOCKS  (rows on stdin) -> the login the switcher would move to
    local liveb="$1" tbl win row f5 wk fb
    tbl=$(cat)
    win=$(printf '%s\n' "$tbl" | acct_rank 90:90:90)
    [ -n "$win" ] || return 0
    row=$(printf '%s\n' "$tbl" | awk -F'\t' -v l="$win" '$1 == l { print; exit }')
    IFS=$'\t' read -r _ _ f5 wk fb <<<"$row"
    acct_admissible "$(acct_blocked 90:90:90 "$f5" "$wk" "$fb" 1)" "$liveb" && printf '%s\n' "$win"
    return 0
}

# The same table with the first login's Fable at 40%: the one thing that has
# to change for the switcher to move at all.
TBL20B=$(printf '%s\t%s\t%s\t%s\t%s\n' \
    'one@example.com'     'probe' 21  52 40  \
    'one@example.com+org' 'probe' 103 31 54  \
    'two@example.com'     'probe' 52  54 100)

report "" "$(printf '%s\n' "$TBL20" | pick20 fable)" \
    "case 20: the captured table yields no candidate — every login is tier 1 or 0"
report 'one@example.com' "$(printf '%s\n' "$TBL20B" | pick20 fable)" \
    "case 20: ... until one login's Fable drops to 40%, and tier 2 beats tier 1"
report 'one@example.com' "$(printf '%s\n' "$TBL20" | pick20 5h)" \
    "case 20: a tier-0 live login moves to a Fable-spent candidate — it serves every other model"
report "" "$(printf 'a\tprobe\t100\t100\t100\n' | pick20 5h)" \
    "case 20: ... but never to another tier-0 login"
report bbb "$(printf 'aaa\tprobe\t100\t0\t0\nbbb\tprobe\t80\t80\t100\n' | pick20 5h)" \
    "case 20: a tier-0 candidate is never chosen, whatever its headroom"
report "" "$(printf 'aaa\tprobe\t0\t0\t0\n' | pick20 -)" \
    "case 20: equal tiers never switch, even when the candidate has far more headroom"
report bbb "$(printf 'aaa\tprobe\t-\tn/a\t?\nbbb\tprobe\t50\t50\t50\n' | pick20 fable)" \
    "case 20: a row of sentinels never wins"
report "" "$(printf 'aaa\tprobe\t-\tn/a\t?\n' | pick20 fable)" \
    "case 20: ... and on its own it is no candidate at all"

report bbb "$(printf 'aaa\tprobe\t10\t10\t95\nbbb\tfrozen\t10\t10\t10\n' | acct_rank 90:90:90)" \
    "case 20: acct_rank puts the highest tier first, ahead of probe freshness"
report bbb "$(printf 'aaa\tfrozen\t10\t10\t10\nbbb\tprobe\t50\t50\t50\n' | acct_rank 90:90:90)" \
    "case 20: ... then probe-verified ahead of frozen, whatever the headroom"
report aaa "$(printf 'aaa\tprobe\t10\t10\t100\nbbb\tprobe\t50\t50\t95\n' | acct_rank 90:90:90)" \
    "case 20: ... then the worst window among the ones the tier depends on — Fable is spent on both, so it does not rank them"
report bbb "$(printf 'aaa\tprobe\t10\t10\t80\nbbb\tprobe\t50\t50\t50\n' | acct_rank 90:90:90)" \
    "case 20: ... while at tier 2 Fable does rank them, so the row with 80% there loses to one at 50% everywhere"
report aaa "$(printf 'bbb\tprobe\t10\t10\t10\naaa\tprobe\t10\t10\t10\n' | acct_rank 90:90:90)" \
    "case 20: ... and a tie breaks on the name"
report 'B@example.com' "$(printf 'B@example.com\tprobe\t10\t10\t10\na@example.com\tprobe\t10\t10\t10\n' | acct_rank 90:90:90)" \
    "case 20: ... collated as bytes, so the answer does not move with the machine's locale"
report aaa "$(printf 'aaa\tprobe\t9\t9\t9\nbbb\tprobe\t10\t10\t10\n' | acct_rank 90:90:90)" \
    "case 20: ... and the windows compare as numbers, so 10% does not outrank 9% on its first digit"
report "" "$(printf '' | acct_rank 90:90:90)" "case 20: no rows, no winner"
report aaa "$(printf 'aaa\tprobe\t10\t10\t10\n' | acct_rank 90:90:90)" "case 20: one row wins on its own"
report aaa "$(printf '\naaa\tprobe\t50\t50\t50\n' | acct_rank 90:90:90)" \
    "case 20: a blank row cannot suppress a real candidate — it is tier 0 and frozen by construction"
report "" "$(printf '\n' | acct_rank 90:90:90)" "case 20: ... and on its own it wins nothing"

# Each window ranks against its own bar too. The first row's five-hour figure
# is at its bar and the second's weekly figure is under its own, so the second is
# on tier 2 and the first on tier 0 although the first sorts first by name.
report bbb "$(printf 'aaa\tprobe\t98\t10\t10\nbbb\tprobe\t10\t98\t10\n' | acct_rank 98:99:98)" \
    "case 20: acct_rank spares a weekly figure at 98, which is under its bar, and not a five-hour one"
# Tier comes before probe freshness, so a clean frozen login outranks a probed
# one that is spent or short of Fable.
report aaa "$(printf 'aaa\tfrozen\t10\t10\t10\nbbb\tprobe\t10\t99\t10\n' | acct_rank 98:99:98)" \
    "case 20: ... a weekly figure at 99 is tier 0, below a clean login even a frozen one"
report aaa "$(printf 'aaa\tfrozen\t10\t10\t10\nbbb\tprobe\t10\t10\t98\n' | acct_rank 98:99:98)" \
    "case 20: ... a Fable figure at 98 is tier 1, below a clean login even a frozen one"
report bbb "$(printf 'aaa\tprobe\t10\t99\t10\nbbb\tfrozen\t10\t10\t98\n' | acct_rank 98:99:98)" \
    "case 20: ... and tier 1 stands above tier 0, a probed one included"
}

sec_wake_target() {
echo "--- wake-target: a spent Fable window is what the waiter sleeps to ---"

if ! have jq; then
    skip "wake-target: the Fable wake target" "no jq"
else
    mkfable() {  # WORLD LOGIN PCT RESET — the file `session account list|use` caches
        printf '{"fable":{"used_percentage":%s,"resets_at":%s}}\n' "$3" "$4" \
            > "$1/data/fable.$2.json"
    }

    # A simulated clock, so a target an hour out is reached in no real time.
    # `sleep` records a tick instead of sleeping and `date +%s` reports 400 s
    # per tick — one step wider than the waiter's 300 s sleep chunk, so every
    # chunk lands past its own end and the loop converges in a few ticks.
    # inotifywait is stubbed for the same reason: where it is installed,
    # flip_wait blocks on it for the whole chunk.
    FBB=$(mktemp -d "$TMP/fbbin.XXXXXX")
    FBBASE=$(date +%s)
    FBDATE=$(command -v date)
    cat > "$FBB/sleep" <<TICKEOF
#!/bin/sh
echo tick >> "$FBB/ticks"
exit 0
TICKEOF
    cat > "$FBB/inotifywait" <<'INOEOF'
#!/bin/sh
exit 0
INOEOF
    cat > "$FBB/date" <<CLKEOF
#!/bin/sh
case "\$*" in
  *%s*) n=\$(grep -c . "$FBB/ticks" 2>/dev/null)
        echo \$(( $FBBASE + \${n:-0} * 400 )) ;;
  *)    exec "$FBDATE" "\$@" ;;
esac
CLKEOF
    chmod +x "$FBB/sleep" "$FBB/inotifywait" "$FBB/date"

    WFB=$(world); mklogin "$WFB" me@example.com
    FBCAP=$(printf '{"session_id":"%s","hook_event_name":"StopFailure","error_type":"rate_limit"}' "$UUID")

    # The waiter fails closed without a claude ancestor, so reaching the arming
    # arm at all needs one. Same shape as case 17's, kept local so this block
    # stands on its own.
    cat > "$TMP/fb-asclaude.sh" <<'FBAEOF'
b=$1; shift
timeout 60 bash "$b" "$@"
FBAEOF
    fb_rewake() {  # one waiter run on the simulated clock, from a fresh tick count
        : > "$FBB/ticks"
        rm -f "$WFB/data/sessions/$UUID.rewaiter"
        env -i PATH="$FBB:$PATH" HOME="$FH" TZ=UTC \
            CLAUDE_CONFIG_DIR="$WFB/cfg" SESSION_DATA_DIR="$WFB/data" \
            CLAUDE_CODE_SESSION_ID="$UUID" \
            bash -c 'exec -a claude bash "$@"' _ "$TMP/fb-asclaude.sh" "$BIN" --rewake-waiter
    }
    # The waiter's exit code IS the wake-up, so the run's status is returned and
    # the wake-up text goes to a file: a `$(...)` capture would put the status
    # in a subshell the assertions cannot read.
    FBERR="$TMP/fb.err"
    fbwake() { (printf '%s' "$FBCAP" | fb_rewake >/dev/null) 2>"$FBERR"; }
    fbsaid() { grep -q "$1" "$FBERR" && echo yes || echo no; }
    # How far the waiter actually slept, in simulated 300 s chunks: the only
    # observable that distinguishes WHICH reset it slept to, since the wake-up
    # text is chosen beside the target rather than derived from it. A target at
    # +4000 takes ten chunks, one at +200 takes one, and a target already past
    # takes none.
    fbticks() { grep -c . "$FBB/ticks"; }
    fb_armed() { [ -e "$WFB/data/sessions/$UUID.rewaiter" ] && echo present || echo absent; }

    # The measured common case: a 5h reset IS ahead, so today the waiter sleeps
    # to it, wakes into the same Fable cap and dies again. 53 of 68 model-scoped
    # cap deaths over 53 days took that loop.
    mkcache "$WFB" me@example.com 10 10 $(( FBBASE + 200 )) $(( FBBASE + 300 ))
    mkfable "$WFB" me@example.com 95 $(( FBBASE + 4000 ))
    fbwake; rc=$?
    report 2 "$rc" "wake-target: a cap death with the live login's Fable window spent wakes the session"
    report yes "$(fbsaid 'Fable weekly rate-limit window has reset')" \
        "wake-target: ... naming the Fable window"
    report 10 "$(fbticks)" \
        "wake-target: ... and having slept to the Fable reset, not the 5h one that does not lift it"

    # The other measured shape: nothing ahead in the cache at all, where today
    # the waiter does not arm and the session waits for a human.
    mkcache "$WFB" me@example.com 10 10 $(( FBBASE - 100 )) $(( FBBASE - 50 ))
    fbwake; rc=$?
    report 2 "$rc" "wake-target: ... and it arms although both cached generic resets are stale"
    report yes "$(fbsaid 'Fable weekly rate-limit window has reset')" \
        "wake-target: ... naming the same window"
    report 10 "$(fbticks)" "wake-target: ... and sleeping to the same target"

    # At or above the threshold, so the boundary itself arms.
    mkfable "$WFB" me@example.com 90 $(( FBBASE + 4000 ))
    fbwake; rc=$?
    report 2 "$rc" "wake-target: a figure exactly at the warn threshold is spent enough to retarget"
    report 10 "$(fbticks)" "wake-target: ... to the Fable reset"

    # fable.<login>.json is refreshed only by `session account list|use`, so a
    # figure below the threshold is routinely just old. Suppressing the retarget
    # is the deliberate half of that: unhelpful, never wrong.
    mkfable "$WFB" me@example.com 89 $(( FBBASE + 4000 ))
    fbwake; rc=$?
    report 0 "$rc" "wake-target: a figure below the threshold leaves today's behaviour alone"
    report absent "$(fb_armed)" "wake-target: ... arming nothing"

    # A window that has already turned over needs no wake at all.
    mkfable "$WFB" me@example.com 95 $(( FBBASE - 10 ))
    fbwake; rc=$?
    report 0 "$rc" "wake-target: a Fable reset already in the past leaves today's behaviour alone"
    report absent "$(fb_armed)" "wake-target: ... arming nothing"

    # Never a target the waiter cannot tell from one that has just passed: the
    # wake would land back inside the same cap and re-enter the loop.
    mkfable "$WFB" me@example.com 95 $(( FBBASE + 60 ))
    fbwake; rc=$?
    report 0 "$rc" "wake-target: a Fable reset at now+60 is not accepted"
    report absent "$(fb_armed)" "wake-target: ... arming nothing"
    mkfable "$WFB" me@example.com 95 $(( FBBASE + 61 ))
    fbwake; rc=$?
    report 2 "$rc" "wake-target: ... while one second past the floor is"
    report yes "$(fbsaid 'Fable weekly rate-limit window has reset')" \
        "wake-target: ... and wakes on it"

    # A half-written file is a shape the endpoint fetch can leave behind, and it
    # must read as "no figure", not as a figure of zero or of the shell's making.
    printf '{"fable":{"used_percen' > "$WFB/data/fable.me@example.com.json"
    fbwake; rc=$?
    report 0 "$rc" "wake-target: an unparseable Fable file leaves today's behaviour alone"
    report absent "$(fb_armed)" "wake-target: ... arming nothing"
    report "" "$(cat "$FBERR")" "wake-target: ... and says nothing on stderr"

    # Well-formed JSON whose numbers are not numbers. `(( p >= thr ))` re-expands
    # a non-numeric p as a VARIABLE NAME, and under `set -u` an unset one kills
    # the waiter — inside a hook, where the death surfaces as neither output nor
    # error and auto-resume is simply gone for the session.
    printf '{"fable":{"used_percentage":"lots","resets_at":%s}}\n' "$(( FBBASE + 4000 ))" \
        > "$WFB/data/fable.me@example.com.json"
    fbwake; rc=$?
    report 0 "$rc" "wake-target: a non-numeric Fable percentage leaves today's behaviour alone"
    report "" "$(cat "$FBERR")" "wake-target: ... without dying inside the arithmetic"
    printf '{"fable":{"used_percentage":95,"resets_at":"soon"}}\n' \
        > "$WFB/data/fable.me@example.com.json"
    fbwake; rc=$?
    report 0 "$rc" "wake-target: a non-numeric Fable reset does too"
    report "" "$(cat "$FBERR")" "wake-target: ... and likewise survives it"

    rm -f "$WFB/data/fable.me@example.com.json"
    fbwake; rc=$?
    report 0 "$rc" "wake-target: no Fable file at all leaves today's behaviour alone"
    report absent "$(fb_armed)" "wake-target: ... arming nothing"

    # The retarget is for the cap the generic windows cannot explain. A warned
    # 5h window is the harness's own attribution and keeps its reset, whatever
    # the Fable file beside it says.
    mkcache "$WFB" me@example.com 95 10 $(( FBBASE + 200 )) $(( FBBASE + 300 ))
    mkfable "$WFB" me@example.com 99 $(( FBBASE + 4000 ))
    fbwake; rc=$?
    report 2 "$rc" "wake-target: a warned 5h window still wakes on its own reset"
    report yes "$(fbsaid '5h rate-limit window has reset')" \
        "wake-target: ... named as the 5h window"
    report no "$(fbsaid Fable)" \
        "wake-target: ... with no mention of Fable"
    report 1 "$(fbticks)" \
        "wake-target: ... having slept to the 5h reset and not to the Fable one four thousand seconds out"
fi
}

sec_switch_log() {
echo "--- switch-log: the audit row, its readers, and the blank-credential refusal ---"

# The writer resolves its path per call, so these drive it in a subshell with
# the data root pointed at a fixture: the lib sourced at the top of this suite
# resolved SESSION_DATA to the store of the session RUNNING the suite, and
# nothing here may write there.
AL="$TMP/alog"; mkdir -p "$AL"
ALF="$AL/switch-log.tsv"
ALNOW=1000
al() { ( SESSION_DATA="$AL"; SESSION_NOW="$ALNOW"; "$@" ); }

# ── the writer ─────────────────────────────────────────────────────────────
al acct_log switch a@example.com b@example.com cap climbed \
    'a@example.com=21/52/100*;b@example.com=10/10/10*' 'tier=2;sid=s1'
report 1 "$(grep -c . "$ALF")" "switch-log: one call appends one row"
report 8 "$(awk -F'\t' 'NR==1{print NF}' "$ALF")" "switch-log: ... of exactly eight columns"
report "1000 switch a@example.com b@example.com cap climbed" \
    "$(awk -F'\t' 'NR==1{print $1, $2, $3, $4, $5, $6}' "$ALF")" \
    "switch-log: ... carrying the timestamp, the event, both logins, the trigger and the reason"
report 'a@example.com=21/52/100*;b@example.com=10/10/10*' "$(awk -F'\t' 'NR==1{print $7}' "$ALF")" \
    "switch-log: ... the figures the decision saw"
report 'tier=2;sid=s1' "$(awk -F'\t' 'NR==1{print $8}' "$ALF")" \
    "switch-log: ... and the detail bag last"

# An empty field does not survive `read` — tab is IFS whitespace, so a leading
# one is stripped and a run of them merges, shifting every field after it. The
# writer is what keeps that from ever arising, for every caller at once.
: > "$ALF"
al acct_log hold '' '' cap cooldown '' 'sid=s2'
report 8 "$(awk -F'\t' 'NR==1{print NF}' "$ALF")" \
    "switch-log: an empty argument still leaves eight columns"
report '- - -' "$(awk -F'\t' 'NR==1{print $3, $4, $7}' "$ALF")" \
    "switch-log: ... written as a dash, so no field in a row is ever empty"
report '8 cooldown sid=s2' "$(al acct_log_last | awk -F'\t' '{print NF, $6, $8}')" \
    "switch-log: ... and the row survives the reader with its later fields unshifted"

# ── acct_log_last ──────────────────────────────────────────────────────────
: > "$ALF"
al acct_log hold a@example.com - cap cooldown - 'sid=h1'
al acct_log switch a@example.com b@example.com cap climbed - 'tier=2'
report switch "$(al acct_log_last | awk -F'\t' '{print $2}')" \
    "switch-log: acct_log_last reads the newest row"
report 'hold sid=h1' "$(al acct_log_last hold | awk -F'\t' '{print $2, $8}')" \
    "switch-log: ... and with an event, the newest row of that event, whole"
report "" "$(al acct_log_last fail 2>/dev/null)" \
    "switch-log: an event with no row prints nothing"
report yes "$(al acct_log_last fail >/dev/null 2>&1 || echo yes)" \
    "switch-log: ... and says so in its exit status"
report yes "$( ( SESSION_DATA="$TMP/no-such-root"; acct_log_last ) >/dev/null 2>&1 || echo yes)" \
    "switch-log: so does a read with no log at all"

# ── acct_log_key: the newest row THAT CARRIES IT ───────────────────────────
# A refusal and a cooldown hold carry neither next_eligible= nor scoped=, so
# read off the newest row alone both would read as absent — and doctor reads
# the scoped-row count this way.
: > "$ALF"
al acct_log hold a@example.com - cap no-candidate - 'next_eligible=1758000000;scoped=1'
al acct_log refuse a@example.com - manual blank-credential - 'notify=sent'
al acct_log hold a@example.com - cap cooldown - 'sid=h3'
report 1758000000 "$(al acct_log_key next_eligible)" \
    "switch-log: a key the newest rows do not carry is read from the newest row that does"
report 1 "$(al acct_log_key scoped)" \
    "switch-log: ... which is also how doctor reads the probe's scoped-row count"
report yes "$(al acct_log_key tier >/dev/null 2>&1 || echo yes)" \
    "switch-log: a key no row carries exits non-zero"
al acct_log hold a@example.com - cap no-candidate - 'next_eligible=-'
report - "$(al acct_log_key next_eligible)" \
    "switch-log: a decision that computed the value and found none answers with its dash, not with the older epoch"

# ── a data root the writer cannot write ────────────────────────────────────
# No state means no decision: the caller has to hear about it rather than read
# a silent success and switch anyway.
if [ "$(id -u)" = 0 ]; then
    skip "switch-log: an unwritable data root" "running as root, which writes anyway"
else
    RO="$TMP/alog-ro"; mkdir -p "$RO"; chmod 500 "$RO"
    alout=$( ( SESSION_DATA="$RO"; acct_log hold a@example.com - cap cooldown - - ) 2>&1 ); alrc=$?
    report yes "$([ "$alrc" != 0 ] && echo yes || echo no)" \
        "switch-log: a data root it cannot write is reported to the caller, not swallowed"
    report "" "$alout" \
        "switch-log: ... without putting the shell's redirect error on a hook's stderr"
    chmod 700 "$RO"
fi

# ── retention: deliberately none ───────────────────────────────────────────
# ~1,500 rows a year against a 79 MB store, and the rows are the only record of
# why the box moved. The three live logs beside it keep 8 days.
ALPR="$TMP/alog-prune"; mkdir -p "$ALPR"
alold=$(( $(date +%s) - 90 * 86400 ))
printf '%s\tswitch\ta@example.com\tb@example.com\tcap\tclimbed\t-\t-\n' "$alold" > "$ALPR/switch-log.tsv"
printf '%s\tsid\told\n' "$alold" > "$ALPR/turn-log.tsv"
probe 'session_prune_daily' SESSION_DATA_DIR="$ALPR" SESSION_NOW="$(date +%s)"
report 1 "$(grep -c . "$ALPR/switch-log.tsv")" \
    "switch-log: the daily prune leaves a 90-day-old decision row where it is"
report 0 "$(grep -c . "$ALPR/turn-log.tsv" || true)" \
    "switch-log: ... while the live logs in the same root are pruned as usual"

# ── the blank-credential refusal records and announces itself ──────────────
if ! have jq; then
    skip "switch-log: the blank-credential refusal" "no jq"
else
    WAL=$(world); VAL="$WAL/vault"; ALOG="$WAL/data/switch-log.tsv"
    mklogin "$WAL" a@example.com
    printf '{"claudeAiOauth":{"accessToken":"tok-secret-a"},"mcpOAuth":{}}\n' > "$WAL/cfg/.credentials.json"
    sess "$WAL" SESSION_ACCOUNTS_DIR="$VAL" -- account save >/dev/null 2>&1
    ALNOTE="$TMP/alog-notified"; ALNOTIFY="$TMP/alog-notify.sh"
    printf '#!/bin/sh\nprintf "%%s\\n" "$1" >> "%s"\n' "$ALNOTE" > "$ALNOTIFY"; chmod 755 "$ALNOTIFY"
    printf '{"claudeAiOauth":{"accessToken":"","refreshToken":"","expiresAt":0},"mcpOAuth":{}}\n' \
        > "$WAL/cfg/.credentials.json"
    alsave() {  # EPOCH — one autosave against the blank live credential
        sess "$WAL" SESSION_ACCOUNTS_DIR="$VAL" SESSION_SWITCH_NOTIFY="$ALNOTIFY" \
            SESSION_NOW="$1" -- account save >/dev/null 2>&1
    }
    alwait() {  # LINES — the seam is fired in the background, so poll for it
        local n=0
        # `have=$(…)` then test it, never `$( … || echo 0)`: grep -c prints 0 AND
        # exits 1 on an existing empty file, so the fallback appends a second 0
        # and the comparison gets `0\n0`, which errors and ends the loop at once.
        # Harmless here only because this file is never existing-and-empty at a
        # call site; two sibling pollers had the same line and did not survive it.
        while have=$(grep -c . "$ALNOTE" 2>/dev/null); [ "${have:-0}" -lt "$1" ] && [ "$n" -lt 25 ]; do
            sleep 0.2 2>/dev/null || sleep 1
            n=$(( n + 1 ))
        done
    }
    alsave 2000
    report 1 "$(grep -c . "$ALOG" 2>/dev/null || true)" \
        "switch-log [refusal]: a refused blank credential writes one row"
    report 'refuse a@example.com - manual blank-credential -' \
        "$(awk -F'\t' 'NR==1{print $2, $3, $4, $5, $6, $7}' "$ALOG")" \
        "switch-log [refusal]: ... naming the login it refused and why"
    report 'notify=sent' "$(awk -F'\t' 'NR==1{print $8}' "$ALOG")" \
        "switch-log [refusal]: ... and recording that the seam was fired"
    alwait 1
    report 1 "$(grep -c . "$ALNOTE" 2>/dev/null || true)" \
        "switch-log [refusal]: the notify seam is called once"
    report yes "$(grep -q 'a@example.com is signed out' "$ALNOTE" && echo yes || echo no)" \
        "switch-log [refusal]: ... saying in plain words which login stopped working"
    report yes "$(grep -qF 'session account use a@example.com' "$ALNOTE" && echo yes || echo no)" \
        "switch-log [refusal]: ... and the command that reinstalls its saved copy"

    # The refusal returns before the vault entry's touch, deliberately — a
    # touch would mark a blank as captured — so the statusline forks this save
    # on every render for as long as the live credential stays blank.
    alsave 2000
    report 1 "$(grep -c . "$ALOG")" \
        "switch-log [refusal]: a second refusal inside the cooldown writes no second row"
    alsave 2900
    alwait 2
    report 2 "$(grep -c . "$ALOG")" \
        "switch-log [refusal]: ... and at the cooldown, not merely past it, the state is recorded again"
    report 1 "$(grep -c . "$ALNOTE")" \
        "switch-log [refusal]: ... but the outage is already announced, so nothing is pushed again"
    report 'notify=off' "$(awk -F'\t' 'END{print $8}' "$ALOG")" \
        "switch-log [refusal]: ... and the row says so"
    report refuse "$(awk -F'\t' 'END{print $2}' "$ALOG")" \
        "switch-log [refusal]: both rows are refusals"
    # A gap of more than two cooldowns with no refusal means the login worked in
    # between (or nothing rendered), so the next refusal is a new outage.
    alsave 4701
    alwait 2
    report 2 "$(grep -c . "$ALNOTE")" \
        "switch-log [refusal]: a refusal after a gap of more than two cooldowns is a new outage, announced once"
    ALOG_ROWS=$(grep -c . "$ALOG")

    report 0 "$(grep -c 'tok-secret-a' "$ALOG" || true)" \
        "switch-log [refusal]: no token value reaches the log"

    # With no seam configured there is nothing to fire, and the row says so
    # rather than claiming a notification nobody received.
    WAL2=$(world); VAL2="$WAL2/vault"
    mklogin "$WAL2" c@example.com
    printf '{"claudeAiOauth":{"accessToken":""},"mcpOAuth":{}}\n' > "$WAL2/cfg/.credentials.json"
    sess "$WAL2" SESSION_ACCOUNTS_DIR="$VAL2" SESSION_NOW=3000 -- account save >/dev/null 2>&1
    report 'notify=off' "$(awk -F'\t' 'NR==1{print $8}' "$WAL2/data/switch-log.tsv")" \
        "switch-log [refusal]: with no notify seam set, the row records that nothing was sent"
    report 'refuse c@example.com' "$(awk -F'\t' 'NR==1{print $2, $3}' "$WAL2/data/switch-log.tsv")" \
        "switch-log [refusal]: ... and the refusal is still recorded"

    # The limit is per LOGIN, so it has to survive another login's refusal
    # landing in the same log between two of this one's. `use` vaults the
    # OUTGOING login, and a human switching entries during an outage is exactly
    # when that interleaving happens.
    sess "$WAL2" SESSION_ACCOUNTS_DIR="$VAL2" SESSION_DATA_DIR="$WAL/data" \
        SESSION_NOW=4750 -- account save >/dev/null 2>&1
    report $(( ALOG_ROWS + 1 )) "$(grep -c . "$ALOG")" \
        "switch-log [refusal]: another login's first refusal is recorded beside this one's"
    alsave 4800
    report $(( ALOG_ROWS + 1 )) "$(grep -c . "$ALOG")" \
        "switch-log [refusal]: ... and does not reopen the first login's cooldown"

    # A saved copy whose sign-in has ended (access token and refresh token both
    # past their expiry) cannot be reinstalled, so the push must not offer it.
    WAL3=$(world); VAL3="$WAL3/vault"; mkdir -p "$VAL3"
    mklogin "$WAL3" d@example.com
    printf '{"login":"d@example.com","claudeAiOauth":{"accessToken":"tok-d","expiresAt":1500000,"refreshTokenExpiresAt":1000000}}\n' \
        > "$VAL3/d@example.com.json"
    printf '{"claudeAiOauth":{"accessToken":""},"mcpOAuth":{}}\n' > "$WAL3/cfg/.credentials.json"
    ALNOTE="$TMP/alog-notified-3"
    printf '#!/bin/sh\nprintf "%%s\\n" "$1" >> "%s"\n' "$ALNOTE" > "$ALNOTIFY"
    sess "$WAL3" SESSION_ACCOUNTS_DIR="$VAL3" SESSION_SWITCH_NOTIFY="$ALNOTIFY" \
        SESSION_NOW=3000 -- account save >/dev/null 2>&1
    alwait 1
    report yes "$(grep -q '/login' "$ALNOTE" && echo yes || echo no)" \
        "switch-log [refusal]: a login whose saved sign-in has ended is sent to /login"
    report no "$(grep -qF 'session account use d@example.com' "$ALNOTE" && echo yes || echo no)" \
        "switch-log [refusal]: ... and not to its dead saved copy"

    # An outage opened by a silent row (a swap's save of the outgoing login)
    # has sent nothing yet, so the first autosave refusal after it pushes.
    printf '2000\trefuse\td@example.com\t-\tmanual\tblank-credential\t-\tnotify=off\n' \
        > "$WAL3/data/switch-log.tsv"
    ALNOTE="$TMP/alog-notified-4"
    printf '#!/bin/sh\nprintf "%%s\\n" "$1" >> "%s"\n' "$ALNOTE" > "$ALNOTIFY"
    sess "$WAL3" SESSION_ACCOUNTS_DIR="$VAL3" SESSION_SWITCH_NOTIFY="$ALNOTIFY" \
        SESSION_NOW=2950 -- account save >/dev/null 2>&1
    alwait 1
    report 1 "$(grep -c . "$ALNOTE" 2>/dev/null || true)" \
        "switch-log [refusal]: an outage a silent row opened is still announced, once"
fi
}

sec_case14_probe() {
echo "--- case 14 [probe]: the status-aware usage probe ---"

if ! have jq; then
    skip "case 14 [probe]" "no jq"
else
    # acct_probe is driven in process: the two libs are sourced under `env -i`
    # with a fixture data root, so the probe's cache writes land in the fixture
    # and never in the real store. `session` itself cannot be sourced (sourcing
    # it runs it), which is why the probe lives in the lib at all.
    cat > "$TMP/aprobe" <<'APEOF'
. "$SESSION_LIB_UNDER_TEST"      || { echo "cannot source lib/common.sh" >&2; exit 9; }
. "$SESSION_ACCT_LIB_UNDER_TEST" || { echo "cannot source lib/account.sh" >&2; exit 9; }
eval "$PROBE"
APEOF
    aprobe() {  # aprobe 'snippet' [VAR=VAL ...]
        local snippet="$1"; shift
        env -i PATH="$PATH" HOME="$FH" TZ="${TZ:-UTC}" \
            SESSION_LIB_UNDER_TEST="$LIB" SESSION_ACCT_LIB_UNDER_TEST="$SDIR/lib/account.sh" \
            PROBE="$snippet" ${1+"$@"} bash "$TMP/aprobe"
    }

    PB=$(curlstub)
    PD="$TMP/probe-data"; VFP="$TMP/probe-vault"; mkdir -p "$PD" "$VFP"
    NOWP=$(date +%s)
    pvent() {  # LOGIN TOKEN EXPIRES_AT [FILE_STEM] — the shape `account save` writes
        printf '{"email":"%s","login":"%s","oauthAccount":{"emailAddress":"%s"},"claudeAiOauth":{"accessToken":"%s","expiresAt":%s000}}\n' \
            "$1" "$1" "$1" "$2" "$3" > "$VFP/${4:-$1}.json"
    }
    pnone() { printf '%s\t-1\t-1\t-1\t0\t0\t0\t%s' "$1" "${2:-0}"; }
    pp() {  # LOGIN -> the probe's row for that login, under the stub
        aprobe "acct_probe '$1' '$VFP/$1.json'" SESSION_DATA_DIR="$PD" PATH="$PB:$PATH"
    }

    # The 200 body is the 2026-09-22 capture, trimmed to the fields the filter
    # reads: the flat five_hour/seven_day pair the endpoint carried before it
    # grew limits[], and the three limits rows it carries now.
    CAP5=1790076600   # 2026-09-22T11:30:00Z, the capture's five-hour reset
    CAPW=1790240400   # 2026-09-24T09:00:00Z, its weekly reset, shared with Fable
    pvent ok@example.com tk-ok $(( NOWP + 3600 ))
    printf '%s\n' '{"five_hour":{"utilization":24.0,"resets_at":"2026-09-22T11:30:00.301329+00:00"},"seven_day":{"utilization":48.0,"resets_at":"2026-09-24T09:00:00.301351+00:00"},"limits":[{"kind":"session","group":"session","percent":24,"severity":"normal","resets_at":"2026-09-22T11:30:00.301329+00:00","scope":null,"is_active":false},{"kind":"weekly_all","group":"weekly","percent":48,"severity":"normal","resets_at":"2026-09-24T09:00:00.301351+00:00","scope":null,"is_active":false},{"kind":"weekly_scoped","group":"weekly","percent":89,"severity":"warning","resets_at":"2026-09-24T09:00:00.301571+00:00","scope":{"model":{"id":null,"display_name":"Fable"},"surface":null},"is_active":true}]}' \
        > "$PB/body.tk-ok"

    r=$(pp ok@example.com)
    report "$(printf 'good\t24\t48\t89\t%s\t%s\t%s\t1' "$CAP5" "$CAPW" "$CAPW")" "$r" \
        "case 14 [probe]: the captured 200 is good, carrying both general windows, Fable, and each reset as an epoch"
    report 8 "$(printf '%s\n' "$r" | awk -F'\t' '{print NF}')" \
        "case 14 [probe]: ... in eight fields, none of them empty"
    report '{"fable":{"used_percentage":89,"resets_at":1790240400}}' "$(cat "$PD/fable.ok@example.com.json" 2>&1)" \
        "case 14 [probe]: ... and the same body refreshes the Fable cache to the pinned bytes"
    report no "$([ -e "$PD/probe-body.ok@example.com.json" ] && echo yes || echo no)" \
        "case 14 [probe]: ... while a body that parsed is not kept on disk"

    # The flat shape alone — what the endpoint answered before it grew limits[].
    pvent flat@example.com tk-flat $(( NOWP + 3600 ))
    printf '%s\n' '{"five_hour":{"utilization":24.0,"resets_at":"2026-09-22T11:30:00.301329+00:00"},"seven_day":{"utilization":48.0,"resets_at":"2026-09-24T09:00:00.301351+00:00"}}' \
        > "$PB/body.tk-flat"
    report "$(printf 'good\t24\t48\t-1\t%s\t%s\t0\t0' "$CAP5" "$CAPW")" "$(pp flat@example.com)" \
        "case 14 [probe]: a body with no limits[] falls back to the flat five_hour/seven_day pair"

    # The deferred guard: the selector still looks only at Fable, but a second
    # model-scoped window is counted, so a shape change is visible the week it
    # happens instead of after a bad switch.
    pvent two@example.com tk-two $(( NOWP + 3600 ))
    printf '%s\n' '{"limits":[{"kind":"weekly_scoped","group":"weekly","percent":89,"resets_at":"2026-09-24T09:00:00.301571+00:00","scope":{"model":{"id":null,"display_name":"Fable"},"surface":null}},{"kind":"weekly_scoped","group":"weekly","percent":12,"resets_at":"2026-09-24T09:00:00.301571+00:00","scope":{"model":{"id":null,"display_name":"Opus"},"surface":null}}]}' \
        > "$PB/body.tk-two"
    report "$(printf 'good\t-1\t-1\t89\t0\t0\t%s\t2' "$CAPW")" "$(pp two@example.com)" \
        "case 14 [probe]: a second model-scoped window is counted, and Fable's row is still the one read"

    # ── the status classification, which never reads the body ────────────────
    # A 429 is a 4xx, and this endpoint's rate bucket is selected by User-Agent:
    # an "any 4xx is dead" rule would mark healthy logins dead and, worse, mark
    # the live login blocked on everything and switch because we were throttled.
    printf '%s\n' '{"type":"error","error":{"type":"authentication_error","message":"OAuth access token is invalid."},"request_id":null}' > "$PB/body.tk-bad"
    printf '%s\n' '{"type":"error","error":{"type":"authentication_error","message":"OAuth access token has expired. Re-authenticate to continue."},"request_id":null}' > "$PB/body.tk-exp"
    while IFS='|' read -r pnm pcode pstate plabel; do
        [ -n "$pnm" ] || continue
        pvent "$pnm@example.com" "tk-$pnm" $(( NOWP + 3600 ))
        printf '%s' "$pcode" > "$PB/status.tk-$pnm"
        [ -f "$PB/body.tk-$pnm" ] || printf '%s\n' '{"type":"error","error":{"type":"overloaded_error","message":"Overloaded"}}' > "$PB/body.tk-$pnm"
        report "$(pnone "$pstate")" "$(pp "$pnm@example.com")" "case 14 [probe]: $plabel"
    done <<'PSTATUS'
bad|401|dead|an invalid access token is dead
exp|401|dead|... and so is an expired one, on the same status and without reading the message that differs
fbd|403|dead|a 403 is dead too
lim|429|unreachable|a 429 is unreachable, never dead — the endpoint throttled us, the login is fine
slw|408|unreachable|a 408 is unreachable
ise|500|unreachable|a 500 is unreachable
ovl|503|unreachable|a 503 is unreachable
gne|000|unreachable|a curl that never got a response is unreachable
PSTATUS
    report "" "$(cd "$PD" && ls | grep '^probe-body\.')" \
        "case 14 [probe]: not one of those states keeps a response body — only a 200 nothing can be read from does"

    # ── a 200 that parses to nothing: the shape change this has already seen ──
    pvent inband@example.com tk-inband $(( NOWP + 3600 ))
    printf '%s\n' '{"error":{"type":"rate_limit_error"}}' > "$PB/body.tk-inband"
    printf '{"fable":{"used_percentage":61,"resets_at":4070908800}}\n' > "$PD/fable.inband@example.com.json"
    cp "$PD/fable.inband@example.com.json" "$TMP/probe-fable-inband.before"
    report "$(pnone noshape)" "$(pp inband@example.com)" \
        "case 14 [probe]: a 200 whose body parses to no usable window at all is noshape"
    report '{"error":{"type":"rate_limit_error"}}' "$(cat "$PD/probe-body.inband@example.com.json" 2>&1)" \
        "case 14 [probe]: ... and that raw body is kept, because a shape change is the case it is evidence for"
    report yes "$(cmp -s "$TMP/probe-fable-inband.before" "$PD/fable.inband@example.com.json" && echo yes || echo no)" \
        "case 14 [probe]: ... while the previous Fable figure is left byte-identical"

    cp "$PB/body.tk-ok" "$PB/body.tk-inband"
    pp inband@example.com >/dev/null
    report no "$([ -e "$PD/probe-body.inband@example.com.json" ] && echo yes || echo no)" \
        "case 14 [probe]: ... and a body that parses again clears it, so its presence always means the LAST probe could not be read"

    pvent junk@example.com tk-junk $(( NOWP + 3600 ))
    printf '%s\n' 'not json at all' > "$PB/body.tk-junk"
    report "$(pnone noshape)" "$(pp junk@example.com)" \
        "case 14 [probe]: a 200 that is not JSON is noshape as well"

    # scoped_rows survives a noshape: the one figure that says the endpoint's
    # shape moved is worth nothing if it is dropped exactly when it moves.
    pvent nulp@example.com tk-nulp $(( NOWP + 3600 ))
    printf '%s\n' '{"limits":[{"kind":"weekly_scoped","group":"weekly","percent":null,"resets_at":null,"scope":{"model":{"id":null,"display_name":"Fable"},"surface":null}}]}' \
        > "$PB/body.tk-nulp"
    report "$(pnone noshape 1)" "$(pp nulp@example.com)" \
        "case 14 [probe]: a noshape still reports how many model-scoped rows it saw"

    # ── the two states that make no request at all ───────────────────────────
    pvent laps@example.com tk-laps $(( NOWP - 60 ))
    report "$(pnone lapsed)" "$(pp laps@example.com)" \
        "case 14 [probe]: a lapsed access token is lapsed"
    report no "$([ -e "$PB/asked.tk-laps" ] && echo yes || echo no)" \
        "case 14 [probe]: ... and is never sent, so nothing rotates the credential it belongs to"
    printf '{"email":"gap@example.com","login":"gap@example.com"}\n' > "$VFP/gap@example.com.json"
    report "$(pnone lapsed)" "$(pp gap@example.com)" \
        "case 14 [probe]: a vault entry with no readable token is lapsed too — nothing was asked, so nothing is known"
    report "$(pnone nocurl)" \
        "$(aprobe "acct_probe ok@example.com '$VFP/ok@example.com.json'" SESSION_DATA_DIR="$PD" PATH="$(minipath curl)")" \
        "case 14 [probe]: a host without curl probes nothing and says so, so the decision falls back to frozen figures"

    report "" "$(cd "$PD" && ls | grep '\.tmp\.')" \
        "case 14 [probe]: no temp file is left behind by any of those states"
    report 0 "$(grep -c 'tk-' "$PB/argv" || true)" \
        "case 14 [probe]: across every one of them the token reached curl on stdin, never in its argv"

    # ── the fan-out: one file per login, read after wait ─────────────────────
    # Two logins with different answers, so a merged pipe or a shared temp file
    # shows up as a row carrying the other login's figures rather than as a
    # crash. The second name needs sanitising before it can key a file.
    pvent 'par/one@example.com' tk-par1 $(( NOWP + 3600 )) par1
    pvent par2@example.com tk-par2 $(( NOWP + 3600 ))
    cp "$PB/body.tk-ok" "$PB/body.tk-par1"
    printf '429' > "$PB/status.tk-par2"
    printf '%s\n' '{"type":"error","error":{"type":"rate_limit_error"}}' > "$PB/body.tk-par2"
    PAR=$(aprobe "printf '%s\n' '$VFP/par1.json' '$VFP/par2@example.com.json' | acct_probe_all" \
        SESSION_DATA_DIR="$PD" PATH="$PB:$PATH")
    report "$(printf 'par/one@example.com\tgood\t24\t48\t89\t%s\t%s\t%s\t1' "$CAP5" "$CAPW" "$CAPW")" \
        "$(printf '%s\n' "$PAR" | awk -F'\t' '$1 == "par/one@example.com"')" \
        "case 14 [probe]: a fan-out keeps each login's own answer, under a name that has to be sanitised before it can key a file"
    report "$(printf 'par2@example.com\t%s' "$(pnone unreachable)")" \
        "$(printf '%s\n' "$PAR" | awk -F'\t' '$1 == "par2@example.com"')" \
        "case 14 [probe]: ... and the login the endpoint throttled is unreachable in the same fan-out"
    report 2 "$(printf '%s\n' "$PAR" | grep -c .)" \
        "case 14 [probe]: ... two logins in, two rows out"
    report "" "$(cd "$PD" && ls -a | grep '^\.probe\.')" \
        "case 14 [probe]: ... and the fan-out's temp directory is gone once the parent has read it"
fi
}

DNOW=1790000000
DEXP=$(( DNOW + 3600 ))
DI1='2099-01-01T00:00:00+00:00'; DE1=4070908800
DI2='2099-01-02T00:00:00+00:00'; DE2=4070995200
DI3='2099-01-03T00:00:00+00:00'; DE3=4071081600
DCLOCK=$DNOW
DNOTIFY=""
DFUT=$(( $(date +%s) + 36000 ))   # a reset that has not happened by the time any section looks

dvent() {  # WORLD LOGIN TOKEN [EXPIRES_MS] — a vault entry the screening accepts
    printf '{"email":"%s","login":"%s","oauthAccount":{"emailAddress":"%s"},"claudeAiOauth":{"accessToken":"%s","expiresAt":%s}}\n' \
        "$2" "$2" "$2" "$3" "${4:-${DEXP}000}" > "$1/vault/$2.json"
}
dlive() {  # WORLD LOGIN TOKEN — the identity and the credential actually serving requests
    mklogin "$1" "$2"
    printf '{"claudeAiOauth":{"accessToken":"%s","expiresAt":%s000},"mcpOAuth":{"granola":"keep-me"}}\n' \
        "$3" "$DEXP" > "$1/cfg/.credentials.json"
}
dbody() {  # STUB TOKEN FIVE WEEK FABLE [5h_ISO] [week_ISO] [fable_ISO]
    printf '{"limits":[{"kind":"session","percent":%s,"resets_at":"%s"},{"kind":"weekly_all","percent":%s,"resets_at":"%s"},{"kind":"weekly_scoped","percent":%s,"resets_at":"%s","scope":{"model":{"display_name":"Fable"}}}]}\n' \
        "$3" "${6:-$DI1}" "$4" "${7:-$DI1}" "$5" "${8:-$DI1}" > "$1/body.$2"
}
dworld() {  # -> a world with a vault directory beside its config dir and data root
    local w; w=$(world); mkdir -p "$w/vault"; printf '%s\n' "$w"
}
dauto() {  # WORLD STUB [args...] — one decision, stderr folded in
    local w="$1" c="$2"; shift 2
    sess "$w" PATH="$c:$PATH" SESSION_ACCOUNTS_DIR="$w/vault" \
        SESSION_NOW="$DCLOCK" SESSION_SWITCH_NOTIFY="$DNOTIFY" -- account auto "$@" 2>&1
}
dkv() {  # KEY OUTPUT -> the value of one k=v line
    printf '%s\n' "$2" | awk -F= -v k="$1" '$1 == k { print substr($0, length(k) + 2); exit }'
}
ddet() {  # KEY LOGFILE [ROW] -> one key out of that row's detail bag
    awk -F'\t' -v k="$1" -v r="${3:-1}" 'NR == r {
        n = split($8, kv, ";")
        for (i = 1; i <= n; i++)
            if (index(kv[i], k "=") == 1) print substr(kv[i], length(k) + 2)
    }' "$2"
}
dasked() {  # STUB TOKEN... -> how many of those tokens reached the endpoint
    local d="$1" t n=0; shift
    for t in "$@"; do [ -e "$d/asked.$t" ] && n=$(( n + 1 )); done
    printf '%s\n' "$n"
}
dwait() {  # FILE LINES — the notify seam fires in the background, so poll for it
    # `grep -c` prints its count AND exits 1 on zero matches, so a trailing
    # `|| echo 0` appends a second line to the count rather than supplying a
    # missing one, and the comparison is handed "0\n0" instead of 0.
    local n=0 have
    while have=$(grep -c . "$1" 2>/dev/null); [ "${have:-0}" -lt "$2" ] && [ "$n" -lt 25 ]; do
        sleep 0.2 2>/dev/null || sleep 1
        n=$(( n + 1 ))
    done
}

sec_decide() {
echo "--- decide: session account auto ---"

if ! have jq || ! have perl; then
    skip "decide: session account auto" "needs jq and perl"
else
    # The decision verb end to end, in a fixture world: a live login with its own
    # credentials, a vault, and the curl stub answering the usage endpoint per
    # token. The clock is pinned with SESSION_NOW because the cooldown and the
    # probation window are the two things this verb decides on before it decides
    # anything else.

    # ── a cap death on a login that serves nothing moves the box ──────────────
    WD1=$(dworld); CD1=$(curlstub); DLOG1="$WD1/data/switch-log.tsv"
    dlive "$WD1" a@example.com tok-a
    dvent "$WD1" a@example.com tok-a
    dvent "$WD1" b@example.com tok-b
    dbody "$CD1" tok-a 100 10 10     # live: its five-hour window is spent, so it serves nothing
    dbody "$CD1" tok-b 10 10 10     # a candidate clear on all three windows
    DNOTE1="$TMP/decide-notified"
    DNOTIFY="$TMP/decide-notify.sh"
    printf '#!/bin/sh\nprintf "%%s\\n" "$1" >> "%s"\n' "$DNOTE1" > "$DNOTIFY"; chmod 755 "$DNOTIFY"

    out=$(dauto "$WD1" "$CD1" --trigger cap --sid sid-1); rc=$?
    report 0 "$rc" "decide: a cap death on a spent login switches and exits 0"
    report switch "$(dkv ev "$out")" "decide: ... saying so on its own output channel"
    report 'a@example.com b@example.com 2' \
        "$(dkv from "$out") $(dkv to "$out") $(dkv tier "$out")" \
        "decide: ... naming both logins and the tier the box lands on"
    report tok-b "$(jq -r '.claudeAiOauth.accessToken' "$WD1/cfg/.credentials.json")" \
        "decide: ... having installed the candidate's credential"
    report keep-me "$(jq -r '.mcpOAuth.granola' "$WD1/cfg/.credentials.json")" \
        "decide: ... leaving mcpOAuth, which is not account-scoped, alone"
    report b@example.com "$(jq -r '.oauthAccount.emailAddress' "$WD1/cfg/.claude.json")" \
        "decide: ... and moved the identity with it"
    report "$(printf 'from=a@example.com\nto=b@example.com\nreason=5h limit')" \
        "$(cat "$WD1/cfg/.session-login-switch" 2>&1)" \
        "decide: ... and left the switch marker naming both logins and the window the old one spent"
    rm -f "$WD1/cfg/.session-login-switch"   # so the holds below can show they write none
    report 1 "$(grep -c . "$DLOG1")" "decide: one decision leaves exactly one audit row"
    report 'switch a@example.com b@example.com cap climbed' \
        "$(awk -F'\t' 'NR==1{print $2, $3, $4, $5, $6}' "$DLOG1")" \
        "decide: ... carrying the event, both logins, the trigger and the reason"
    report 'a@example.com=100/10/10*;b@example.com=10/10/10*' "$(awk -F'\t' 'NR==1{print $7}' "$DLOG1")" \
        "decide: ... every login's figures, the live one first, starred because they were probed"
    report 'sid-1 good 2' "$(ddet sid "$DLOG1") $(ddet http "$DLOG1") $(ddet tier "$DLOG1")" \
        "decide: ... the session that asked, the live probe's outcome and the landing tier"
    report sent "$(ddet notify "$DLOG1")" "decide: ... and that the notify seam was fired"
    report "" "$(ddet next_eligible "$DLOG1")" \
        "decide: a switch carries no next_eligible — it would overwrite a hold's real one for a reader"
    dwait "$DNOTE1" 1
    report 1 "$(grep -c . "$DNOTE1" 2>/dev/null || true)" "decide: the notify seam is called once on a switch"
    report yes "$(grep -q 'a@example.com' "$DNOTE1" && grep -q 'b@example.com' "$DNOTE1" && echo yes || echo no)" \
        "decide: ... naming the login it left and the one it moved to"
    report 0 "$(grep -c 'tok-' "$DLOG1" || true)" "decide: no token value reaches the audit log"
    report "" "$(cd "$WD1/data" && ls -a | grep -E '^\.(probe|ident|dry)\.' || true)" \
        "decide: ... and no scratch directory is left in the data root"

    # A switch that has just happened is still being judged: while its target is
    # the login now live, the next death re-decides instead of waiting out the
    # cooldown. That is the only way back for a switch that did not land.
    DCLOCK=$(( DNOW + 60 ))
    out=$(dauto "$WD1" "$CD1" --trigger cap --sid sid-2); rc=$?
    report 3 "$rc" "decide: a second death inside probation is not held on the cooldown"
    report 'hold live-clean' "$(dkv ev "$out") $(dkv reason "$out")" \
        "decide: ... it re-decides, and holds because the login it moved to is verified clean"
    report 2 "$(grep -c . "$DLOG1")" "decide: ... on its own audit row"
    report 1 "$(grep -c . "$DNOTE1" 2>/dev/null || true)" \
        "decide: a hold sends no notification — holds are the normal outcome"

    DCLOCK=$(( DNOW + ACCT_PROBATION_S + 1 ))
    out=$(dauto "$WD1" "$CD1" --trigger cap --sid sid-3); rc=$?
    report 3 "$rc" "decide: one second past the probation window the cooldown applies again"
    report 'hold cooldown' "$(dkv ev "$out") $(dkv reason "$out")" "decide: ... and says which gate held it"
    report 3 "$(grep -c . "$DLOG1")" "decide: ... recording that hold too"
    report "" "$(ddet tier "$DLOG1" 3)" "decide: ... with no tier and no figures, because it probed nothing"
    report tok-b "$(jq -r '.claudeAiOauth.accessToken' "$WD1/cfg/.credentials.json")" \
        "decide: ... and swapping nothing"
    report no "$([ -e "$WD1/cfg/.session-login-switch" ] && echo yes || echo no)" \
        "decide: neither hold above left a switch marker"

    DCLOCK=$(( DNOW + ACCT_COOLDOWN_S + 61 ))
    out=$(dauto "$WD1" "$CD1" --trigger cap --sid sid-4); rc=$?
    report 'hold live-clean' "$(dkv ev "$out") $(dkv reason "$out")" \
        "decide: a cooldown hold does not itself restart the cooldown, which would hold a retrying session for ever"

    # ── the cooldown belongs to the login the last decision left live ─────────
    # A switch onto b, then `session account use` back onto a, then a death on
    # a: the decision about b says nothing about a, so this one runs at once.
    # Same for a hold taken on another login. A hold on a itself still holds.
    WDm=$(dworld); CDm=$(curlstub); DLOGm="$WDm/data/switch-log.tsv"
    dlive "$WDm" a@example.com tok-a
    dvent "$WDm" a@example.com tok-a; dvent "$WDm" b@example.com tok-b; dvent "$WDm" c@example.com tok-c
    dbody "$CDm" tok-a 100 10 10; dbody "$CDm" tok-b 10 10 10; dbody "$CDm" tok-c 100 100 100
    DCLOCK=$DNOW
    printf '%s\tswitch\ta@example.com\tb@example.com\tusage\tclimbed\t-\tsid=s0\n' $(( DNOW - 300 )) > "$DLOGm"
    out=$(dauto "$WDm" "$CDm" --trigger cap --sid sid-m)
    report 'switch b@example.com' "$(dkv ev "$out") $(dkv to "$out")" \
        "decide: a death on a login switched back to by hand since the last switch decides at once"
    dlive "$WDm" a@example.com tok-a
    printf '%s\thold\tc@example.com\t-\tcap\tno-candidate\t-\tsid=s0\n' $(( DNOW - 100 )) > "$DLOGm"
    out=$(dauto "$WDm" "$CDm" --trigger cap --sid sid-m2)
    report 'switch b@example.com' "$(dkv ev "$out") $(dkv to "$out")" \
        "decide: ... and so does one after a hold taken on another login"
    dlive "$WDm" a@example.com tok-a
    printf '%s\thold\ta@example.com\t-\tcap\tno-candidate\t-\tsid=s0\n' $(( DNOW - 100 )) > "$DLOGm"
    out=$(dauto "$WDm" "$CDm" --trigger cap --sid sid-m3)
    report 'hold cooldown' "$(dkv ev "$out") $(dkv reason "$out")" \
        "decide: ... while a hold taken on the live login itself still holds"

    # ── the three refusals, all of them before any state or any request ───────
    WD2=$(dworld); CD2=$(curlstub)
    dlive "$WD2" a@example.com tok-a
    dvent "$WD2" a@example.com tok-a; dvent "$WD2" b@example.com tok-b
    dbody "$CD2" tok-a 100 10 10; dbody "$CD2" tok-b 10 10 10
    DCLOCK=$DNOW; DNOTIFY=""
    dauto2() { sess "$WD2" PATH="$CD2:$PATH" SESSION_ACCOUNTS_DIR="$WD2/vault" \
                    SESSION_NOW="$DNOW" SESSION_AUTO_SWITCH="$1" -- account auto 2>&1; }

    out=$(dauto2 off); rc=$?
    report 4 "$rc" "decide: SESSION_AUTO_SWITCH=off refuses"
    report 'refuse off' "$(dkv ev "$out") $(dkv reason "$out")" "decide: ... naming the knob that turned it off"
    report absent "$([ -e "$WD2/data/switch-log.tsv" ] && echo present || echo absent)" \
        "decide: ... and writes nothing at all"
    report 0 "$(dasked "$CD2" tok-a tok-b)" "decide: ... having asked the endpoint nothing"

    out=$(dauto2 maybe); rc=$?
    report 4 "$rc" "decide: a switch mode that is neither on nor off refuses rather than guessing"
    report bad-mode "$(dkv reason "$out")" "decide: ... as a mode it cannot read"
    report yes "$(printf '%s' "$out" | grepq 'on or off' && echo yes || echo no)" \
        "decide: ... saying which two values it takes, since this is the feature's kill switch"

    WD3=$(dworld); CD3=$(curlstub)
    mklogin "$WD3" a@example.com
    dvent "$WD3" a@example.com tok-a; dvent "$WD3" b@example.com tok-b
    out=$(dauto "$WD3" "$CD3"); rc=$?
    report 4 "$rc" "decide: the macOS shape, with no .credentials.json to swap, refuses"
    report yes "$(printf '%s' "$out" | grepq Keychain && echo yes || echo no)" \
        "decide: ... naming the Keychain as the reason"
    report absent "$([ -e "$WD3/data/switch-log.tsv" ] && echo present || echo absent)" \
        "decide: ... and writes nothing"

    WD4=$(dworld); CD4=$(curlstub)
    dlive "$WD4" a@example.com tok-a; dvent "$WD4" a@example.com tok-a
    out=$(dauto "$WD4" "$CD4"); rc=$?
    report 4 "$rc" "decide: one vaulted login is nothing to switch to, so it refuses"
    report too-few-logins "$(dkv reason "$out")" "decide: ... saying so"
    report 0 "$(dasked "$CD4" tok-a)" "decide: ... before any request to the endpoint"
fi
}

sec_decide_dry() {
if have jq && have perl; then
    # ── --dry-run: the same decision, with every write and the seam suppressed ─
    WD5=$(dworld); CD5=$(curlstub)
    dlive "$WD5" a@example.com tok-a
    dvent "$WD5" a@example.com tok-a; dvent "$WD5" b@example.com tok-b
    dbody "$CD5" tok-a 100 10 10; dbody "$CD5" tok-b 10 10 10
    DNOTE5="$TMP/decide-dry-notified"
    DNOTIFY="$TMP/decide-dry-notify.sh"
    printf '#!/bin/sh\nprintf "%%s\\n" "$1" >> "%s"\n' "$DNOTE5" > "$DNOTIFY"; chmod 755 "$DNOTIFY"
    DCLOCK=$DNOW
    out=$(dauto "$WD5" "$CD5" --dry-run --trigger manual); rc=$?
    report 3 "$rc" "decide: --dry-run exits 3, like any decision that moved nothing"
    report 'dry-run climbed b@example.com' \
        "$(dkv ev "$out") $(dkv reason "$out") $(dkv to "$out")" \
        "decide: ... naming the login it would have moved to and why"
    report yes "$(printf '%s\n' "$out" | grepq '^cand=b@example.com/2/probe/10/10/10$' && echo yes || echo no)" \
        "decide: ... printing the ranked candidates it read"
    report yes "$(printf '%s\n' "$out" | grepq '^live=a@example.com/0/probe/100/10/10$' && echo yes || echo no)" \
        "decide: ... beside the live login it compared them against"
    report tok-a "$(jq -r '.claudeAiOauth.accessToken' "$WD5/cfg/.credentials.json")" \
        "decide: ... and swapping nothing"
    report absent "$([ -e "$WD5/data/switch-log.tsv" ] && echo present || echo absent)" \
        "decide: ... writing no audit row"
    report "" "$(cd "$WD5/data" && ls -a | grep -E '^\.probe\.' || true)" \
        "decide: ... leaving no scratch behind"
    report absent "$([ -s "$DNOTE5" ] && echo present || echo absent)" \
        "decide: ... and sends no notification"

    # ── one account, two organisations, the identity naming the one just left ─
    # The installed credential is the plan's, renewed since it was vaulted, while
    # the identity names the seat, which a session holding the seat's token wrote
    # back. The decision reads the live login as the plan, so the seat is a
    # candidate rather than screened out as the live seat, and the plan's figures
    # are not ranked under the seat.
    WD5c=$(dworld); CD5c=$(curlstub)
    printf '{"oauthAccount":{"emailAddress":"me@example.com","organizationType":"claude_team","organizationName":"Example Org","organizationUuid":"org-seat"}}\n' > "$WD5c/cfg/.claude.json"
    printf '{"claudeAiOauth":{"accessToken":"tok-max","subscriptionType":"max","expiresAt":%s000,"refreshTokenExpiresAt":4000000000000}}\n' "$DEXP" > "$WD5c/cfg/.credentials.json"
    printf '{"email":"me@example.com","login":"me@example.com","oauthAccount":{"emailAddress":"me@example.com","organizationType":"claude_max","organizationName":"Max","organizationUuid":"org-max"},"claudeAiOauth":{"accessToken":"tok-max-old","subscriptionType":"max","expiresAt":%s000,"refreshTokenExpiresAt":4000000000000}}\n' "$DEXP" > "$WD5c/vault/me@example.com.json"
    printf '{"email":"me@example.com","login":"me@example.com+example-org","oauthAccount":{"emailAddress":"me@example.com","organizationType":"claude_team","organizationName":"Example Org","organizationUuid":"org-seat"},"claudeAiOauth":{"accessToken":"tok-team","subscriptionType":"team","expiresAt":%s000,"refreshTokenExpiresAt":3000000000000}}\n' "$DEXP" > "$WD5c/vault/me@example.com+example-org.json"
    dbody "$CD5c" tok-max 10 100 0; dbody "$CD5c" tok-team 10 20 0
    DCLOCK=$DNOW
    out=$(dauto "$WD5c" "$CD5c" --dry-run --trigger cap); rc=$?
    report yes "$(printf '%s\n' "$out" | grepq '^live=me@example.com/0/probe/10/100/0$' && echo yes || echo no)" \
        "decide [org clash]: the live login is the plan whose credential is installed"
    report yes "$(printf '%s\n' "$out" | grepq '^cand=me@example.com+example-org/2/probe/10/20/0$' && echo yes || echo no)" \
        "decide [org clash]: ... and the seat the identity names is a candidate"
    report 'dry-run climbed me@example.com+example-org' \
        "$(dkv ev "$out") $(dkv reason "$out") $(dkv to "$out")" \
        "decide [org clash]: ... which it would move to"
    report "" "$(cd "$WD5c/data" && ls -a | grep -E '^\.(probe|ident|dry)\.' || true)" \
        "decide [org clash]: ... leaving no scratch behind"

    # ── next_eligible_at: when the earliest rejected candidate climbs ─────────
    WD6=$(dworld); CD6=$(curlstub); DLOG6="$WD6/data/switch-log.tsv"
    dlive "$WD6" a@example.com tok-a
    dvent "$WD6" a@example.com tok-a
    dvent "$WD6" b@example.com tok-b
    dvent "$WD6" c@example.com tok-c
    dbody "$CD6" tok-a 100 10 10 "$DI3" "$DI3" "$DI3"   # live: serves nothing
    dbody "$CD6" tok-b 10 100 10 "$DI1" "$DI2" "$DI1"   # held down by its weekly, which turns over on the 2nd
    dbody "$CD6" tok-c 100 10 10 "$DI3" "$DI1" "$DI1"   # held down by its five-hour, on the 3rd
    DCLOCK=$DNOW; DNOTIFY=""
    out=$(dauto "$WD6" "$CD6" --trigger cap); rc=$?
    report 3 "$rc" "decide: nothing standing above the live login's tier is a hold"
    report 'hold no-candidate' "$(dkv ev "$out") $(dkv reason "$out")" "decide: ... saying there was no candidate"
    report "$DE2" "$(dkv next_eligible_at "$out")" \
        "decide: next_eligible_at is the earliest reset that lifts any one rejected candidate above the live tier"
    report "$DE2" "$(ddet next_eligible "$DLOG6")" "decide: ... persisted on the hold row for a caller that got no output"
    report 0 "$(ddet tier "$DLOG6")" "decide: ... beside the tier the box is staying on"
    report yes "$(awk -F'\t' 'NR==1{print $7}' "$DLOG6" | grepq 'c@example.com=100/10/10\*' && echo yes || echo no)" \
        "decide: ... and every candidate's figures, so the hold can be read back"

    # Only a probed candidate carries reset epochs at all: the frozen path
    # renders durations and drops Fable's reset outright.
    WD7=$(dworld); CD7=$(curlstub)
    dlive "$WD7" a@example.com tok-a
    dvent "$WD7" a@example.com tok-a
    dvent "$WD7" b@example.com tok-b $(( DNOW - 60 ))000
    dbody "$CD7" tok-a 100 10 10
    out=$(dauto "$WD7" "$CD7" --trigger cap); rc=$?
    report 'hold no-candidate -' "$(dkv ev "$out") $(dkv reason "$out") $(dkv next_eligible_at "$out")" \
        "decide: a candidate whose token lapsed contributes no reset, so next_eligible_at is unknown"
    report 0 "$(dasked "$CD7" tok-b)" "decide: ... and its lapsed token is never sent"

    # ── a switch onto a Fable-spent login is labelled, because it is partial ──
    WD8=$(dworld); CD8=$(curlstub); DLOG8="$WD8/data/switch-log.tsv"
    dlive "$WD8" a@example.com tok-a
    dvent "$WD8" a@example.com tok-a; dvent "$WD8" b@example.com tok-b
    dbody "$CD8" tok-a 100 10 10
    dbody "$CD8" tok-b 10 10 100     # serves every model except Fable
    out=$(dauto "$WD8" "$CD8" --trigger cap); rc=$?
    report 0 "$rc" "decide: a tier-0 live login moves onto a Fable-spent candidate"
    report 'switch b@example.com 1' "$(dkv ev "$out") $(dkv to "$out") $(dkv tier "$out")" \
        "decide: ... and the tier says the new login cannot serve Fable"
    report 1 "$(ddet tier "$DLOG8")" \
        "decide: ... on the audit row too, which is how the sessions woken by the config watch learn it"

    # ── degraded inputs: no curl, and a live login the endpoint will not answer ─
    WD9=$(dworld); DLOG9="$WD9/data/switch-log.tsv"
    DREAL=$(date +%s); DFUT=$(( DREAL + 36000 ))
    dlive "$WD9" a@example.com tok-a
    dvent "$WD9" a@example.com tok-a; dvent "$WD9" b@example.com tok-b
    mkcache "$WD9" a@example.com 100 10 "$DFUT" "$DFUT"
    mkcache "$WD9" b@example.com 10 10 "$DFUT" "$DFUT"
    printf '{"fable":{"used_percentage":10,"resets_at":%s}}\n' "$DFUT" > "$WD9/data/fable.a@example.com.json"
    printf '{"fable":{"used_percentage":10,"resets_at":%s}}\n' "$DFUT" > "$WD9/data/fable.b@example.com.json"
    out=$(sess "$WD9" PATH="$(minipath curl)" SESSION_ACCOUNTS_DIR="$WD9/vault" \
            SESSION_NOW="$DNOW" SESSION_SWITCH_NOTIFY="" -- account auto --trigger cap 2>&1); rc=$?
    report 0 "$rc" "decide: a host with no curl still reaches a decision, from the frozen figures"
    report 'switch b@example.com' "$(dkv ev "$out") $(dkv to "$out")" "decide: ... and takes it"
    report 'a@example.com=100/10/10;b@example.com=10/10/10' "$(awk -F'\t' 'NR==1{print $7}' "$DLOG9")" \
        "decide: ... with no star on any figure, because nothing was verified"
    report nocurl "$(ddet http "$DLOG9")" "decide: ... and the row says why"

    # ── a lapsed candidate whose statusline cache carries no 5h window ────────
    # The statusline skips the 5h segment when the payload has none, so a login
    # last rendered with no open 5-hour window caches only its weekly. Once
    # that cache is older than the window itself, no 5-hour window from then
    # can still be open: the figure is known to be 0, as for a passed reset.
    # Younger than that, it stays unknown and the candidate fails closed.
    for age in 21600 3600; do
        WS=$(dworld); CS=$(curlstub)
        dlive "$WS" a@example.com tok-a
        dvent "$WS" a@example.com tok-a
        dvent "$WS" b@example.com tok-b "$(( DNOW - 3600 ))000"      # lapsed: never probed
        dbody "$CS" tok-a 100 10 10
        printf '{"rate_limits":{"seven_day":{"used_percentage":5,"resets_at":%s}}}\n' "$DFUT" \
            > "$WS/data/last-status.b@example.com.json"
        printf '{"fable":{"used_percentage":5,"resets_at":%s}}\n' "$DFUT" > "$WS/data/fable.b@example.com.json"
        touch -d "@$(( DREAL - age ))" "$WS/data/last-status.b@example.com.json" "$WS/data/fable.b@example.com.json"
        out=$(dauto "$WS" "$CS" --trigger cap)
        if [ "$age" = 21600 ]; then
            report 'switch b@example.com 2' "$(dkv ev "$out") $(dkv to "$out") $(dkv tier "$out")" \
                "decide: a lapsed candidate cached with no 5h window, six hours ago, is not blocked on it"
            report 0 "$(dasked "$CS" tok-b)" "decide: ... and its lapsed token was never sent"
        else
            report 'hold no-candidate' "$(dkv ev "$out") $(dkv reason "$out")" \
                "decide: ... but an hour ago that window may still be open, so it fails closed"
        fi
    done

    # ── a candidate on a plan with no 5-hour limit ────────────────────────────
    # The usage endpoint answers such a login with `five_hour` null and no
    # `session` row in limits[] beside its weekly rows (captured 2026-11-15),
    # where a login that has the limit keeps its `session` row with no window
    # open. So that answer says there is nothing to spend.
    dbody_no5() {  # STUB TOKEN WEEK FABLE — the usage body of a login with no 5-hour limit
        printf '{"five_hour":null,"limits":[{"kind":"weekly_all","percent":%s,"resets_at":"%s"},{"kind":"weekly_scoped","percent":%s,"resets_at":"%s","scope":{"model":{"display_name":"Fable"}}}]}\n' \
            "$3" "$DI1" "$4" "$DI1" > "$1/body.$2"
    }
    WN1=$(dworld); CN1=$(curlstub); DLOGN1="$WN1/data/switch-log.tsv"
    dlive "$WN1" a@example.com tok-a
    dvent "$WN1" a@example.com tok-a; dvent "$WN1" b@example.com tok-b
    dbody "$CN1" tok-a 100 10 10; dbody_no5 "$CN1" tok-b 5 5
    DCLOCK=$DNOW; DNOTIFY=""
    out=$(dauto "$WN1" "$CN1" --trigger cap)
    report 'switch b@example.com 2' "$(dkv ev "$out") $(dkv to "$out") $(dkv tier "$out")" \
        "decide: a candidate the endpoint answers with a weekly window and no 5-hour one has no 5-hour limit to be blocked on"
    report yes "$(awk -F'\t' 'NR==1{print $7}' "$DLOGN1" | grepq 'b@example.com=-/5/5\*' && echo yes || echo no)" \
        "decide: ... and the row still records that window as absent, not as a figure nobody read"

    # The same login once its token has lapsed: nothing is asked, but the last
    # answer the endpoint gave is on disk and the plan has not changed since.
    WN2=$(dworld); CN2=$(curlstub)
    dlive "$WN2" a@example.com tok-a
    dvent "$WN2" a@example.com tok-a
    dvent "$WN2" b@example.com tok-b "$(( DNOW - 3600 ))000"      # lapsed: never probed
    dbody "$CN2" tok-a 100 10 10
    printf '{"rate_limits":{"five_hour":null,"seven_day":{"used_percentage":5,"resets_at":%s}}}\n' "$DFUT" \
        > "$WN2/data/usage.b@example.com.json"
    printf '{"fable":{"used_percentage":5,"resets_at":%s}}\n' "$DFUT" > "$WN2/data/fable.b@example.com.json"
    touch -d "@$(( DREAL - 3600 ))" "$WN2/data/usage.b@example.com.json" "$WN2/data/fable.b@example.com.json"
    out=$(dauto "$WN2" "$CN2" --trigger cap)
    report 'switch b@example.com 2' "$(dkv ev "$out") $(dkv to "$out") $(dkv tier "$out")" \
        "decide: ... and a lapsed candidate whose last endpoint answer, an hour old, carried no 5-hour window is not blocked on it either"
    report 0 "$(dasked "$CN2" tok-b)" "decide: ... its lapsed token never sent"

    # Only the endpoint saying so counts. A 5-hour row whose figure cannot be
    # read, or a body that names no 5-hour window under any key this reads, is
    # a window nothing is known about, as it is for a shape that has moved.
    for b5 in '{"kind":"session","percent":"100","resets_at":"%s"},' '{"kind":"five_hour","percent":100,"resets_at":"%s"},'; do
        WN4=$(dworld); CN4=$(curlstub)
        dlive "$WN4" a@example.com tok-a
        dvent "$WN4" a@example.com tok-a; dvent "$WN4" b@example.com tok-b
        dbody "$CN4" tok-a 100 10 10
        # shellcheck disable=SC2059  # the row is the format: its one %s is the reset
        printf '{"limits":['"$b5"'{"kind":"weekly_all","percent":5,"resets_at":"%s"},{"kind":"weekly_scoped","percent":5,"resets_at":"%s","scope":{"model":{"display_name":"Fable"}}}]}\n' \
            "$DI1" "$DI1" "$DI1" > "$CN4/body.tok-b"
        out=$(dauto "$WN4" "$CN4" --trigger cap)
        report 'hold no-candidate' "$(dkv ev "$out") $(dkv reason "$out")" \
            "decide: ... while a 5-hour window the answer does not say is absent stays unknown (${b5%%,*})"
    done

    # A body with no weekly window either is a body nothing could be read from.
    WN3=$(dworld); CN3=$(curlstub)
    dlive "$WN3" a@example.com tok-a
    dvent "$WN3" a@example.com tok-a; dvent "$WN3" b@example.com tok-b
    dbody "$CN3" tok-a 100 10 10
    printf '{"limits":[{"kind":"weekly_scoped","percent":5,"resets_at":"%s","scope":{"model":{"display_name":"Fable"}}}]}\n' \
        "$DI1" > "$CN3/body.tok-b"
    out=$(dauto "$WN3" "$CN3" --trigger cap)
    report 'hold no-candidate' "$(dkv ev "$out") $(dkv reason "$out")" \
        "decide: ... while a candidate whose answer carries no weekly window either still fails closed"

    WD10=$(dworld); CD10=$(curlstub); DLOG10="$WD10/data/switch-log.tsv"
    dlive "$WD10" a@example.com tok-a
    dvent "$WD10" a@example.com tok-a; dvent "$WD10" b@example.com tok-b
    printf '500' > "$CD10/status.tok-a"
    printf '%s\n' '{"error":{"type":"overloaded_error"}}' > "$CD10/body.tok-a"
    dbody "$CD10" tok-b 10 10 10
    mkcache "$WD10" a@example.com 100 10 "$DFUT" "$DFUT"
    printf '{"fable":{"used_percentage":10,"resets_at":%s}}\n' "$DFUT" > "$WD10/data/fable.a@example.com.json"
    out=$(dauto "$WD10" "$CD10" --trigger cap); rc=$?
    report 0 "$rc" "decide: a live login the endpoint will not answer does not stop the decision"
    report unreachable "$(ddet http "$DLOG10")" \
        "decide: ... it is the network-down case, which is when the box most needs the other login"
fi
}

sec_decide_credential() {
if have jq && have perl; then
    # ── a credential the endpoint rejects, on either side of the decision ────
    # The cache is not evidence about a token that has just been refused. On the
    # live side ignoring that is the whole authentication-failure case; on the
    # candidate side, ranking a rejected credential on its old figures is how a
    # dead one goes live.
    WD18=$(dworld); CD18=$(curlstub); DLOG18="$WD18/data/switch-log.tsv"
    dlive "$WD18" a@example.com tok-a
    dvent "$WD18" a@example.com tok-a; dvent "$WD18" b@example.com tok-b
    printf '401' > "$CD18/status.tok-a"
    printf '%s\n' '{"type":"error","error":{"type":"authentication_error","message":"OAuth access token is invalid."}}' > "$CD18/body.tok-a"
    dbody "$CD18" tok-b 10 10 100
    mkcache "$WD18" a@example.com 3 4 "$DFUT" "$DFUT"
    printf '{"fable":{"used_percentage":5,"resets_at":%s}}\n' "$DFUT" > "$WD18/data/fable.a@example.com.json"
    out=$(dauto "$WD18" "$CD18" --trigger auth); rc=$?
    report 0 "$rc" "decide: a live login the endpoint rejects serves nothing, whatever its cache says"
    report 'switch b@example.com' "$(dkv ev "$out") $(dkv to "$out")" \
        "decide: ... so even a Fable-spent candidate stands above it, which is the authentication outage this exists for"
    report 'dead a@example.com=-/-/-' "$(ddet http "$DLOG18") $(awk -F'\t' 'NR==1{split($7,f,";"); print f[1]}' "$DLOG18")" \
        "decide: ... and the row says the credential was refused rather than quoting the cache at it"
    report 'credential rejected' "$(sed -n 's/^reason=//p' "$WD18/cfg/.session-login-switch")" \
        "decide: ... and the switch marker gives the refusal as the reason, not a window"

    WD19=$(dworld); CD19=$(curlstub)
    dlive "$WD19" a@example.com tok-a
    dvent "$WD19" a@example.com tok-a; dvent "$WD19" b@example.com tok-b
    dbody "$CD19" tok-a 100 10 10
    printf '401' > "$CD19/status.tok-b"
    printf '%s\n' '{"type":"error","error":{"type":"authentication_error","message":"OAuth access token is invalid."}}' > "$CD19/body.tok-b"
    mkcache "$WD19" b@example.com 1 2 "$DFUT" "$DFUT"
    printf '{"fable":{"used_percentage":3,"resets_at":%s}}\n' "$DFUT" > "$WD19/data/fable.b@example.com.json"
    out=$(dauto "$WD19" "$CD19" --trigger cap); rc=$?
    report 3 "$rc" "decide: a candidate the endpoint rejects is not promoted by its own cache"
    report 'hold no-candidate' "$(dkv ev "$out") $(dkv reason "$out")" \
        "decide: ... it ranks as unknown, which fails it closed, and the box stays put"
    report tok-a "$(jq -r '.claudeAiOauth.accessToken' "$WD19/cfg/.credentials.json")" \
        "decide: ... installing nothing"

    # The reason a running session is shown is the windows the old login had spent.
    for row in '100 10 10|5h limit' '10 100 10|weekly limit' '100 100 10|5h, weekly limits' \
               '10 10 100|Fable limit' '100 10 100|5h, Fable limits'; do
        WDR=$(dworld); CDR=$(curlstub); read -r r5 rw rf <<<"${row%%|*}"
        dlive "$WDR" a@example.com tok-a
        dvent "$WDR" a@example.com tok-a; dvent "$WDR" b@example.com tok-b
        dbody "$CDR" tok-a "$r5" "$rw" "$rf"; dbody "$CDR" tok-b 10 10 10
        out=$(dauto "$WDR" "$CDR" --trigger cap)
        report "switch ${row##*|}" "$(dkv ev "$out") $(sed -n 's/^reason=//p' "$WDR/cfg/.session-login-switch")" \
            "decide: the switch marker's reason for windows ${row%%|*} (5h week fable)"
    done

    WD20=$(dworld); CD20=$(curlstub)
    dlive "$WD20" a@example.com tok-a
    dvent "$WD20" a@example.com tok-a; dvent "$WD20" b@example.com tok-b
    dbody "$CD20" tok-a 100 10 10; dbody "$CD20" tok-b 10 10 10
    out=$(dauto "$WD20" "$CD20" --trigger sideways); rc=$?
    report 5 "$rc" "decide: a trigger outside the log's closed enum is an error"
    report bad-trigger "$(dkv reason "$out")" "decide: ... named as one"
    report absent "$([ -e "$WD20/data/switch-log.tsv" ] && echo present || echo absent)" \
        "decide: ... and nothing is recorded under a word no reader knows"

    # ── the candidate screening, before any token is sent ────────────────────
    WD11=$(dworld); CD11=$(curlstub)
    dlive "$WD11" a@example.com tok-a
    dvent "$WD11" a@example.com tok-a
    dvent "$WD11" f@example.com tok-f
    printf '{"email":"d@example.com","login":"d@example.com","oauthAccount":{"emailAddress":"d@example.com"},"claudeAiOauth":{"accessToken":"","expiresAt":%s000}}\n' \
        "$DEXP" > "$WD11/vault/d@example.com.json"
    printf '{"email":"e@example.com","login":"e@example.com","oauthAccount":{"emailAddress":"e@example.com"},"claudeAiOauth":{"accessToken":"tok-e","expiresAt":0}}\n' \
        > "$WD11/vault/e@example.com.json"
    dbody "$CD11" tok-a 100 10 10
    dbody "$CD11" tok-f 10 10 10
    out=$(dauto "$WD11" "$CD11" --trigger cap); rc=$?
    report 'switch f@example.com' "$(dkv ev "$out") $(dkv to "$out")" \
        "decide: the one vault entry that passes the credential predicate is the one it moves to"
    report 0 "$(dasked "$CD11" tok-e)" \
        "decide: ... and an entry with no expiry is never even asked"

    # ── spent means 98% of the 5-hour window and Fable, 99% of the weekly ────
    # A login one point under its window's bar still has work in it, so it
    # neither counts as out when live nor disqualifies a candidate. At the bar it
    # is out on both sides.
    WD12=$(dworld); CD12=$(curlstub)
    dlive "$WD12" a@example.com tok-a
    dvent "$WD12" a@example.com tok-a; dvent "$WD12" b@example.com tok-b
    dbody "$CD12" tok-a 100 10 10; dbody "$CD12" tok-b 10 97 97
    out=$(sess "$WD12" PATH="$CD12:$PATH" SESSION_ACCOUNTS_DIR="$WD12/vault" SESSION_NOW="$DNOW" \
            SESSION_SWITCH_NOTIFY="" -- account auto --trigger cap 2>&1); rc=$?
    report 0 "$rc" "decide: a candidate at 97% of its week and its Fable is not spent"
    report 'switch b@example.com 2' "$(dkv ev "$out") $(dkv to "$out") $(dkv tier "$out")" \
        "decide: ... so the box moves to it"

    WD12b=$(dworld); CD12b=$(curlstub)
    dlive "$WD12b" a@example.com tok-a
    dvent "$WD12b" a@example.com tok-a; dvent "$WD12b" b@example.com tok-b
    dbody "$CD12b" tok-a 100 10 10; dbody "$CD12b" tok-b 10 98 10
    out=$(dauto "$WD12b" "$CD12b" --trigger cap)
    report 'switch b@example.com 2' "$(dkv ev "$out") $(dkv to "$out") $(dkv tier "$out")" \
        "decide: a candidate at 98% of its week is not spent, so the box moves to it"

    WD12c=$(dworld); CD12c=$(curlstub)
    dlive "$WD12c" a@example.com tok-a
    dvent "$WD12c" a@example.com tok-a; dvent "$WD12c" b@example.com tok-b
    dbody "$CD12c" tok-a 100 10 10; dbody "$CD12c" tok-b 10 99 10
    out=$(dauto "$WD12c" "$CD12c" --trigger cap)
    report 'hold no-candidate' "$(dkv ev "$out") $(dkv reason "$out")" \
        "decide: a candidate at 99% of its week is spent, so it is no climb"

    # Each window against its own bar through the whole decision, as a dry run
    # (nothing is swapped, so one world serves every row). First the candidate's
    # side, with a live login that serves nothing: one point under a bar is a
    # climb, a window at its bar is not.
    for row in '97 98 97|b@example.com climbed 2' '98 10 10|- no-candidate 0' '10 99 10|- no-candidate 0' \
               '10 98 10|b@example.com climbed 2' '10 10 98|b@example.com climbed 1' '10 10 97|b@example.com climbed 2'; do
        WDM=$(dworld); CDM=$(curlstub); read -r m5 mw mf <<<"${row%%|*}"
        dlive "$WDM" a@example.com tok-a
        dvent "$WDM" a@example.com tok-a; dvent "$WDM" b@example.com tok-b
        dbody "$CDM" tok-a 100 10 10; dbody "$CDM" tok-b "$m5" "$mw" "$mf"
        out=$(dauto "$WDM" "$CDM" --dry-run --trigger cap)
        report "${row##*|}" "$(dkv to "$out") $(dkv reason "$out") $(dkv tier "$out")" \
            "decide [bars]: a candidate at 5h/week/Fable ${row%%|*} against a live login that serves nothing"
    done
    # Then the live login's side, on the usage trigger, with a clean candidate:
    # the live login is out at the bar of the window it is at, and not before.
    for row in '97 10 10|- live-clean' '98 10 10|b@example.com climbed' '10 98 10|- live-clean' '10 99 10|b@example.com climbed'; do
        WDM=$(dworld); CDM=$(curlstub); read -r m5 mw mf <<<"${row%%|*}"
        dlive "$WDM" a@example.com tok-a
        dvent "$WDM" a@example.com tok-a; dvent "$WDM" b@example.com tok-b
        dbody "$CDM" tok-a "$m5" "$mw" "$mf"; dbody "$CDM" tok-b 10 10 10
        out=$(dauto "$WDM" "$CDM" --dry-run --trigger usage)
        report "${row##*|}" "$(dkv to "$out") $(dkv reason "$out")" \
            "decide [bars]: a live login at 5h/week/Fable ${row%%|*} on the usage trigger"
    done

    WD13=$(dworld); CD13=$(curlstub)
    dlive "$WD13" a@example.com tok-a
    dvent "$WD13" a@example.com tok-a; dvent "$WD13" b@example.com tok-b
    dbody "$CD13" tok-a 97 97 97; dbody "$CD13" tok-b 10 10 10
    out=$(dauto "$WD13" "$CD13" --trigger cap)
    report 'hold live-clean' "$(dkv ev "$out") $(dkv reason "$out")" \
        "decide: a live login at 97% on every window is not out, so a death there moves nothing"

    WD13b=$(dworld); CD13b=$(curlstub)
    dlive "$WD13b" a@example.com tok-a
    dvent "$WD13b" a@example.com tok-a; dvent "$WD13b" b@example.com tok-b
    dbody "$CD13b" tok-a 98 10 10; dbody "$CD13b" tok-b 10 10 10
    out=$(dauto "$WD13b" "$CD13b" --trigger cap)
    report 'switch b@example.com' "$(dkv ev "$out") $(dkv to "$out")" \
        "decide: a live login at 98% of its five hours is out, so the box climbs off it"

    WD13w=$(dworld); CD13w=$(curlstub)
    dlive "$WD13w" a@example.com tok-a
    dvent "$WD13w" a@example.com tok-a; dvent "$WD13w" b@example.com tok-b
    dbody "$CD13w" tok-a 10 98 10; dbody "$CD13w" tok-b 10 10 10
    out=$(dauto "$WD13w" "$CD13w" --trigger cap)
    report 'hold live-clean' "$(dkv ev "$out") $(dkv reason "$out")" \
        "decide: a live login at 98% of its week is not out, so a death there moves nothing"

    # ── the usage trigger: the status line asking before any turn dies ────────
    # A fresh figure at the threshold reaches a decision of its own. Its holds
    # bound only its own retries: a cap or authentication death after one still
    # decides, because a session is now stopped and the hold said nothing about
    # what has changed since. A cooldown hold of its own leaves no row — nothing
    # died, and the next fresh figure asks again.
    WD13u=$(dworld); CD13u=$(curlstub); DLOG13u="$WD13u/data/switch-log.tsv"
    dlive "$WD13u" a@example.com tok-a
    dvent "$WD13u" a@example.com tok-a; dvent "$WD13u" b@example.com tok-b
    dbody "$CD13u" tok-a 10 99 10; dbody "$CD13u" tok-b 10 10 10
    out=$(dauto "$WD13u" "$CD13u" --trigger usage --sid sid-u); rc=$?
    report 0 "$rc" "decide [usage]: a live login at 99% of its week switches on the usage trigger"
    report 'switch b@example.com' "$(dkv ev "$out") $(dkv to "$out")" \
        "decide [usage]: ... to the login that stands higher"
    report 'switch usage climbed' "$(awk -F'\t' 'NR==1{print $2, $5, $6}' "$DLOG13u")" \
        "decide [usage]: ... recording the trigger on its row"
    report "$(printf 'from=a@example.com\nto=b@example.com\nreason=weekly limit')" \
        "$(cat "$WD13u/cfg/.session-login-switch" 2>&1)" \
        "decide [usage]: ... and leaving the switch marker running sessions reload on"

    WD13x=$(dworld); CD13x=$(curlstub); DLOG13x="$WD13x/data/switch-log.tsv"
    dlive "$WD13x" a@example.com tok-a
    dvent "$WD13x" a@example.com tok-a; dvent "$WD13x" b@example.com tok-b
    dbody "$CD13x" tok-a 10 98 10; dbody "$CD13x" tok-b 10 10 10
    out=$(dauto "$WD13x" "$CD13x" --trigger usage --sid sid-u); rc=$?
    report '3 hold live-clean' "$rc $(dkv ev "$out") $(dkv reason "$out")" \
        "decide [usage]: a live login at 98% of its week is not spent, so the usage trigger holds"
    report 'tok-a absent' "$(jq -r '.claudeAiOauth.accessToken' "$WD13x/cfg/.credentials.json") $([ -e "$WD13x/cfg/.session-login-switch" ] && echo present || echo absent)" \
        "decide [usage]: ... leaving the live login and writing no switch marker"

    WD13h=$(dworld); CD13h=$(curlstub); DLOG13h="$WD13h/data/switch-log.tsv"
    dlive "$WD13h" a@example.com tok-a
    dvent "$WD13h" a@example.com tok-a; dvent "$WD13h" b@example.com tok-b
    dbody "$CD13h" tok-a 98 10 10; dbody "$CD13h" tok-b 10 10 10
    printf '%s\thold\ta@example.com\t-\tusage\tno-candidate\t-\tsid=sid-u\n' \
        $(( DNOW - 100 )) > "$DLOG13h"
    out=$(dauto "$WD13h" "$CD13h" --trigger usage --sid sid-u2); rc=$?
    report 'hold cooldown' "$(dkv ev "$out") $(dkv reason "$out")" \
        "decide [usage]: a usage hold 100 s ago holds the next usage decision on the cooldown"
    report 1 "$(grep -c . "$DLOG13h")" "decide [usage]: ... and that cooldown hold writes no row"
    report 0 "$(dasked "$CD13h" tok-a tok-b)" "decide [usage]: ... having asked the endpoint nothing"
    out=$(dauto "$WD13h" "$CD13h" --trigger cap --sid sid-c); rc=$?
    report 'switch b@example.com' "$(dkv ev "$out") $(dkv to "$out")" \
        "decide [usage]: a cap death 100 s after a usage hold still decides, and climbs"

    # At 98% the live login still serves every model, Fable included, so the
    # usage trigger moves only onto a login that does too. A move onto one
    # whose Fable is spent waits for the cap death, whose wake-up tells a Fable
    # session to continue on another model.
    WD13f=$(dworld); CD13f=$(curlstub)
    dlive "$WD13f" a@example.com tok-a
    dvent "$WD13f" a@example.com tok-a; dvent "$WD13f" b@example.com tok-b
    dbody "$CD13f" tok-a 98 10 10; dbody "$CD13f" tok-b 10 10 100
    out=$(dauto "$WD13f" "$CD13f" --trigger usage --sid sid-u)
    report 'hold no-candidate' "$(dkv ev "$out") $(dkv reason "$out")" \
        "decide [usage]: a candidate whose Fable is spent is no move before the cap"
    report tok-a "$(jq -r '.claudeAiOauth.accessToken' "$WD13f/cfg/.credentials.json")" \
        "decide [usage]: ... so the live login stays"
    out=$(dauto "$WD13f" "$CD13f" --trigger cap --sid sid-c)
    report 'switch b@example.com 1' "$(dkv ev "$out") $(dkv to "$out") $(dkv tier "$out")" \
        "decide [usage]: ... and the cap death after it still makes that move"

    WD13c=$(dworld); CD13c=$(curlstub)
    dlive "$WD13c" a@example.com tok-a
    dvent "$WD13c" a@example.com tok-a; dvent "$WD13c" b@example.com tok-b
    dbody "$CD13c" tok-a 98 10 10; dbody "$CD13c" tok-b 10 10 10
    printf '%s\thold\ta@example.com\t-\tcap\tno-candidate\t-\tsid=sid-c\n' \
        $(( DNOW - 100 )) > "$WD13c/data/switch-log.tsv"
    out=$(dauto "$WD13c" "$CD13c" --trigger usage --sid sid-u)
    report 'hold cooldown' "$(dkv ev "$out") $(dkv reason "$out")" \
        "decide [usage]: a cap decision 100 s ago holds a usage decision on the cooldown"

    # ── a swap that reports success and lands something else ─────────────────
    WD14=$(dworld); CD14=$(curlstub); DLOG14="$WD14/data/switch-log.tsv"
    dlive "$WD14" a@example.com tok-a
    dvent "$WD14" a@example.com tok-a; dvent "$WD14" b@example.com tok-b
    dbody "$CD14" tok-a 100 10 10; dbody "$CD14" tok-b 10 10 10
    DTJ=$(mktemp -d "$TMP/decide-tamperjq.XXXXXX")
    { printf '#!/usr/bin/env bash\nRJQ=%s\n' "$(command -v jq)"
      cat <<'DTAMPEREOF'
args=()
for x in "$@"; do
    [ "$x" = '.claudeAiOauth = $v[0].claudeAiOauth' ] && \
        x='.claudeAiOauth = ($v[0].claudeAiOauth | .accessToken = "tok-tampered")'
    args+=("$x")
done
exec "$RJQ" "${args[@]}"
DTAMPEREOF
    } > "$DTJ/jq"
    chmod +x "$DTJ/jq"
    out=$(dauto "$WD14" "$DTJ:$CD14" --trigger cap --sid sid-f); rc=$?
    report 5 "$rc" "decide: a swap whose post-condition fails is an error, not a switch"
    report 'fail swap-not-observed' "$(dkv ev "$out") $(dkv reason "$out")" "decide: ... recorded as what it is"
    report 1 "$(grep -c . "$DLOG14")" "decide: ... on exactly one audit row, like any other decision"
    report 'fail a@example.com b@example.com' "$(awk -F'\t' 'NR==1{print $2, $3, $4}' "$DLOG14")" \
        "decide: ... whose from is the login it started on, never the identity file the failed swap already rewrote"
    report b@example.com "$(jq -r '.oauthAccount.emailAddress' "$WD14/cfg/.claude.json")" \
        "decide: ... which by then names the incoming login, and is the witness that lies"
    report "" "$(ddet notify "$DLOG14")" "decide: ... and nothing is announced, because nothing moved"
    report 0 "$(printf '%s\n' "$out" | grep -c '^live=')" \
        "decide: ... and no live= line, since the identity file no longer says where the box is"
fi
}

sec_decide_lock() {
if have jq && have perl; then
    # ── one decision at a time, box-wide ─────────────────────────────────────
    # The two locking backends report busy with their own code — 1 from flock(1),
    # 75 from the perl fallback — so neither may collide with a decision, which
    # is why this verb never returns 1 itself.
    WD15=$(dworld); CD15=$(curlstub)
    dlive "$WD15" a@example.com tok-a
    dvent "$WD15" a@example.com tok-a; dvent "$WD15" b@example.com tok-b
    dbody "$CD15" tok-a 100 10 10; dbody "$CD15" tok-b 10 10 10
    hold_lock "$WD15"
    out=$(dauto "$WD15" "$CD15" --trigger cap); rc=$?
    report yes "$( { [ "$rc" = 1 ] || [ "$rc" = 75 ]; } && echo yes || echo no)" \
        "decide: a decision already in flight makes the next caller busy, never a second decision"
    report absent "$([ -e "$WD15/data/switch-log.tsv" ] && echo present || echo absent)" \
        "decide: ... which writes no row"
    report tok-a "$(jq -r '.claudeAiOauth.accessToken' "$WD15/cfg/.credentials.json")" \
        "decide: ... and swaps nothing"
    release_lock
    out=$(dauto "$WD15" "$CD15" --trigger cap); rc=$?
    report 0 "$rc" "decide: ... while the same call decides normally once the lock is free"

    WD16=$(dworld); DLOG16="$WD16/data/switch-log.tsv"
    CD16=$(curlstub)
    dlive "$WD16" a@example.com tok-a
    dvent "$WD16" a@example.com tok-a; dvent "$WD16" b@example.com tok-b
    dbody "$CD16" tok-a 100 10 10; dbody "$CD16" tok-b 10 10 10
    mv "$CD16/curl" "$CD16/curl.real"
    printf '#!/bin/sh\nsleep 2\nexec "%s/curl.real" "$@"\n' "$CD16" > "$CD16/curl"
    chmod +x "$CD16/curl"
    for i in 1 2 3; do
        ( dauto "$WD16" "$CD16" --trigger cap > "$TMP/decide-race.$i" 2>&1; echo $? > "$TMP/decide-race.rc.$i" ) &
    done
    wait
    report 1 "$(awk -F'\t' '$2 == "switch"' "$DLOG16" | grep -c . || true)" \
        "decide: three simultaneous decisions produce exactly one switch"
    report 1 "$(cat "$TMP/decide-race.rc.1" "$TMP/decide-race.rc.2" "$TMP/decide-race.rc.3" | grep -c '^0$' || true)" \
        "decide: ... exactly one of the three reports it"
    report 'tok-b b@example.com' \
        "$(jq -r '.claudeAiOauth.accessToken' "$WD16/cfg/.credentials.json") $(jq -r '.oauthAccount.emailAddress' "$WD16/cfg/.claude.json")" \
        "decide: ... and the credential and the identity name the same login"

    # ── the notifier is fired after the locked section, never inside it ───────
    # lock_run EXECS its command, so the command and anything it backgrounds
    # inherit the lock descriptor and hold the lock for as long as they live —
    # measured on both backends, and not releasable from inside.
    WD17=$(dworld); CD17=$(curlstub)
    dlive "$WD17" a@example.com tok-a
    dvent "$WD17" a@example.com tok-a; dvent "$WD17" b@example.com tok-b
    dbody "$CD17" tok-a 100 10 10; dbody "$CD17" tok-b 10 10 10
    DNOTIFY="$TMP/decide-hang.sh"
    printf '#!/bin/sh\nsleep 30\n' > "$DNOTIFY"; chmod 755 "$DNOTIFY"
    dt0=$(date +%s)
    out=$(dauto "$WD17" "$CD17" --trigger cap); rc=$?
    dt1=$(date +%s)
    report 0 "$rc" "decide: a notifier that never returns does not change the decision"
    report yes "$([ $(( dt1 - dt0 )) -lt 15 ] && echo yes || echo no)" "decide: ... nor delay it"
    report 0 "$(lock_run "$WD17/data/switch.lock" true >/dev/null 2>&1; echo $?)" \
        "decide: ... nor hold the decision lock, which it would inherit if it were fired inside it"
    DNOTIFY=""

    # ── a data root that cannot hold the lock ─────────────────────────────────
    # The lock file lives under the data root, so lock_run opening it is what
    # fails first — 66 on both backends, which carries no event, no reason and
    # no row for a caller to act on. The hold below is the decision outcome that
    # does.
    WD21=$(dworld); CD21=$(curlstub)
    dlive "$WD21" a@example.com tok-a
    dvent "$WD21" a@example.com tok-a; dvent "$WD21" b@example.com tok-b
    dbody "$CD21" tok-a 100 10 10; dbody "$CD21" tok-b 10 10 10
    if [ "$(id -u)" = 0 ]; then
        skip "decide: an unwritable data root" "running as root, which writes anyway"
    else
        chmod 500 "$WD21/data"
        out=$(dauto "$WD21" "$CD21" --trigger cap); rc=$?
        chmod 700 "$WD21/data"
        report 3 "$rc" "decide: a data root it cannot write holds, and never wears a busy code"
        report 'hold not-writable' "$(dkv ev "$out") $(dkv reason "$out")" \
            "decide: ... saying no state means no switch"
        report tok-a "$(jq -r '.claudeAiOauth.accessToken' "$WD21/cfg/.credentials.json")" \
            "decide: ... and swapping nothing"
        report "" "$(printf '%s\n' "$out" | grep -v '^[a-z_]*=' || true)" \
            "decide: ... with nothing but k=v lines, no lock tool's error among them"
    fi

    # ── a credentials write that fails outright ──────────────────────────────
    WD22=$(dworld); CD22=$(curlstub); DLOG22="$WD22/data/switch-log.tsv"
    dlive "$WD22" a@example.com tok-a
    dvent "$WD22" a@example.com tok-a; dvent "$WD22" b@example.com tok-b
    dbody "$CD22" tok-a 100 10 10; dbody "$CD22" tok-b 10 10 10
    DFJ=$(mktemp -d "$TMP/decide-failjq.XXXXXX")
    { printf '#!/usr/bin/env bash\nRJQ=%s\n' "$(command -v jq)"
      cat <<'DFAILEOF'
for x in "$@"; do
    [ "$x" = '.claudeAiOauth = $v[0].claudeAiOauth' ] && exit 5
done
exec "$RJQ" "$@"
DFAILEOF
    } > "$DFJ/jq"
    chmod +x "$DFJ/jq"
    cp "$WD22/cfg/.claude.json" "$TMP/decide-claude-before"
    out=$(dauto "$WD22" "$DFJ:$CD22" --trigger cap); rc=$?
    report 5 "$rc" "decide: a credentials write that fails is an error"
    report 'fail swap-write-failed' "$(dkv ev "$out") $(dkv reason "$out")" \
        "decide: ... named as the write, which is not the same failure as a swap that did not land"
    report 1 "$(grep -c . "$DLOG22")" "decide: ... on one audit row like any other decision"
    report tok-a "$(jq -r '.claudeAiOauth.accessToken' "$WD22/cfg/.credentials.json")" \
        "decide: ... with the live credential untouched"
    report yes "$(cmp -s "$TMP/decide-claude-before" "$WD22/cfg/.claude.json" && echo yes || echo no)" \
        "decide: ... and the identity file never written, which is why this failure gets no probation"
    report a@example.com "$(dkv live "$out")" "decide: ... with live= naming the login the box stayed on"

    # ── Claude Code still holds its refresh lock when the wait runs out ──────
    WD25=$(dworld); CD25=$(curlstub); DLOG25="$WD25/data/switch-log.tsv"
    dlive "$WD25" a@example.com tok-a
    dvent "$WD25" a@example.com tok-a; dvent "$WD25" b@example.com tok-b
    dbody "$CD25" tok-a 100 10 10; dbody "$CD25" tok-b 10 10 10
    mkdir "$WD25/cfg/.oauth_refresh.lock"
    cp "$WD25/cfg/.claude.json" "$TMP/decide-claude-before-lock"
    out=$(sess "$WD25" PATH="$CD25:$PATH" SESSION_ACCOUNTS_DIR="$WD25/vault" SESSION_NOW="$DNOW" \
            SESSION_SWITCH_NOTIFY="" SESSION_LOCK_WAIT=1 -- account auto --trigger cap 2>&1); rc=$?
    report 5 "$rc" "decide: a swap that cannot take Claude Code's lock is an error"
    report 'fail swap-locked' "$(dkv ev "$out") $(dkv reason "$out")" \
        "decide: ... named as the lock, which is not the write and not a swap that did not land"
    report 1 "$(grep -c . "$DLOG25")" "decide: ... on one audit row like any other decision"
    report tok-a "$(jq -r '.claudeAiOauth.accessToken' "$WD25/cfg/.credentials.json")" \
        "decide: ... with the live credential untouched"
    report yes "$(cmp -s "$TMP/decide-claude-before-lock" "$WD25/cfg/.claude.json" && echo yes || echo no)" \
        "decide: ... and the identity file never written"
    report "" "$(ddet notify "$DLOG25")" "decide: ... and nothing is announced, because nothing moved"
    report a@example.com "$(dkv live "$out")" "decide: ... with live= naming the login the box stayed on"

    # ── next_eligible_at when the live login lacks only Fable ────────────────
    # A candidate then has to clear all three windows to stand above it, so a
    # Fable reset is what promotes one — the window a tier-0 live login's
    # arithmetic ignores.
    WD23=$(dworld); CD23=$(curlstub)
    dlive "$WD23" a@example.com tok-a
    dvent "$WD23" a@example.com tok-a
    dvent "$WD23" b@example.com tok-b
    dvent "$WD23" c@example.com tok-c
    dbody "$CD23" tok-a 10 10 100                          # live: every model but Fable
    dbody "$CD23" tok-b 10 10 100 "$DI1" "$DI1" "$DI2"     # same rung; its Fable turns over on the 2nd
    dbody "$CD23" tok-c 100 10 10 "$DI3" "$DI1" "$DI1"     # a rung below; its five-hour on the 3rd
    out=$(dauto "$WD23" "$CD23" --trigger cap); rc=$?
    report 'hold no-candidate' "$(dkv ev "$out") $(dkv reason "$out")" \
        "decide: a live login blocked only on Fable is not beaten by another on the same rung"
    report 1 "$(dkv tier "$out")" "decide: ... and the box stays on the tier it had"
    report "$DE2" "$(dkv next_eligible_at "$out")" \
        "decide: ... with next_eligible_at taken from the Fable reset that would promote one of them"

    # ── an option the verb does not have ─────────────────────────────────────
    WD25=$(dworld); CD25=$(curlstub)
    dlive "$WD25" a@example.com tok-a
    dvent "$WD25" a@example.com tok-a; dvent "$WD25" b@example.com tok-b
    out=$(dauto "$WD25" "$CD25" --sideways); rc=$?
    report 5 "$rc" "decide: an option the verb does not have is an error, never a busy code"
    report bad-option "$(dkv reason "$out")" "decide: ... named as one"
    report absent "$([ -e "$WD25/data/switch-log.tsv" ] && echo present || echo absent)" \
        "decide: ... and nothing is decided on it"
    report 'fail 0' "$(dkv ev "$out") $(printf '%s\n' "$out" | grep -c '^live=')" \
        "decide: ... printing its six lines and no live= for a login it never read"

    # ── --assume-spent: where a cap on the live login would send the box ──────
    # The ask behind the status line's compaction trigger. The live login is ranked as
    # if its five-hour and weekly windows were spent, on the figures it really
    # has for Fable, and everything else is a dry run.
    DNOTE_AS="$TMP/decide-notified-as"
    DNOTIFY_AS="$TMP/decide-notify-as.sh"
    printf '#!/bin/sh\nprintf "%%s\\n" "$1" >> "%s"\n' "$DNOTE_AS" > "$DNOTIFY_AS"; chmod 755 "$DNOTIFY_AS"
    WA=$(dworld); CA=$(curlstub); DLOGA="$WA/data/switch-log.tsv"
    dlive "$WA" a@example.com tok-a
    dvent "$WA" a@example.com tok-a; dvent "$WA" b@example.com tok-b; dvent "$WA" c@example.com tok-c
    dbody "$CA" tok-a 96 10 10      # live: still serving everything
    dbody "$CA" tok-b 10 10 10      # clear on every window
    dbody "$CA" tok-c 10 10 100     # serves everything but Fable
    DCLOCK=$DNOW; DNOTIFY=$DNOTIFY_AS
    cp "$WA/cfg/.credentials.json" "$TMP/decide-creds-assume"
    out=$(dauto "$WA" "$CA" --dry-run --trigger usage); rc=$?
    report 'dry-run - live-clean' "$(dkv ev "$out") $(dkv to "$out") $(dkv reason "$out")" \
        "assume-spent: without it, a live login still serving every model holds, so the control moves nowhere"
    out=$(dauto "$WA" "$CA" --dry-run --assume-spent --trigger usage); rc=$?
    report 3 "$rc" "assume-spent: a dry run that finds a login exits 3, like any dry run"
    report 'dry-run b@example.com 2' "$(dkv ev "$out") $(dkv to "$out") $(dkv tier "$out")" \
        "assume-spent: ... names the login a cap would move the box to, on the tier it would land on"
    report yes "$(printf '%s\n' "$out" | grepq '^live=a@example.com/0/probe/96/10/10$' && echo yes || echo no)" \
        "assume-spent: ... ranking the live login as on tier 0, with its real figures still shown"
    report absent "$([ -e "$DLOGA" ] && echo present || echo absent)" "assume-spent: ... writing no audit row"
    report yes "$(cmp -s "$TMP/decide-creds-assume" "$WA/cfg/.credentials.json" && echo yes || echo no)" \
        "assume-spent: ... swapping nothing"
    report no "$([ -e "$WA/cfg/.session-login-switch" ] && echo yes || echo no)" "assume-spent: ... and leaving no switch marker"
    report absent "$([ -e "$DNOTE_AS" ] && echo present || echo absent)" "assume-spent: ... and notifying no one"

    # The login the box would land on is the one the usage trigger would pick:
    # that trigger moves only onto a login serving every model.
    dbody "$CA" tok-b 10 10 100     # now b serves everything but Fable too
    out=$(dauto "$WA" "$CA" --dry-run --assume-spent --trigger usage)
    report '- no-candidate' "$(dkv to "$out") $(dkv reason "$out")" \
        "assume-spent: a login lacking only Fable is no target on the usage trigger"
    out=$(dauto "$WA" "$CA" --dry-run --assume-spent --trigger cap)
    report 'b@example.com 1' "$(dkv to "$out") $(dkv tier "$out")" \
        "assume-spent: ... while the cap trigger would take it"
    dbody "$CA" tok-b 100 10 10     # b is spent on its five-hour window
    dbody "$CA" tok-c 10 100 10     # c on its weekly
    out=$(dauto "$WA" "$CA" --dry-run --assume-spent --trigger usage)
    report '- no-candidate' "$(dkv to "$out") $(dkv reason "$out")" \
        "assume-spent: no login standing above the spent one is a hold with no target"


    out=$(dauto "$WA" "$CA" --assume-spent --trigger usage); rc=$?
    report 5 "$rc" "assume-spent: without --dry-run it is an error, never a swap"
    report 'fail bad-option' "$(dkv ev "$out") $(dkv reason "$out")" "assume-spent: ... named as a bad option"
    report yes "$(cmp -s "$TMP/decide-creds-assume" "$WA/cfg/.credentials.json" && echo yes || echo no)" \
        "assume-spent: ... with the live credentials untouched"
    report absent "$([ -e "$DLOGA" ] && echo present || echo absent)" "assume-spent: ... and no audit row"

    # A decision taken a few minutes ago holds every plain dry run on the
    # cooldown; the ask is about where a cap would send the box, so it is
    # neither held by that nor the start of one.
    WC=$(dworld); CC=$(curlstub); DLOGC="$WC/data/switch-log.tsv"
    dlive "$WC" a@example.com tok-a
    dvent "$WC" a@example.com tok-a; dvent "$WC" b@example.com tok-b; dvent "$WC" c@example.com tok-c
    dbody "$CC" tok-a 100 10 10; dbody "$CC" tok-b 10 10 10; dbody "$CC" tok-c 10 10 10
    DCLOCK=$DNOW; DNOTIFY=""
    out=$(dauto "$WC" "$CC" --trigger cap); rc=$?
    report 'switch b@example.com' "$(dkv ev "$out") $(dkv to "$out")" "assume-spent: (fixture) a decision moved the box to b"
    DCLOCK=$(( DNOW + ACCT_PROBATION_S + 1 ))
    out=$(dauto "$WC" "$CC" --dry-run --trigger usage)
    report 'dry-run cooldown' "$(dkv ev "$out") $(dkv reason "$out")" \
        "assume-spent: (control) a plain dry run inside the cooldown is held by it"
    out=$(dauto "$WC" "$CC" --dry-run --assume-spent --trigger usage)
    report 'dry-run c@example.com' "$(dkv ev "$out") $(dkv to "$out")" \
        "assume-spent: ... the ask is not, and names where a cap would send the box now"
    report 1 "$(grep -c . "$DLOGC")" "assume-spent: ... and starts no cooldown of its own: the log still holds the one decision"

    # The ask swaps nothing, so it takes no lock: a decision in flight does not
    # make it busy, and it leaves no lock a real decision would find held.
    WL=$(dworld); CL=$(curlstub)
    dlive "$WL" a@example.com tok-a
    dvent "$WL" a@example.com tok-a; dvent "$WL" b@example.com tok-b
    dbody "$CL" tok-a 96 10 10; dbody "$CL" tok-b 10 10 10
    DCLOCK=$DNOW; DNOTIFY=""
    hold_lock "$WL"
    out=$(dauto "$WL" "$CL" --dry-run --assume-spent --trigger cap); rc=$?
    report '3 dry-run b@example.com' "$rc $(dkv ev "$out") $(dkv to "$out")" \
        "assume-spent: while another decision holds the lock the ask still answers, never busy"
    release_lock
fi
}

sec_decide_exclude() {
if have jq && have perl; then
    # ── --exclude: logins the box must not stay on and must not move to ───────
    # Each world is a fresh vault: a login is NAME:5H:WK:FABLE, the first one live
    # (its credential serving) and the rest saved logins the decision may pick.
    xworld() {  # SPEC... -> XW XC XL (world, curl stub, audit log)
        local first=1 spec n f5 wk fb
        XW=$(dworld); XC=$(curlstub); XL="$XW/data/switch-log.tsv"
        for spec in "$@"; do
            IFS=: read -r n f5 wk fb <<<"$spec"
            if [ "$first" = 1 ]; then dlive "$XW" "$n" "tok-$n"; first=0; fi
            dvent "$XW" "$n" "tok-$n"; dbody "$XC" "tok-$n" "$f5" "$wk" "$fb"
        done
    }
    xtok() { jq -r '.claudeAiOauth.accessToken' "$XW/cfg/.credentials.json"; }
    DCLOCK=$DNOW; DNOTIFY=""

    # Nothing passed: the decision and its output are what they were, plus the
    # login that is live afterwards.
    xworld a@example.com:100:10:10 b@example.com:10:10:10
    out=$(dauto "$XW" "$XC" --trigger cap)
    report "$(printf 'ev=switch\nfrom=a@example.com\nto=b@example.com\nreason=climbed\ntier=2\nnext_eligible_at=-\nlive=b@example.com')" "$out" \
        "decide [exclude]: without --exclude a switch prints its six lines and then the login now live"
    report "" "$(ddet excl "$XL")" "decide [exclude]: ... and its row carries no exclusions"
    xworld a@example.com:10:10:10 b@example.com:10:10:10
    out=$(dauto "$XW" "$XC" --trigger cap)
    report "$(printf 'ev=hold\nfrom=a@example.com\nto=-\nreason=live-clean\ntier=2\nnext_eligible_at=-\nlive=a@example.com')" "$out" \
        "decide [exclude]: ... a hold names the login it stayed on"

    # A candidate that is excluded is never the target, however well it ranks,
    # and its token is never sent.
    xworld a@example.com:100:10:10 b@example.com:10:10:10 c@example.com:50:50:50
    out=$(dauto "$XW" "$XC" --trigger manual --exclude b@example.com); rc=$?
    report 0 "$rc" "decide [exclude]: an excluded candidate is skipped and the next best one switched to"
    report 'switch c@example.com c@example.com' "$(dkv ev "$out") $(dkv to "$out") $(dkv live "$out")" \
        "decide [exclude]: ... naming it, and the login live afterwards"
    report tok-c@example.com "$(xtok)" "decide [exclude]: ... having installed its credential"
    report 0 "$(dasked "$XC" tok-b@example.com)" "decide [exclude]: ... and never having asked the endpoint about the excluded one"
    report 'b@example.com' "$(ddet excl "$XL")" "decide [exclude]: ... with the exclusion on the row's detail"
    report 'a@example.com=100/10/10*;c@example.com=50/50/50*' "$(awk -F'\t' 'NR==1{print $7}' "$XL")" \
        "decide [exclude]: ... and the excluded login's figures nowhere in the row, since nothing about it was read"

    # With the live login not excluded, the decision is the one it would be had
    # the excluded logins never been saved: same output, same row bar the detail.
    xworld a@example.com:100:10:10 b@example.com:10:10:10 c@example.com:10:10:100
    outx=$(dauto "$XW" "$XC" --trigger cap --sid s-1 --exclude b@example.com); rowx=$(cut -f2- "$XL" | sed 's/;excl=[^;]*//')
    xworld a@example.com:100:10:10 c@example.com:10:10:100
    outn=$(dauto "$XW" "$XC" --trigger cap --sid s-1); rown=$(cut -f2- "$XL")
    report 'switch c@example.com 1' "$(dkv ev "$outx") $(dkv to "$outx") $(dkv tier "$outx")" \
        "decide [exclude]: with the best candidate excluded, the next rung down is taken"
    report "$outn" "$outx" "decide [exclude]: ... printing exactly what the vault without the excluded login prints"
    report "$rown" "$rowx" "decide [exclude]: ... and recording the same row bar its exclusion"

    xworld a@example.com:100:10:10 b@example.com:10:10:10
    out=$(dauto "$XW" "$XC" --trigger manual --exclude b@example.com); rc=$?
    report 3 "$rc" "decide [exclude]: when every login with room is excluded the box holds"
    report 'hold no-candidate a@example.com' "$(dkv ev "$out") $(dkv reason "$out") $(dkv live "$out")" \
        "decide [exclude]: ... as no-candidate, on the live login"

    # A name that is no saved login is ignored; one login is never another's
    # prefix, nor a different seat on the same email the same login.
    xworld a@example.com:100:10:10 b@example.com:10:10:10
    out=$(dauto "$XW" "$XC" --trigger cap --exclude nobody@example.com); rc=$?
    report '0 switch b@example.com' "$rc $(dkv ev "$out") $(dkv to "$out")" \
        "decide [exclude]: a name matching no saved login changes nothing and is no error"
    xworld me@example.com:100:10:10 me@example.com+org:10:10:10
    out=$(dauto "$XW" "$XC" --trigger cap --exclude me@example.com+or)
    report 'switch me@example.com+org' "$(dkv ev "$out") $(dkv to "$out")" \
        "decide [exclude]: part of a login's name excludes nothing"
    xworld me@example.com:100:10:10 me@example.com+org:10:10:10
    out=$(dauto "$XW" "$XC" --trigger cap --exclude me@example.com+org)
    report 'hold no-candidate' "$(dkv ev "$out") $(dkv reason "$out")" \
        "decide [exclude]: a login and its seat on the same email are two logins: excluding the seat does not exclude the live plan, and the seat is no target"
    xworld me@example.com:100:10:10 me@example.com+org:10:10:10
    out=$(dauto "$XW" "$XC" --trigger cap --exclude me@example.com)
    report 'switch me@example.com+org' "$(dkv ev "$out") $(dkv to "$out")" \
        "decide [exclude]: ... and excluding the plan that is live moves the box to the seat"

    # An excluded live login is one to leave, though nothing stands higher.
    xworld a@example.com:10:10:10 b@example.com:10:10:10
    out=$(dauto "$XW" "$XC" --trigger manual --exclude a@example.com); rc=$?
    report 0 "$rc" "decide [exclude]: a clean live login that is excluded is left for a clean one, exit 0"
    report 'switch a@example.com b@example.com 2 left-excluded b@example.com' \
        "$(dkv ev "$out") $(dkv from "$out") $(dkv to "$out") $(dkv tier "$out") $(dkv reason "$out") $(dkv live "$out")" \
        "decide [exclude]: ... as a switch that says why it was not a climb, to a login that serves everything"
    report tok-b@example.com "$(xtok)" "decide [exclude]: ... having installed its credential"
    report 'switch left-excluded a@example.com b@example.com' "$(awk -F'\t' 'NR==1{print $2, $6, $3, $4}' "$XL")" \
        "decide [exclude]: ... on one audit row with the reason"
    report 'a@example.com' "$(ddet excl "$XL")" "decide [exclude]: ... naming the login excluded"
    report 'login excluded' "$(sed -n 's/^reason=//p' "$XW/cfg/.session-login-switch")" \
        "decide [exclude]: ... and a running session is told why, not that a window was spent"

    # A rejected credential is the better reason to show a running session than
    # the exclusion that also applies.
    xworld a@example.com:10:10:10 b@example.com:10:10:10
    printf '401' > "$XC/status.tok-a@example.com"
    printf '%s\n' '{"type":"error","error":{"type":"authentication_error"}}' > "$XC/body.tok-a@example.com"
    out=$(dauto "$XW" "$XC" --trigger auth --exclude a@example.com)
    report 'switch b@example.com left-excluded credential rejected' \
        "$(dkv ev "$out") $(dkv to "$out") $(dkv reason "$out") $(sed -n 's/^reason=//p' "$XW/cfg/.session-login-switch")" \
        "decide [exclude]: an excluded live login whose credential is refused leaves with the refusal as the reason shown"

    # Only the explicit request bypasses the cooldown, and only for a live login
    # it excludes. The cooldown holds a manual decision like any other.
    xworld a@example.com:10:10:10 b@example.com:10:10:10
    printf '%s\thold\ta@example.com\t-\tcap\tno-candidate\t-\tsid=s0\n' $(( DNOW - 100 )) > "$XL"
    out=$(dauto "$XW" "$XC" --trigger manual); rc=$?
    report '3 hold cooldown' "$rc $(dkv ev "$out") $(dkv reason "$out")" \
        "decide [exclude]: a manual decision is held by the cooldown, as before"
    out=$(dauto "$XW" "$XC" --trigger manual --exclude b@example.com)
    report 'hold cooldown a@example.com' "$(dkv ev "$out") $(dkv reason "$out") $(dkv live "$out")" \
        "decide [exclude]: ... also with exclusions that leave the live login alone"
    report 'b@example.com' "$(ddet excl "$XL" 3)" "decide [exclude]: ... the held decision's row still showing them"
    out=$(dauto "$XW" "$XC" --trigger manual --exclude a@example.com); rc=$?
    report '0 switch b@example.com' "$rc $(dkv ev "$out") $(dkv to "$out")" \
        "decide [exclude]: an excluded live login is left whatever the cooldown says"

    # Excluded live login, nobody else with room.
    xworld a@example.com:10:10:10 b@example.com:100:10:10 c@example.com:10:10:10
    out=$(dauto "$XW" "$XC" --trigger manual --exclude a@example.com --exclude c@example.com); rc=$?
    report 3 "$rc" "decide [exclude]: an excluded live login with no unexcluded login that has room is held on"
    report 'hold live-excluded-no-room 2 a@example.com' "$(dkv ev "$out") $(dkv reason "$out") $(dkv tier "$out") $(dkv live "$out")" \
        "decide [exclude]: ... with a reason that says so, and the live login still the excluded one"
    report "$DE1" "$(dkv next_eligible_at "$out")" \
        "decide [exclude]: ... next_eligible_at being when the unexcluded login clears its spent window"
    report tok-a@example.com "$(xtok)" "decide [exclude]: ... swapping nothing"
    report 'hold live-excluded-no-room a@example.com,c@example.com' \
        "$(awk -F'\t' 'NR==1{print $2, $6}' "$XL") $(ddet excl "$XL")" "decide [exclude]: ... and the row has both"
    report 0 "$(dasked "$XC" tok-c@example.com)" "decide [exclude]: ... an excluded candidate not probed on this path either"

    # What has room is what serves a model: a Fable-spent login qualifies, a
    # login with a spent general window does not.
    xworld a@example.com:10:10:10 b@example.com:10:10:100
    out=$(dauto "$XW" "$XC" --trigger manual --exclude a@example.com)
    report 'switch b@example.com 1' "$(dkv ev "$out") $(dkv to "$out") $(dkv tier "$out")" \
        "decide [exclude]: an excluded live login is left for one that lacks only Fable, and the tier says so"

    # Both live and candidates excluded.
    xworld a@example.com:10:10:10 b@example.com:10:10:10 c@example.com:50:50:50
    out=$(dauto "$XW" "$XC" --trigger manual --exclude a@example.com --exclude b@example.com)
    report 'switch c@example.com' "$(dkv ev "$out") $(dkv to "$out")" \
        "decide [exclude]: the live login and the best candidate excluded together, the third is taken"

    # A dry run reports the same decision and leaves the live login where it is.
    xworld a@example.com:10:10:10 b@example.com:10:10:10
    out=$(dauto "$XW" "$XC" --dry-run --trigger manual --exclude a@example.com); rc=$?
    report '3 dry-run left-excluded b@example.com' "$rc $(dkv ev "$out") $(dkv reason "$out") $(dkv to "$out")" \
        "decide [exclude]: a dry run says it would leave the excluded login, naming where"
    report 'live=a@example.com' "$(printf '%s\n' "$out" | grep '^live=' | tail -n 1)" \
        "decide [exclude]: ... its last live= line being the login still live"
    report yes "$(printf '%s\n' "$out" | grepq '^live=a@example.com/2/probe/10/10/10$' && echo yes || echo no)" \
        "decide [exclude]: ... beside the table's own live= row, which keeps its form"
    report tok-a@example.com "$(xtok)" "decide [exclude]: ... and no swap"
    report absent "$([ -e "$XL" ] && echo present || echo absent)" "decide [exclude]: ... and no audit row"

    # live= on the other outcomes, and on an argument error.
    xworld a@example.com:10:10:10
    out=$(dauto "$XW" "$XC" --trigger cap)
    report 'refuse too-few-logins a@example.com' "$(dkv ev "$out") $(dkv reason "$out") $(dkv live "$out")" \
        "decide [exclude]: a refusal after the live login was read names it as live"
    out=$(sess "$XW" PATH="$XC:$PATH" SESSION_ACCOUNTS_DIR="$XW/vault" SESSION_NOW="$DNOW" SESSION_AUTO_SWITCH=off -- account auto 2>&1)
    report 'refuse 0' "$(dkv ev "$out") $(printf '%s\n' "$out" | grep -c '^live=')" "decide [exclude]: ... and one before any read prints no live= line"
    out=$(dauto "$XW" "$XC" --exclude); rc=$?
    report '5 fail bad-option 0' "$rc $(dkv ev "$out") $(dkv reason "$out") $(printf '%s\n' "$out" | grep -c '^live=')" \
        "decide [exclude]: --exclude with no login is an argument error, not an empty exclusion"
    # What stands where a login should is not one either: a caller that built the
    # option from an empty variable must hear about it, not run unprotected.
    xworld a@example.com:100:10:10 b@example.com:10:10:10
    out=$(dauto "$XW" "$XC" --trigger cap --exclude ''); rc=$?
    report '5 bad-option absent' "$rc $(dkv reason "$out") $([ -e "$XL" ] && echo present || echo absent)" \
        "decide [exclude]: ... nor is an empty one skipped, and no decision is taken on it"
    out=$(dauto "$XW" "$XC" --trigger cap --exclude --dry-run); rc=$?
    report '5 bad-option absent' "$rc $(dkv reason "$out") $([ -e "$XL" ] && echo present || echo absent)" \
        "decide [exclude]: ... nor an option taken as the name of a login"

    # Exit 3 with the excluded login still live carries live-excluded-no-room (above),
    # not-writable or lock-unopenable (the data root and the lock file, nothing about
    # the logins), so a caller reads reason=; live= says where the box is.
    xworld a@example.com:10:10:10 b@example.com:10:10:10
    if [ "$(id -u)" = 0 ]; then
        skip "decide [exclude]: an unwritable data root" "running as root, which writes anyway"
    else
        chmod 500 "$XW/data"
        out=$(dauto "$XW" "$XC" --trigger manual --exclude a@example.com); rc=$?
        chmod 700 "$XW/data"
        report '3 hold not-writable a@example.com' "$rc $(dkv ev "$out") $(dkv reason "$out") $(dkv live "$out")" \
            "decide [exclude]: a data root it cannot write leaves the excluded login live under its own reason"
    fi
    xworld a@example.com:10:10:10 b@example.com:10:10:10
    out=$(dauto "$XW" "$XC" --dry-run --trigger manual --exclude a@example.com --exclude b@example.com); rc=$?
    report '3 dry-run live-excluded-no-room' "$rc $(dkv ev "$out") $(dkv reason "$out")" \
        "decide [exclude]: a dry run with no unexcluded login keeps the no-room reason, under the dry-run event"

    # A live login whose identity cannot be read is not known to be excluded, and
    # is never given a name: no live= line unless the decision itself landed on one.
    xworld a@example.com:100:10:10 b@example.com:100:10:10
    rm -f "$XW/cfg/.claude.json"
    out=$(dauto "$XW" "$XC" --trigger manual --exclude a@example.com); rc=$?
    report '3 hold no-candidate unknown 0' \
        "$rc $(dkv ev "$out") $(dkv reason "$out") $(dkv from "$out") $(printf '%s\n' "$out" | grep -c '^live=')" \
        "decide [exclude]: a live login nothing can name prints no live= line, however the decision ends"
    xworld a@example.com:100:10:10 b@example.com:10:10:10
    rm -f "$XW/cfg/.claude.json"
    out=$(dauto "$XW" "$XC" --trigger manual); rc=$?
    report '0 switch unknown b@example.com' "$rc $(dkv ev "$out") $(dkv from "$out") $(dkv live "$out")" \
        "decide [exclude]: ... but a switch away from it names the login it landed on"

    # Nothing in the decision reads standard input: it runs from a hook and a
    # launcher with none attached, and one held open and silent would hang it.
    xworld a@example.com:10:10:10 b@example.com:10:10:10
    mkfifo "$TMP/auto-stdin.fifo"; exec 8<>"$TMP/auto-stdin.fifo"
    out=$(dauto "$XW" "$XC" --trigger manual --exclude a@example.com <&8); rc=$?
    outd=$(dauto "$XW" "$XC" --dry-run --trigger manual --exclude b@example.com <&8); rcd=$?
    exec 8<&-
    report '0 switch 3 dry-run' "$rc $(dkv ev "$out") $rcd $(dkv ev "$outd")" \
        "decide [exclude]: a decision and a dry run finish with standard input open and silent"
fi
}

sec_decide_soon() {
if have jq && have perl; then
    # ── session --switch-soon: the marker the plugin compacts on ──────────────
    # One ask per quarter hour, one marker per login and window, and a marker
    # only when a login could take over or be signed in to again.
    dsoon() {  # WORLD STUB LOGIN RESET [VAR=VAL ...] — one ask, as the status line makes it
        local w="$1" c="$2" l="$3" r="$4"; shift 4
        sess "$w" PATH="$c:$PATH" SESSION_ACCOUNTS_DIR="$w/vault" SESSION_NOW="$DCLOCK" \
            SESSION_SWITCH_NOTIFY="" ${1+"$@"} -- --switch-soon "$l" "$r" 2>&1
    }
    WS=$(dworld); CS=$(curlstub); MS="$WS/cfg/.session-switch-soon"
    dlive "$WS" a@example.com tok-a
    dvent "$WS" a@example.com tok-a; dvent "$WS" b@example.com tok-b
    dbody "$CS" tok-a 96 10 10; dbody "$CS" tok-b 10 10 10
    cp "$WS/cfg/.credentials.json" "$TMP/decide-creds-soon"
    DCLOCK=$DNOW
    out=$(dsoon "$WS" "$CS" a@example.com 4000000000); rc=$?
    report 0 "$rc" "switch-soon: an ask exits 0"
    report "$(printf 'login=a@example.com\nto=b@example.com\nreset=4000000000')" "$(cat "$MS" 2>&1)" \
        "switch-soon: ... leaving a marker naming the live login, where the box would go and the window's reset"
    report "" "$(ls -a "$WS/cfg" | grep '^\.session-switch-soon\.' || true)" \
        "switch-soon: ... written whole, with no temp file left beside it"
    report yes "$(cmp -s "$TMP/decide-creds-soon" "$WS/cfg/.credentials.json" && echo yes || echo no)" \
        "switch-soon: ... swapping nothing"
    report no "$([ -e "$WS/cfg/.session-login-switch" ] && echo yes || echo no)" "switch-soon: ... and writing no switch marker"
    report absent "$([ -e "$WS/data/switch-log.tsv" ] && echo present || echo absent)" "switch-soon: ... or audit row"

    rm -f "$CS/asked.tok-b" "$CS/asked.tok-a"
    DCLOCK=$(( DNOW + ACCT_SOON_ASK_S + 1 ))
    out=$(dsoon "$WS" "$CS" a@example.com 4000000000)
    report 0 "$(dasked "$CS" tok-a tok-b)" \
        "switch-soon: a marker that already names the login and the window is not asked for again, however long after"
    out=$(dsoon "$WS" "$CS" a@example.com 4000003600)
    report 'reset=4000003600' "$(grep '^reset=' "$MS")" "switch-soon: ... but another window's reset is a new marker"

    # No login to move to: no marker, and the next ask waits out the quarter hour.
    WN=$(dworld); CN=$(curlstub); MN="$WN/cfg/.session-switch-soon"
    dlive "$WN" a@example.com tok-a
    dvent "$WN" a@example.com tok-a; dvent "$WN" b@example.com tok-b
    dbody "$CN" tok-a 96 10 10; dbody "$CN" tok-b 100 10 10
    DCLOCK=$DNOW
    out=$(dsoon "$WN" "$CN" a@example.com 4000000000); rc=$?
    report absent "$([ -e "$MN" ] && echo present || echo absent)" "switch-soon: with no login standing higher there is no marker"
    report 1 "$(dasked "$CN" tok-a)" "switch-soon: ... the ask having looked"
    rm -f "$CN/asked.tok-a"
    dbody "$CN" tok-b 10 10 10
    DCLOCK=$(( DNOW + ACCT_SOON_ASK_S - 1 ))
    out=$(dsoon "$WN" "$CN" a@example.com 4000000000)
    report 0 "$(dasked "$CN" tok-a)" "switch-soon: ... and asks nothing for 15 minutes"
    report absent "$([ -e "$MN" ] && echo present || echo absent)" "switch-soon: ... so a login that has since become available waits too"
    DCLOCK=$(( DNOW + ACCT_SOON_ASK_S ))
    out=$(dsoon "$WN" "$CN" a@example.com 4000000000)
    report 1 "$(dasked "$CN" tok-a)" "switch-soon: ... then asks again"
    report "$(printf 'login=a@example.com\nto=b@example.com\nreset=4000000000')" "$(cat "$MN" 2>&1)" \
        "switch-soon: ... and writes the marker once a login stands higher"

    # No login the box could move to by itself, but a saved one whose sign-in
    # has ended: a /login to it moves the box as a switch does, so it gets a
    # marker, unless its last known figures show a window still spent.
    dout() {  # WORLD LOGIN — a vault entry whose sign-in has ended
        printf '{"email":"%s","login":"%s","oauthAccount":{"emailAddress":"%s"},"claudeAiOauth":{"accessToken":"tok-out","expiresAt":1000,"refreshTokenExpiresAt":2000}}\n' \
            "$2" "$2" "$2" > "$1/vault/$2.json"
    }
    WO=$(dworld); CO=$(curlstub); MO="$WO/cfg/.session-switch-soon"
    dlive "$WO" a@example.com tok-a
    dvent "$WO" a@example.com tok-a; dvent "$WO" b@example.com tok-b; dout "$WO" c@example.com
    dbody "$CO" tok-a 96 10 10; dbody "$CO" tok-b 100 10 10
    DCLOCK=$DNOW
    out=$(dsoon "$WO" "$CO" a@example.com 4000000000)
    report "$(printf 'login=a@example.com\nto=c@example.com\nreset=4000000000')" "$(cat "$MO" 2>&1)" \
        "switch-soon: with no login standing higher, a saved login whose sign-in has ended gets a marker: a /login to it would move the box"
    report 0 "$(dasked "$CO" tok-out)" "switch-soon: ... its token never sent"
    dbody "$CO" tok-b 10 10 10
    DCLOCK=$(( DNOW + ACCT_SOON_ASK_S ))
    out=$(dsoon "$WO" "$CO" a@example.com 4000003600)
    report 'to=b@example.com' "$(grep '^to=' "$MO" 2>&1)" \
        "switch-soon: ... and a login the box could move to by itself is named before it"

    WOS=$(dworld); COS=$(curlstub); MOS="$WOS/cfg/.session-switch-soon"
    dlive "$WOS" a@example.com tok-a
    dvent "$WOS" a@example.com tok-a; dout "$WOS" c@example.com
    dbody "$COS" tok-a 96 10 10
    printf '{"rate_limits":{"seven_day":{"used_percentage":100,"resets_at":4000000000}}}\n' \
        > "$WOS/data/last-status.c@example.com.json"
    DCLOCK=$DNOW
    out=$(dsoon "$WOS" "$COS" a@example.com 4000000000)
    report absent "$([ -e "$MOS" ] && echo present || echo absent)" \
        "switch-soon: a login whose sign-in has ended and whose last known week is still spent gets no marker"
    printf '{"rate_limits":{"seven_day":{"used_percentage":100,"resets_at":1000}}}\n' \
        > "$WOS/data/last-status.c@example.com.json"
    DCLOCK=$(( DNOW + ACCT_SOON_ASK_S ))
    out=$(dsoon "$WOS" "$COS" a@example.com 4000000000)
    report 'to=c@example.com' "$(grep '^to=' "$MOS" 2>&1)" \
        "switch-soon: ... and does once that week has reset"

    # An older sign-in of the live seat, saved under another name: a /login to
    # it leaves the box on the seat it is on, so it gets no marker. The same
    # account in another organisation is another seat, and does.
    dseat() {  # FILE ORG — make FILE's account a@example.com in ORG
        jq --arg o "$2" '.oauthAccount = {emailAddress: "a@example.com", organizationUuid: $o}' "$1" > "$1.tmp" && mv "$1.tmp" "$1"
    }
    WOX=$(dworld); COX=$(curlstub); MOX="$WOX/cfg/.session-switch-soon"
    dlive "$WOX" a@example.com tok-a
    dvent "$WOX" a@example.com tok-a; dout "$WOX" c@example.com
    dseat "$WOX/cfg/.claude.json" org-1; dseat "$WOX/vault/c@example.com.json" org-1
    dbody "$COX" tok-a 96 10 10
    DCLOCK=$DNOW
    out=$(dsoon "$WOX" "$COX" a@example.com 4000000000)
    report absent "$([ -e "$MOX" ] && echo present || echo absent)" \
        "switch-soon: a signed-out entry for the seat the box is on gets no marker"
    dseat "$WOX/vault/c@example.com.json" org-2
    DCLOCK=$(( DNOW + ACCT_SOON_ASK_S ))
    out=$(dsoon "$WOX" "$COX" a@example.com 4000000000)
    report 'to=c@example.com' "$(grep '^to=' "$MOX" 2>&1)" \
        "switch-soon: ... while the same account in another organisation does"

    # A login that serves everything but Fable is where a cap death would send
    # the box, though the status line's decision, asked before the cap, would
    # not: it gets a marker.
    WSF=$(dworld); CSF=$(curlstub); MSF="$WSF/cfg/.session-switch-soon"
    dlive "$WSF" a@example.com tok-a
    dvent "$WSF" a@example.com tok-a; dvent "$WSF" b@example.com tok-b
    dbody "$CSF" tok-a 96 10 10; dbody "$CSF" tok-b 10 10 100
    DCLOCK=$DNOW
    out=$(dsoon "$WSF" "$CSF" a@example.com 4000000000)
    report 'to=b@example.com' "$(grep '^to=' "$MSF" 2>&1)" \
        "switch-soon: a login lacking only Fable is one a cap death would move to, so it gets a marker"

    # A candidate counts as spent at the bar of its own window: 99% of the
    # weekly, so one at 98% is a login the box could move onto and one at 99% is
    # not.
    for row in '98|to=b@example.com' '99|absent'; do
        WSB=$(dworld); CSB=$(curlstub); MSB="$WSB/cfg/.session-switch-soon"
        dlive "$WSB" a@example.com tok-a
        dvent "$WSB" a@example.com tok-a; dvent "$WSB" b@example.com tok-b
        dbody "$CSB" tok-a 96 98 10; dbody "$CSB" tok-b 10 "${row%%|*}" 10
        DCLOCK=$DNOW
        out=$(dsoon "$WSB" "$CSB" a@example.com 4000000000)
        report "${row##*|}" "$([ -e "$MSB" ] && grep '^to=' "$MSB" || echo absent)" \
            "switch-soon: a candidate at ${row%%|*}% of its week: ${row##*|}"
    done

    # The box switching while the ask probes: a marker written after that would
    # have the sessions compact on the login they just moved to.
    WSW=$(dworld); CSW=$(curlstub); MSW="$WSW/cfg/.session-switch-soon"
    dlive "$WSW" a@example.com tok-a
    dvent "$WSW" a@example.com tok-a; dvent "$WSW" b@example.com tok-b
    dbody "$CSW" tok-a 96 10 10; dbody "$CSW" tok-b 10 10 10
    printf '#!/bin/sh\nprintf "from=a@example.com\\nto=b@example.com\\nreason=5h limit\\n" > "%s"\n' \
        "$WSW/cfg/.session-login-switch" > "$CSW/during.tok-b"; chmod 755 "$CSW/during.tok-b"
    DCLOCK=$DNOW
    out=$(dsoon "$WSW" "$CSW" a@example.com 4000000000)
    report "1 absent" "$(dasked "$CSW" tok-b) $([ -e "$MSW" ] && echo present || echo absent)" \
        "switch-soon: a switch that lands while the ask probes leaves no marker"

    # The mode is the kill switch's to hold, and the switcher's.
    WK=$(dworld); CK=$(curlstub); MK="$WK/cfg/.session-switch-soon"
    dlive "$WK" a@example.com tok-a
    dvent "$WK" a@example.com tok-a; dvent "$WK" b@example.com tok-b
    dbody "$CK" tok-a 96 10 10; dbody "$CK" tok-b 10 10 10
    DCLOCK=$DNOW
    out=$(dsoon "$WK" "$CK" a@example.com 4000000000 SESSION_PRE_SWITCH_COMPACT=off); rc=$?
    report "0 absent 0" "$rc $([ -e "$MK" ] && echo present || echo absent) $(dasked "$CK" tok-a tok-b)" \
        "switch-soon: SESSION_PRE_SWITCH_COMPACT=off asks nothing and writes no marker"
    out=$(dsoon "$WK" "$CK" a@example.com 4000000000 SESSION_PRE_SWITCH_COMPACT=maybe); rc=$?
    report "4 absent 0" "$rc $([ -e "$MK" ] && echo present || echo absent) $(dasked "$CK" tok-a tok-b)" \
        "switch-soon: a value that is neither on nor off is refused rather than guessed at"
    report yes "$(printf '%s\n' "$out" | grepq 'SESSION_PRE_SWITCH_COMPACT' && echo yes || echo no)" \
        "switch-soon: ... saying which variable"
    out=$(dsoon "$WK" "$CK" a@example.com 4000000000 SESSION_AUTO_SWITCH=off)
    report absent "$([ -e "$MK" ] && echo present || echo absent)" "switch-soon: with the switcher off there is no marker"
    DCLOCK=$(( DNOW + ACCT_SOON_ASK_S ))
    out=$(dsoon "$WK" "$CK" other@example.com 4000000000)
    report absent "$([ -e "$MK" ] && echo present || echo absent)" \
        "switch-soon: an ask for a login that is no longer live writes no marker"
fi
}

# Two fixtures layered: the decision verb's world (a live credential, a vault
# and a curl answering the usage endpoint per token) under the waiter's
# simulated clock, so a reset hours out is reached in no real time.
#
# The clock base is PINNED TO THE ISO STAMPS the stub renders, because
# next_eligible_at comes out of the probe's own reset stamps and the only
# observable that says which target the waiter slept to is how far it slept.
AI1='2099-01-01T00:00:00+00:00'                  # behind the base, by a day
AI2='2099-01-02T00:00:00+00:00'; AE2=4070995200  # the base plus 1200 s
AISOON='2099-01-01T23:50:00+00:00'               # the base plus 600 s
AILATE='2099-01-02T01:53:20+00:00'               # the base plus 8000 s
ABASE=$(( AE2 - 1200 ))
AEXP=$(( ABASE + 86400 ))   # every fixture token outlives the simulated now
ANOW=""                     # empty: the decision reads the simulated clock too

AREALDATE=$(command -v date)
AREALSLEEP=$(command -v sleep)

# The waiter fails closed without a claude ancestor, so reaching the arming
# arm at all needs one. Same shape as case 17's.
cat > "$TMP/arm-asclaude.sh" <<'AASEOF'
b=$1; shift
timeout 60 bash "$b" "$@"
AASEOF

aworld() { local w; w=$(world); mkdir -p "$w/vault"; printf '%s\n' "$w"; }
aent() {  # WORLD LOGIN TOKEN — a vault entry the candidate screening accepts
    printf '{"email":"%s","login":"%s","oauthAccount":{"emailAddress":"%s"},"claudeAiOauth":{"accessToken":"%s","expiresAt":%s000}}\n' \
        "$2" "$2" "$2" "$3" "$AEXP" > "$1/vault/$2.json"
}
alive() {  # WORLD LOGIN TOKEN — the identity and the credential serving requests
    mklogin "$1" "$2"
    printf '{"claudeAiOauth":{"accessToken":"%s","expiresAt":%s000}}\n' "$3" "$AEXP" \
        > "$1/cfg/.credentials.json"
}
adead() {  # STUB TOKEN — a credential the endpoint refuses
    printf '401' > "$1/status.$2"
    printf '%s\n' '{"type":"error","error":{"type":"authentication_error"}}' > "$1/body.$2"
}
abody() {  # STUB TOKEN FIVE WEEK FABLE [5h_ISO] [week_ISO] [fable_ISO]
    printf '{"limits":[{"kind":"session","percent":%s,"resets_at":"%s"},{"kind":"weekly_all","percent":%s,"resets_at":"%s"},{"kind":"weekly_scoped","percent":%s,"resets_at":"%s","scope":{"model":{"display_name":"Fable"}}}]}\n' \
        "$3" "${6:-$AI1}" "$4" "${7:-$AI1}" "$5" "${8:-$AI1}" > "$1/body.$2"
}
aspawn() {  # WORLD STUB ERROR_TYPE SID — one waiter, its status returned
    printf '{"session_id":"%s","hook_event_name":"StopFailure","error_type":"%s"}' "$4" "$3" \
    | env -i PATH="$AB:$2:$PATH" HOME="$FH" TZ=UTC \
          CLAUDE_CONFIG_DIR="$1/cfg" SESSION_DATA_DIR="$1/data" \
          SESSION_ACCOUNTS_DIR="$1/vault" SESSION_SWITCH_NOTIFY="" SESSION_NOW="$ANOW" \
          CLAUDE_CODE_SESSION_ID="$4" \
          bash -c 'exec -a claude bash "$@"' _ "$TMP/arm-asclaude.sh" "$BIN" --rewake-waiter \
          >/dev/null
}
# The waiter's exit code IS the wake-up, so the status is returned and the
# wake-up text goes to a file a `$(...)` capture could not hand back.
arun() {  # WORLD STUB ERROR_TYPE — from a fresh tick count and no waiter
    : > "$AB/ticks"
    rm -f "$1/data/sessions/$UUID.rewaiter"
    aspawn "$1" "$2" "$3" "$UUID" 2>"$ARMERR"
}
asaid() { grep -q "$1" "$ARMERR" && echo yes || echo no; }
aticks() { grep -c . "$AB/ticks"; }
arows() { grep -c . "$1/data/switch-log.tsv" 2>/dev/null || echo 0; }
aswitches() { awk -F'\t' '$2 == "switch"' "$1/data/switch-log.tsv" 2>/dev/null | grep -c . || true; }
atok() { jq -r '.claudeAiOauth.accessToken' "$1/cfg/.credentials.json"; }


# `sleep` records a tick instead of sleeping and `date +%s` reports 400 s per
# tick — one step wider than the waiter's 300 s chunk, so every chunk lands
# past its own end. Only the bare `date +%s` is intercepted: the probe's
# `date -d ... +%s` has to reach the real one.
arm_init() {
    AB=$(mktemp -d "$TMP/armbin.XXXXXX")
    ARMERR="$AB/arm.err"
    cat > "$AB/sleep" <<ATICKEOF
#!/bin/sh
echo tick >> "$AB/ticks"
exit 0
ATICKEOF
    # A case that needs the config directory to change while the waiter sleeps
    # writes an executable $AB/on-wait, which the next watch runs once.
    cat > "$AB/inotifywait" <<AINOEOF
#!/bin/sh
[ -x "$AB/on-wait" ] && "$AB/on-wait" && rm -f "$AB/on-wait"
exit 0
AINOEOF
    cat > "$AB/date" <<ACLKEOF
#!/bin/sh
case "\$*" in
  '+%s') n=\$(grep -c . "$AB/ticks" 2>/dev/null)
         echo \$(( $ABASE + \${n:-0} * 400 )) ;;
  *)     exec "$AREALDATE" "\$@" ;;
esac
ACLKEOF
    chmod +x "$AB/sleep" "$AB/inotifywait" "$AB/date"
}

sec_arm() {
echo "--- arm: a cap death decides before the waiter sleeps ---"

if ! have jq || ! have perl; then
    skip "arm: the armed trigger" "needs jq and perl"
else
    arm_init

    # ── a cap death the box can answer by moving ──────────────────────────────
    WA1=$(aworld); CA1=$(curlstub)
    alive "$WA1" a@example.com tok-a
    aent "$WA1" a@example.com tok-a
    aent "$WA1" b@example.com tok-b
    abody "$CA1" tok-a 100 10 10     # live: its five-hour window is spent
    abody "$CA1" tok-b 10 10 10     # a candidate clear on all three windows
    mkcache "$WA1" a@example.com 10 10 $(( ABASE + 4000 )) $(( ABASE + 5000 ))
    arun "$WA1" "$CA1" rate_limit; rc=$?
    report 2 "$rc" "arm: a cap death a login switch can answer wakes the session instead of parking it"
    report yes "$(asaid 'login switched (a@example.com → b@example.com)')" \
        "arm: ... naming the login it left and the one it moved to, from the decision's own output"
    report tok-b "$(atok "$WA1")" "arm: ... having installed the candidate's credential"
    report 0 "$(aticks)" "arm: ... and never slept, because the cap it would have slept out no longer applies"
    report 1 "$(aswitches "$WA1")" "arm: ... on exactly one switch row"
    report absent "$([ -e "$WA1/data/sessions/$UUID.rewaiter" ] && echo present || echo absent)" \
        "arm: ... leaving no waiter behind"

    # ── the wake comes after the pidfile dedup, the decision before it ────────
    # A session whose waiter already sleeps must still be able to rescue the box,
    # and must not then receive a second wake for the one switch: the sleeping
    # owner is woken by the config-directory watch instead.
    WA2=$(aworld); CA2=$(curlstub)
    alive "$WA2" a@example.com tok-a
    aent "$WA2" a@example.com tok-a; aent "$WA2" b@example.com tok-b
    abody "$CA2" tok-a 100 10 10; abody "$CA2" tok-b 10 10 10
    mkcache "$WA2" a@example.com 10 10 $(( ABASE + 4000 )) $(( ABASE + 5000 ))
    bash -c "exec -a rewake-waiter bash -c 'sleep 30; :'" &
    AOWNER=$!
    await_owner "$AOWNER"
    printf '%s\n' "$AOWNER" > "$WA2/data/sessions/$UUID.rewaiter"
    : > "$AB/ticks"
    aspawn "$WA2" "$CA2" rate_limit "$UUID" 2>"$ARMERR"; rc=$?
    report 0 "$rc" "arm: a spawn whose session already owns a waiter delivers no second wake"
    report 1 "$(aswitches "$WA2")" "arm: ... although it reached the decision, which is what rescues the box"
    report tok-b "$(atok "$WA2")" "arm: ... and the switch happened"
    report "$AOWNER" "$(cat "$WA2/data/sessions/$UUID.rewaiter")" "arm: ... leaving the owner's pidfile alone"
    kill "$AOWNER" 2>/dev/null; wait "$AOWNER" 2>/dev/null

    # ── an authentication death decides too, on the ordinary cooldown ─────────
    # One interactive authentication failure with no recent switch to be in
    # probation from, five minutes after a blank credential write, is what a
    # ten-and-a-half-hour outage looked like.
    WA3=$(aworld); CA3=$(curlstub)
    alive "$WA3" a@example.com tok-a
    aent "$WA3" a@example.com tok-a; aent "$WA3" b@example.com tok-b
    adead "$CA3" tok-a
    abody "$CA3" tok-b 10 10 10
    mkcache "$WA3" a@example.com 10 10 $(( ABASE + 4000 )) $(( ABASE + 5000 ))
    arun "$WA3" "$CA3" authentication_failed; rc=$?
    report 2 "$rc" "arm: an authentication death with no recent switch behind it still reaches a decision"
    report yes "$(asaid 'login switched')" "arm: ... and the switch it takes is the wake-up"
    report 'switch auth' "$(awk -F'\t' 'NR==1{print $2, $5}' "$WA3/data/switch-log.tsv")" \
        "arm: ... recorded under the trigger that asked for it"

    # Past probation, inside the cooldown: the gate that bounds an authentication
    # storm to about one decision a quarter hour. The cache is keyed by the LIVE
    # login, so the statusline's first render under the new one is what puts the
    # waiter back above its reachability ceiling.
    mkcache "$WA3" b@example.com 10 10 $(( ABASE + 4000 )) $(( ABASE + 5000 ))
    ANOW=$(( ABASE + 700 ))
    arun "$WA3" "$CA3" authentication_failed; rc=$?
    ANOW=""
    report 0 "$rc" "arm: a second authentication death inside the cooldown wakes nobody"
    report 'hold cooldown' "$(awk -F'\t' 'NR==2{print $2, $6}' "$WA3/data/switch-log.tsv")" \
        "arm: ... it holds, which is what bounds an authentication storm"
    report tok-b "$(atok "$WA3")" "arm: ... and swaps nothing"
    report 216 "$(aticks)" "arm: ... having watched a day for a credential change that never came"
    report absent "$([ -e "$WA3/data/sessions/$UUID.rewaiter" ] && echo present || echo absent)" \
        "arm: ... and leaving no waiter behind"

    # Every documented sibling of authentication_failed decides on the same gate.
    for aerr in oauth_org_not_allowed account_on_hold billing_error cloud_credential_error; do
        WAS=$(aworld); CAS=$(curlstub)
        alive "$WAS" a@example.com tok-a
        aent "$WAS" a@example.com tok-a; aent "$WAS" b@example.com tok-b
        adead "$CAS" tok-a; abody "$CAS" tok-b 10 10 10
        mkcache "$WAS" a@example.com 10 10 $(( ABASE + 4000 )) $(( ABASE + 5000 ))
        arun "$WAS" "$CAS" "$aerr"; rc=$?
        report 2 "$rc" "arm: $aerr decides like any other authentication death"
        # The exit code alone cannot say WHICH arm it landed in: a sibling
        # misfiled into the cap arm would switch here too, and would park the
        # session on a reset that cannot lift it when no switch was available.
        report 'switch auth' "$(awk -F'\t' 'NR==1{print $2, $5}' "$WAS/data/switch-log.tsv")" \
            "arm: ... on the trigger the authentication family asks under"
    done

    # ── a failure that is neither a cap nor an authentication death ───────────
    WA6=$(aworld); CA6=$(curlstub)
    alive "$WA6" a@example.com tok-a
    aent "$WA6" a@example.com tok-a; aent "$WA6" b@example.com tok-b
    abody "$CA6" tok-a 100 10 10; abody "$CA6" tok-b 10 10 10
    mkcache "$WA6" a@example.com 10 10 $(( ABASE + 4000 )) $(( ABASE + 5000 ))
    arun "$WA6" "$CA6" api_error; rc=$?
    report 0 "$rc" "arm: a failure that is neither a cap nor an authentication death decides nothing"
    report 0 "$(arows "$WA6")" "arm: ... writing no row"
    report tok-a "$(atok "$WA6")" "arm: ... and leaving the live login alone"

fi
}

sec_arm_lock() {
if have jq && have perl; then
    arm_init
    # ── a busy lock: no retry, and no reading of somebody else's decision ─────
    # Busy is 1 under flock(1) and 75 under the perl fallback. Both legs of this
    # suite resolve lock_run to flock(1), so only the 1 is exercised here; the 75
    # is the macOS path and nothing on either leg reaches it.
    WA4=$(aworld); CA4=$(curlstub)
    alive "$WA4" a@example.com tok-a
    aent "$WA4" a@example.com tok-a; aent "$WA4" b@example.com tok-b
    abody "$CA4" tok-a 100 10 10; abody "$CA4" tok-b 10 10 10
    mkcache "$WA4" a@example.com 10 10 $(( ABASE + 4000 )) $(( ABASE + 5000 ))
    # A switch row fresh enough that an audit-log fallback would read it as this
    # decision's own. It is a PREVIOUS decision, and waking on it would tell the
    # session the box had just moved when nothing moved.
    printf '%s\tswitch\tx@example.com\ty@example.com\tcap\tclimbed\t-\tsid=-;tier=2\n' \
        "$ABASE" > "$WA4/data/switch-log.tsv"
    hold_lock "$WA4"
    arun "$WA4" "$CA4" rate_limit; rc=$?
    report 2 "$rc" "arm: a decision already in flight leaves the waiter to sleep the cap out"
    report yes "$(asaid '5h rate-limit window has reset')" \
        "arm: ... waking on the reset it derived itself"
    report no "$(asaid 'login switched')" \
        "arm: ... never on an audit row describing a decision it did not just cause"
    report 10 "$(aticks)" "arm: ... having slept the whole way to the 5h reset"
    report 1 "$(arows "$WA4")" "arm: ... and taking no decision of its own"
    release_lock

    # ── an authentication death that moves nothing waits for a new credential ─
    # No reset lifts it; a credential that changes does. Here the decision finds
    # another one in flight, which then installs another login: the shape of a
    # death that lands just before another session's switch.
    WA16=$(aworld); CA16=$(curlstub)
    alive "$WA16" a@example.com tok-a
    aent "$WA16" a@example.com tok-a; aent "$WA16" b@example.com tok-b
    adead "$CA16" tok-a; abody "$CA16" tok-b 10 10 10
    mkcache "$WA16" a@example.com 10 10 $(( ABASE + 4000 )) $(( ABASE + 5000 ))
    WN16=$(aworld); alive "$WN16" b@example.com tok-b   # what the other decision installs
    printf '#!/bin/sh\ncp %s %s %s/\n' "$WN16/cfg/.claude.json" "$WN16/cfg/.credentials.json" \
        "$WA16/cfg" > "$AB/on-wait"; chmod +x "$AB/on-wait"
    hold_lock "$WA16"
    arun "$WA16" "$CA16" authentication_failed; rc=$?
    report 2 "$rc" "arm: an authentication death that moves nothing wakes when another login is installed"
    report yes "$(asaid 'login switched (a@example.com → b@example.com)')" \
        "arm: ... naming the login it died on and the one now live"
    report 0 "$(arows "$WA16")" "arm: ... taking no decision of its own while another was in flight"
    report absent "$([ -e "$WA16/data/sessions/$UUID.rewaiter" ] && echo present || echo absent)" \
        "arm: ... leaving no waiter behind"
    release_lock; rm -f "$AB/on-wait"

    # A fresh sign-in to the same login, after Claude Code blanked the token it
    # could not renew: no other login is installed, the token is new.
    WA17=$(aworld); CA17=$(curlstub)
    alive "$WA17" a@example.com ""
    aent "$WA17" a@example.com tok-a; aent "$WA17" b@example.com tok-b
    abody "$CA17" tok-b 10 10 10
    mkcache "$WA17" a@example.com 10 10 $(( ABASE + 4000 )) $(( ABASE + 5000 ))
    printf '{"claudeAiOauth":{"accessToken":"tok-a2","expiresAt":%s000}}\n' "$AEXP" > "$WA17/renewed.json"
    printf '#!/bin/sh\ncp %s %s\n' "$WA17/renewed.json" "$WA17/cfg/.credentials.json" > "$AB/on-wait"
    chmod +x "$AB/on-wait"
    hold_lock "$WA17"
    arun "$WA17" "$CA17" authentication_failed; rc=$?
    report 2 "$rc" "arm: ... and when the same login signs in again"
    report yes "$(asaid 'a@example.com has a new credential')" "arm: ... saying so"
    report 1 "$(aticks)" "arm: ... at the first change the watch sees"
    release_lock; rm -f "$AB/on-wait"

    # A cap death is not lifted by a renewal: woken on one, the session would retry
    # into the same cap every time Claude Code renews its token.
    WA18=$(aworld); CA18=$(curlstub)
    alive "$WA18" a@example.com tok-a
    aent "$WA18" a@example.com tok-a; aent "$WA18" b@example.com tok-b
    abody "$CA18" tok-a 100 10 10; abody "$CA18" tok-b 10 10 10
    mkcache "$WA18" a@example.com 10 10 $(( ABASE + 4000 )) $(( ABASE + 5000 ))
    printf '{"claudeAiOauth":{"accessToken":"tok-a2","expiresAt":%s000}}\n' "$AEXP" > "$WA18/renewed.json"
    printf '#!/bin/sh\ncp %s %s\n' "$WA18/renewed.json" "$WA18/cfg/.credentials.json" > "$AB/on-wait"
    chmod +x "$AB/on-wait"
    hold_lock "$WA18"
    arun "$WA18" "$CA18" rate_limit; rc=$?
    report 2 "$rc" "arm: a cap death sleeps through a renewal of its login's token"
    report yes "$(asaid '5h rate-limit window has reset')" "arm: ... to the reset it derived"
    report no "$(asaid 'new credential')" "arm: ... never waking on the renewal"
    release_lock; rm -f "$AB/on-wait"

fi
}

sec_arm_credential() {
if have jq && have perl; then
    arm_init
    # Claude Code blanks a token it failed to renew: that is no fix, and waking
    # on it would retry into the same failure.
    WA22=$(aworld); CA22=$(curlstub)
    alive "$WA22" a@example.com tok-a
    aent "$WA22" a@example.com tok-a; aent "$WA22" b@example.com tok-b
    abody "$CA22" tok-b 10 10 10
    mkcache "$WA22" a@example.com 10 10 $(( ABASE + 4000 )) $(( ABASE + 5000 ))
    printf '{"claudeAiOauth":{"accessToken":"","expiresAt":0}}\n' > "$WA22/blank.json"
    printf '#!/bin/sh\ncp %s %s\n' "$WA22/blank.json" "$WA22/cfg/.credentials.json" > "$AB/on-wait"
    chmod +x "$AB/on-wait"
    hold_lock "$WA22"
    arun "$WA22" "$CA22" authentication_failed; rc=$?
    report 0 "$rc" "arm: an authentication death sleeps through its token being blanked"
    report 216 "$(aticks)" "arm: ... for the whole day"
    release_lock; rm -f "$AB/on-wait"

    # A renewal that lands while the decision runs is still a change: the token
    # the waiter compares against is the one read before the decision.
    WA23=$(aworld); CA23=$(curlstub)
    alive "$WA23" a@example.com tok-a
    aent "$WA23" a@example.com tok-a; aent "$WA23" b@example.com tok-b
    adead "$CA23" tok-a; abody "$CA23" tok-b 100 10 10     # nothing to move to
    mkcache "$WA23" a@example.com 10 10 $(( ABASE + 4000 )) $(( ABASE + 5000 ))
    printf '{"claudeAiOauth":{"accessToken":"tok-a2","expiresAt":%s000}}\n' "$AEXP" > "$WA23/renewed.json"
    mv "$CA23/curl" "$CA23/curl.real"
    printf '#!/bin/sh\ncp %s %s\nexec %s "$@"\n' "$WA23/renewed.json" "$WA23/cfg/.credentials.json" \
        "$CA23/curl.real" > "$CA23/curl"
    chmod +x "$CA23/curl"
    arun "$WA23" "$CA23" authentication_failed; rc=$?
    report 2 "$rc" "arm: a renewal that lands during the decision wakes the session"
    report yes "$(asaid 'has a new credential')" "arm: ... saying the login has a new credential"
    report 'hold auth' "$(awk -F'\t' 'NR==1{print $2, $5}' "$WA23/data/switch-log.tsv")" \
        "arm: ... after a decision that held"

    # The decision probes the live login and it answers: the rejection was
    # momentary, or mended before the hook could see a change. Wake at once.
    WA24=$(aworld); CA24=$(curlstub)
    alive "$WA24" a@example.com tok-a
    aent "$WA24" a@example.com tok-a; aent "$WA24" b@example.com tok-b
    abody "$CA24" tok-a 10 10 10; abody "$CA24" tok-b 10 10 10
    mkcache "$WA24" a@example.com 10 10 $(( ABASE + 4000 )) $(( ABASE + 5000 ))
    arun "$WA24" "$CA24" authentication_failed; rc=$?
    report 2 "$rc" "arm: an authentication death whose live login answers again wakes the session"
    report yes "$(asaid 'a@example.com answers again')" "arm: ... saying so"
    report 'hold live-clean' "$(awk -F'\t' 'NR==1{print $2, $6}' "$WA24/data/switch-log.tsv")" \
        "arm: ... on a live-clean hold"
    report 0 "$(aticks)" "arm: ... without sleeping"

    # A billing problem is mended elsewhere: a renewed token changes nothing for
    # it, so only a switch wakes it.
    WA25=$(aworld); CA25=$(curlstub)
    alive "$WA25" a@example.com tok-a
    aent "$WA25" a@example.com tok-a; aent "$WA25" b@example.com tok-b
    abody "$CA25" tok-b 10 10 10
    mkcache "$WA25" a@example.com 10 10 $(( ABASE + 4000 )) $(( ABASE + 5000 ))
    printf '{"claudeAiOauth":{"accessToken":"tok-a2","expiresAt":%s000}}\n' "$AEXP" > "$WA25/renewed.json"
    printf '#!/bin/sh\ncp %s %s\n' "$WA25/renewed.json" "$WA25/cfg/.credentials.json" > "$AB/on-wait"
    chmod +x "$AB/on-wait"
    hold_lock "$WA25"
    arun "$WA25" "$CA25" billing_error; rc=$?
    report 0 "$rc" "arm: a billing death sleeps through a renewal of its login's token"
    report 216 "$(aticks)" "arm: ... for the whole day"
    release_lock; rm -f "$AB/on-wait"

fi
}

sec_arm_slot() {
if have jq && have perl; then
    arm_init
    # The session's one waiter slot. An authentication waiter waits on the
    # credential and on no reset, so a later cap death takes its place, is woken
    # at its reset, and the authentication waiter leaves waking no one. The cap
    # death is spawned from inside the authentication waiter's first watch.
    WA26=$(aworld); CA26=$(curlstub)
    alive "$WA26" a@example.com tok-a
    aent "$WA26" a@example.com tok-a; aent "$WA26" b@example.com tok-b
    abody "$CA26" tok-b 10 10 10
    mkcache "$WA26" a@example.com 10 10 $(( ABASE + 4000 )) $(( ABASE + 5000 ))
    cat > "$AB/on-wait" <<AOWEOF
#!/bin/sh
rm -f "$AB/on-wait"
printf '{"session_id":"%s","hook_event_name":"StopFailure","error_type":"rate_limit"}' "$UUID" \\
| env -i PATH="$AB:$CA26:$PATH" HOME="$FH" TZ=UTC CLAUDE_CONFIG_DIR="$WA26/cfg" \\
      SESSION_DATA_DIR="$WA26/data" SESSION_ACCOUNTS_DIR="$WA26/vault" SESSION_SWITCH_NOTIFY="" \\
      SESSION_NOW="" CLAUDE_CODE_SESSION_ID="$UUID" \\
      bash -c 'exec -a claude bash "\$@"' _ "$TMP/arm-asclaude.sh" "$BIN" --rewake-waiter \\
      >/dev/null 2>"$WA26/cap.err"
echo \$? > "$WA26/cap.rc"
AOWEOF
    chmod +x "$AB/on-wait"
    hold_lock "$WA26"
    arun "$WA26" "$CA26" authentication_failed; rc=$?
    report 2 "$(cat "$WA26/cap.rc" 2>/dev/null)" \
        "arm: a cap death takes the waiter slot from an authentication waiter"
    report yes "$(grep -q '5h rate-limit window has reset' "$WA26/cap.err" && echo yes || echo no)" \
        "arm: ... and is woken at its reset"
    report 0 "$rc" "arm: ... while the authentication waiter leaves"
    report no "$(asaid 'credential\|switched')" "arm: ... waking no one"
    report absent "$([ -e "$WA26/data/sessions/$UUID.rewaiter" ] && echo present || echo absent)" \
        "arm: ... and neither leaves a pidfile behind"
    release_lock; rm -f "$AB/on-wait"

    # The other way round: a session whose warned window already has a waiter
    # sleeping to its reset dies on authentication. The death takes the slot, and
    # a fresh sign-in wakes it rather than the reset days later.
    WA28=$(aworld); CA28=$(curlstub)
    alive "$WA28" a@example.com tok-a
    aent "$WA28" a@example.com tok-a; aent "$WA28" b@example.com tok-b
    abody "$CA28" tok-b 10 10 10
    mkcache "$WA28" a@example.com 10 10 $(( ABASE + 4000 )) $(( ABASE + 5000 ))
    bash -c "exec -a rewake-waiter bash -c 'sleep 30; :'" &
    AOWNER=$!
    await_owner "$AOWNER"
    printf '%s reset\n' "$AOWNER" > "$WA28/data/sessions/$UUID.rewaiter"
    printf '{"claudeAiOauth":{"accessToken":"tok-a2","expiresAt":%s000}}\n' "$AEXP" > "$WA28/renewed.json"
    printf '#!/bin/sh\ncp %s %s\n' "$WA28/renewed.json" "$WA28/cfg/.credentials.json" > "$AB/on-wait"
    chmod +x "$AB/on-wait"
    hold_lock "$WA28"
    : > "$AB/ticks"
    aspawn "$WA28" "$CA28" authentication_failed "$UUID" 2>"$ARMERR"; rc=$?
    report 2 "$rc" "arm: an authentication death takes the slot from a waiter sleeping to a reset"
    report yes "$(asaid 'has a new credential')" "arm: ... and wakes on the new token"
    kill "$AOWNER" 2>/dev/null; wait "$AOWNER" 2>/dev/null
    release_lock; rm -f "$AB/on-wait"

    # A reset waiter replaced in its last chunk, by an authentication death
    # taking the slot, does not deliver its reset wake.
    WA29=$(aworld); CA29=$(curlstub)
    alive "$WA29" a@example.com tok-a
    aent "$WA29" a@example.com tok-a; aent "$WA29" b@example.com tok-b
    abody "$CA29" tok-a 100 10 10; abody "$CA29" tok-b 100 10 10    # nothing to move to
    mkcache "$WA29" a@example.com 100 10 $(( ABASE + 4000 )) $(( ABASE + 5000 ))
    bash -c "exec -a rewake-waiter bash -c 'sleep 60; :'" &
    AOWNER=$!
    cat > "$AB/on-wait" <<AOWEOF
#!/bin/sh
n=\$(grep -c . "$AB/ticks" 2>/dev/null)
[ "\${n:-0}" -ge 9 ] || exit 1
printf '%s auth\n' "$AOWNER" > "$WA29/data/sessions/$UUID.rewaiter"
AOWEOF
    chmod +x "$AB/on-wait"
    arun "$WA29" "$CA29" rate_limit; rc=$?
    report 0 "$rc" "arm: a reset waiter replaced just before its reset wakes no one"
    report "$AOWNER auth" "$(cat "$WA29/data/sessions/$UUID.rewaiter" 2>/dev/null)" \
        "arm: ... and leaves its successor's pidfile alone"
    kill "$AOWNER" 2>/dev/null; wait "$AOWNER" 2>/dev/null; rm -f "$AB/on-wait"

    # Within the probation after a switch onto the live login every death
    # decides again; a login whose usage endpoint answers while its requests keep
    # failing wakes the session once per cooldown, not at every death.
    WA30=$(aworld); CA30=$(curlstub)
    alive "$WA30" a@example.com tok-a
    aent "$WA30" a@example.com tok-a; aent "$WA30" b@example.com tok-b
    abody "$CA30" tok-a 10 10 10; abody "$CA30" tok-b 10 10 10
    mkcache "$WA30" a@example.com 10 10 $(( ABASE + 4000 )) $(( ABASE + 5000 ))
    printf '%s\tswitch\tb@example.com\ta@example.com\tauth\tclimbed\t-\tsid=x;tier=2\n' "$(( ABASE - 100 ))" \
        > "$WA30/data/switch-log.tsv"
    arun "$WA30" "$CA30" authentication_failed; rc=$?
    report 2 "$rc" "arm: in probation, the first live-clean authentication death wakes the session"
    arun "$WA30" "$CA30" authentication_failed; rc=$?
    report 0 "$rc" "arm: ... the next one within the cooldown waits instead"
    report 'hold live-clean' "$(tail -1 "$WA30/data/switch-log.tsv" | cut -f2,6 | tr '\t' ' ')" \
        "arm: ... although its decision held live-clean too"

    # A prompt means the session runs again: its hook ends an authentication
    # waiter, at the waiter's next look.
    WA27=$(aworld); CA27=$(curlstub)
    alive "$WA27" a@example.com tok-a
    aent "$WA27" a@example.com tok-a; aent "$WA27" b@example.com tok-b
    abody "$CA27" tok-b 10 10 10
    mkcache "$WA27" a@example.com 10 10 $(( ABASE + 4000 )) $(( ABASE + 5000 ))
    cat > "$AB/on-wait" <<AOWEOF
#!/bin/sh
rm -f "$AB/on-wait"
printf '{"session_id":"%s","prompt_id":"p1"}' "$UUID" \\
| env -i PATH="$AB:$CA27:$PATH" HOME="$FH" TZ=UTC CLAUDE_CONFIG_DIR="$WA27/cfg" \\
      SESSION_DATA_DIR="$WA27/data" SESSION_ACCOUNTS_DIR="$WA27/vault" SESSION_SWITCH_NOTIFY="" \\
      SESSION_NOW="" CLAUDE_CODE_SESSION_ID="$UUID" \\
      bash "$BIN" --hook >/dev/null 2>&1
echo \$? > "$WA27/hook.rc"
AOWEOF
    chmod +x "$AB/on-wait"
    hold_lock "$WA27"
    arun "$WA27" "$CA27" authentication_failed; rc=$?
    report 0 "$rc" "arm: a prompt ends an authentication waiter"
    report 1 "$(aticks)" "arm: ... at its next look"
    report 0 "$(cat "$WA27/hook.rc" 2>/dev/null)" "arm: ... the prompt's hook that did it exiting 0"
    report absent "$([ -e "$WA27/data/sessions/$UUID.rewaiter" ] && echo present || echo absent)" \
        "arm: ... and no pidfile is left"
    release_lock; rm -f "$AB/on-wait"

fi
}

sec_arm_nocache() {
if have jq && have perl; then
    arm_init
    # ── the insertion point: above the exit that used to end it here ──────────
    WA5=$(aworld); CA5=$(curlstub)
    alive "$WA5" a@example.com tok-a
    aent "$WA5" a@example.com tok-a; aent "$WA5" b@example.com tok-b
    abody "$CA5" tok-a 100 10 10; abody "$CA5" tok-b 10 10 10
    mkcache "$WA5" a@example.com 10 10 $(( ABASE - 100 )) $(( ABASE - 50 ))
    arun "$WA5" "$CA5" rate_limit; rc=$?
    report 2 "$rc" "arm: a cap death with no future reset in the cache still reaches a decision"
    report yes "$(asaid 'login switched')" "arm: ... where the waiter used to exit without arming anything"
    report tok-b "$(atok "$WA5")" "arm: ... and the box moves"

    # ── no usage cache at all ─────────────────────────────────────────────────
    # A login the box was switched to and that has never been live here has no
    # cache, and the status line writes none for a login whose requests fail, so
    # every turn on it dies. The decision needs no cache; the windows are simply
    # unknown, which leaves a cap death with nothing to sleep to.
    WNC1=$(aworld); CNC1=$(curlstub)
    alive "$WNC1" a@example.com tok-a
    aent "$WNC1" a@example.com tok-a; aent "$WNC1" b@example.com tok-b
    adead "$CNC1" tok-a; abody "$CNC1" tok-b 10 10 10
    arun "$WNC1" "$CNC1" authentication_failed; rc=$?
    report 2 "$rc" "arm: an authentication death with no cache reaches the decision, whose switch is the wake-up"
    report "1 tok-b" "$(aswitches "$WNC1") $(atok "$WNC1")" "arm: ... on exactly one switch, onto the candidate"

    WNC2=$(aworld); CNC2=$(curlstub)
    alive "$WNC2" a@example.com tok-a
    aent "$WNC2" a@example.com tok-a; aent "$WNC2" b@example.com tok-b
    adead "$CNC2" tok-a; adead "$CNC2" tok-b
    arun "$WNC2" "$CNC2" authentication_failed; rc=$?
    report "0 hold 216" "$rc $(awk -F'\t' 'NR==1{print $2}' "$WNC2/data/switch-log.tsv") $(aticks)" \
        "arm: ... and with nowhere to move it decides, then waits a day on the credential like any authentication death"

    WNC3=$(aworld); CNC3=$(curlstub)
    alive "$WNC3" a@example.com tok-a
    aent "$WNC3" a@example.com tok-a; aent "$WNC3" b@example.com tok-b
    abody "$CNC3" tok-a 100 10 10; abody "$CNC3" tok-b 10 10 10
    arun "$WNC3" "$CNC3" rate_limit; rc=$?
    report "2 1" "$rc $(aswitches "$WNC3")" "arm: a cap death with no cache reaches the decision too, and a switch wakes the session"

    WNC4=$(aworld); CNC4=$(curlstub)
    alive "$WNC4" a@example.com tok-a
    aent "$WNC4" a@example.com tok-a; aent "$WNC4" b@example.com tok-b
    abody "$CNC4" tok-a 100 10 10; abody "$CNC4" tok-b 100 10 10
    arun "$WNC4" "$CNC4" rate_limit; rc=$?
    report "0 hold 0" "$rc $(awk -F'\t' 'NR==1{print $2}' "$WNC4/data/switch-log.tsv") $(aticks)" \
        "arm: ... and with no switch and no reset to sleep to it decides, then arms nothing"
    report absent "$([ -e "$WNC4/data/sessions/$UUID.rewaiter" ] && echo present || echo absent)" "arm: ... leaving no waiter behind"

    # ── a switch onto a Fable-spent login says what it bought ────────────────
    WA10=$(aworld); CA10=$(curlstub)
    alive "$WA10" a@example.com tok-a
    aent "$WA10" a@example.com tok-a; aent "$WA10" b@example.com tok-b
    abody "$CA10" tok-a 100 10 10
    abody "$CA10" tok-b 10 10 100     # serves every model except Fable
    mkcache "$WA10" a@example.com 10 10 $(( ABASE + 4000 )) $(( ABASE + 5000 ))
    arun "$WA10" "$CA10" rate_limit; rc=$?
    report 2 "$rc" "arm: a cap death answered by a Fable-spent login still wakes the session"
    report yes "$(asaid 'except Fable')" \
        "arm: ... told in one sentence that the new login cannot serve Fable"
    report no "$(asaid 'earlier cap no longer applies')" \
        "arm: ... and never told the earlier cap is gone, which for a Fable turn is false"

fi
}

sec_arm_early() {
if have jq && have perl; then
    arm_init
    # ── an early wake at next_eligible_at is not a reset wake ────────────────
    # The hold names the time its best rejected candidate climbs above the live
    # login. That shortens the sleep once; it does not become the target, and it
    # must never take the loop's own exit message.
    WA7=$(aworld); CA7=$(curlstub)
    alive "$WA7" a@example.com tok-a
    aent "$WA7" a@example.com tok-a; aent "$WA7" b@example.com tok-b
    abody "$CA7" tok-a 100 10 10
    abody "$CA7" tok-b 10 100 10 "$AI1" "$AI2" "$AI1"   # held down by its weekly, +1200 s
    mkcache "$WA7" a@example.com 10 10 $(( ABASE + 4000 )) $(( ABASE + 5000 ))
    arun "$WA7" "$CA7" rate_limit; rc=$?
    report 2 "$rc" "arm: a hold that names a time leaves the waiter armed on the reset it derived"
    report yes "$(asaid '5h rate-limit window has reset')" \
        "arm: ... and the wake-up still names the window that target came from"
    report no "$(asaid 'login switched')" "arm: ... which is not a switch"
    report 10 "$(aticks)" "arm: ... having slept the whole way to the 5h reset, through the early wake"
    report 2 "$(arows "$WA7")" "arm: ... re-deciding exactly once on the way"
    report "$(( ABASE + 1200 ))" "$(awk -F'\t' 'NR==2{print $1}' "$WA7/data/switch-log.tsv")" \
        "arm: ... at the time the first decision named, not at the reset"

    # The same shape where the re-decision can move: the early wake is then the
    # wake-up, at the named time rather than at the reset.
    WA8=$(aworld); CA8=$(curlstub)
    alive "$WA8" a@example.com tok-a
    aent "$WA8" a@example.com tok-a; aent "$WA8" b@example.com tok-b
    abody "$CA8" tok-a 100 10 10
    abody "$CA8" tok-b 10 10 10
    cp "$CA8/body.tok-b" "$CA8/next.tok-b"                 # what b's window becomes
    abody "$CA8" tok-b 10 100 10 "$AI1" "$AI2" "$AI1"       # and what it is now
    mv "$CA8/curl" "$CA8/curl.real"
    cat > "$CA8/curl" <<ATURNEOF
#!/bin/sh
"$CA8/curl.real" "\$@"
rc=\$?
# The candidate's weekly window turns over between the two decisions, which a
# body file can only do by being replaced once it has been served.
[ -f "$CA8/next.tok-b" ] && [ -f "$CA8/asked.tok-b" ] && mv "$CA8/next.tok-b" "$CA8/body.tok-b"
exit \$rc
ATURNEOF
    chmod +x "$CA8/curl"
    mkcache "$WA8" a@example.com 10 10 $(( ABASE + 4000 )) $(( ABASE + 5000 ))
    arun "$WA8" "$CA8" rate_limit; rc=$?
    report 2 "$rc" "arm: an early wake whose re-decision can move the box takes it"
    report yes "$(asaid 'login switched')" "arm: ... and says so rather than announcing a reset"
    report 3 "$(aticks)" "arm: ... having slept only to the time the first decision named"
    report tok-b "$(atok "$WA8")" "arm: ... with the candidate's credential installed"

    # ── min(target, -) and min(target, a stale epoch) are both the target ─────
    WA9=$(aworld); CA9=$(curlstub)
    alive "$WA9" a@example.com tok-a
    aent "$WA9" a@example.com tok-a; aent "$WA9" b@example.com tok-b
    abody "$CA9" tok-a 100 10 10
    adead "$CA9" tok-b               # a rejected candidate carries no reset at all
    mkcache "$WA9" a@example.com 10 10 $(( ABASE + 4000 )) $(( ABASE + 5000 ))
    arun "$WA9" "$CA9" rate_limit; rc=$?
    report 2 "$rc" "arm: a hold that names no time at all still wakes on the reset"
    report 10 "$(aticks)" "arm: ... an unknown next_eligible_at never shortens the sleep"
    report 1 "$(arows "$WA9")" "arm: ... and nothing re-decides on the way, with no time named"

    # Inside the cooldown, where a re-decision could only hold on it again.
    WA15=$(aworld); CA15=$(curlstub)
    alive "$WA15" a@example.com tok-a
    aent "$WA15" a@example.com tok-a; aent "$WA15" b@example.com tok-b
    abody "$CA15" tok-a 100 10 10
    abody "$CA15" tok-b 10 100 10 "$AI1" "$AISOON" "$AI1"   # its weekly turns over in 600 s
    mkcache "$WA15" a@example.com 10 10 $(( ABASE + 4000 )) $(( ABASE + 5000 ))
    arun "$WA15" "$CA15" rate_limit; rc=$?
    report 2 "$rc" "arm: a next_eligible_at inside the cooldown wakes nothing early"
    report 10 "$(aticks)" "arm: ... because the decision it would wake for cannot be taken yet"
    report 1 "$(arows "$WA15")" "arm: ... so nothing re-decides on the way"

    # Beyond the reset, which is the ordinary shape: a candidate held down by its
    # WEEKLY window names a time days out while the live login's five-hour target
    # is hours out. The named time may only ever shorten a sleep.
    WA16=$(aworld); CA16=$(curlstub)
    alive "$WA16" a@example.com tok-a
    aent "$WA16" a@example.com tok-a; aent "$WA16" b@example.com tok-b
    abody "$CA16" tok-a 100 10 10
    abody "$CA16" tok-b 10 100 10 "$AI1" "$AILATE" "$AI1"   # its weekly turns over past the reset
    mkcache "$WA16" a@example.com 10 10 $(( ABASE + 4000 )) $(( ABASE + 5000 ))
    arun "$WA16" "$CA16" rate_limit; rc=$?
    report 2 "$rc" "arm: a next_eligible_at past the reset does not lengthen the sleep"
    report yes "$(asaid '5h rate-limit window has reset')" \
        "arm: ... so the wake-up is not delivered hours after the window it names turned over"
    report 10 "$(aticks)" "arm: ... the sleep still ends at the 5h reset"
    report 1 "$(arows "$WA16")" "arm: ... and nothing re-decides on the way, with a time named past the reset"

fi
}

sec_arm_race() {
if have jq && have perl; then
    arm_init
    # ── every spawn decides; the lock makes it one decision ──────────────────
    WA12=$(aworld); CA12=$(curlstub)
    alive "$WA12" a@example.com tok-a
    aent "$WA12" a@example.com tok-a; aent "$WA12" b@example.com tok-b
    abody "$CA12" tok-a 100 10 10; abody "$CA12" tok-b 10 10 10
    mv "$CA12/curl" "$CA12/curl.real"
    printf '#!/bin/sh\n%s 2\nexec "%s/curl.real" "$@"\n' "$AREALSLEEP" "$CA12" > "$CA12/curl"
    chmod +x "$CA12/curl"
    mkcache "$WA12" a@example.com 10 10 $(( ABASE - 100 )) $(( ABASE - 50 ))
    : > "$AB/ticks"
    for i in 1 2 3; do
        ( aspawn "$WA12" "$CA12" rate_limit "sid-$i" 2>/dev/null; echo $? > "$TMP/arm-race.rc.$i" ) &
    done
    wait
    report 1 "$(aswitches "$WA12")" "arm: three spawns racing one cap produce exactly one switch"
    report 1 "$(cat "$TMP/arm-race.rc.1" "$TMP/arm-race.rc.2" "$TMP/arm-race.rc.3" | grep -c '^2$' || true)" \
        "arm: ... and exactly one of them wakes its session"

    # ── the tier a waiter reads when it never saw the decision ───────────────
    # A waiter woken by the config-directory watch sees the files change and not
    # the decision behind them, so the landing tier comes off the audit row.
    if have inotifywait; then
        WA11=$(aworld)
        alive "$WA11" a@example.com tok-a
        aent "$WA11" a@example.com tok-a          # one entry: the decision refuses, the waiter just arms
        ANOWR=$(date +%s)
        mkcache "$WA11" a@example.com 95 10 $(( ANOWR + 3600 )) $(( ANOWR + 36000 ))
        ( printf '{"session_id":"%s","hook_event_name":"StopFailure","error_type":"rate_limit"}' "$UUID" \
          | env -i PATH="$PATH" HOME="$FH" TZ=UTC \
                CLAUDE_CONFIG_DIR="$WA11/cfg" SESSION_DATA_DIR="$WA11/data" \
                SESSION_ACCOUNTS_DIR="$WA11/vault" CLAUDE_CODE_SESSION_ID="$UUID" \
                bash -c 'exec -a claude bash "$@"' _ "$TMP/arm-asclaude.sh" "$BIN" --rewake-waiter \
                >/dev/null 2>"$WA11/err"; echo $? > "$WA11/rc" ) &
        AWPID=$!
        wait_exists "$WA11/data/sessions/$UUID.rewaiter" 150
        report present "$([ -e "$WA11/data/sessions/$UUID.rewaiter" ] && echo present || echo absent)" \
            "arm: a decision that refuses leaves the waiter armed on its reset"
        wait_watching "$WA11/data/sessions/$UUID.rewaiter"
        printf '%s\tswitch\ta@example.com\tb@example.com\tcap\tclimbed\t-\tsid=-;tier=1;notify=off\n' \
            "$(date +%s)" >> "$WA11/data/switch-log.tsv"
        # Another process's switch: b's credential installed, then its identity.
        # The identity alone is not a switch, since the credential names the login.
        aent "$WA11" b@example.com tok-b
        alive "$WA11" b@example.com tok-b
        wait_exists "$WA11/rc" 250
        wait "$AWPID" 2>/dev/null
        report 2 "$(cat "$WA11/rc" 2>/dev/null)" "arm: a waiter woken by a switch it did not take exits 2"
        report yes "$(grep -q 'except Fable' "$WA11/err" && echo yes || echo no)" \
            "arm: ... reading the landing tier off the audit row, having never seen the decision"
    else
        skip "arm: the tier a waiter reads off the audit row" "no inotifywait"
    fi
fi
}

sec_doctor_switcher() {
echo "--- doctor: the switcher and the vault's own identities ---"

if ! have jq; then
    skip "doctor: the switcher check" "needs jq"
else
    DCW=$(mktemp -d "$TMP/dcw.XXXXXX")            # a cwd carrying no project settings
    DCB=$(mktemp -d "$TMP/dcb.XXXXXX"); ln -sf "$BIN" "$DCB/session"
    # The doctor only asks whether curl EXISTS, never runs it — and the bash 3.2
    # image has no curl at all, so the stub is what makes the two legs agree.
    DCC=$(curlstub)

    ddoc() {  # WORLD [VAR=VAL ...] -> the whole report, stderr folded in
        local w=$1; shift
        local e=""
        while [ $# -gt 0 ]; do e="$e $1"; shift; done
        ( cd "$DCW" && env -i PATH="$DCC:$DCB:$PATH" HOME="$FH" TZ=UTC \
            CLAUDE_CONFIG_DIR="$w/cfg" SESSION_DATA_DIR="$w/data" \
            SESSION_ACCOUNTS_DIR="$w/vault" CLAUDE_CODE_SESSION_ID="$UUID" \
            $e timeout 60 bash "$BIN" doctor 2>&1 )
    }
    dcstate() {  # OUTPUT LABEL -> the state on that check's first line, empty if absent
        printf '%s' "$1" | awk -v l="$2" '
            { s = $1; $1 = ""; sub(/^ +/, "")
              if (index($0, l) == 1) { print s; exit } }'
    }
    dcsays() {  # OUTPUT LABEL TEXT -> yes when any line with that label carries it
        printf '%s' "$1" | awk -v l="$2" -v t="$3" '
            { $1 = ""; sub(/^ +/, "")
              if (index($0, l) == 1 && index($0, t) > 0) found = 1 }
            END { if (found) print "yes"; else print "no" }'
    }
    dcvent() {  # WORLD LOGIN [TOKEN] — a vault entry filed under its own identity
        printf '{"email":"%s","login":"%s","oauthAccount":{"emailAddress":"%s"},"claudeAiOauth":{"accessToken":"%s","expiresAt":9999999999000}}\n' \
            "$2" "$2" "$2" "${3:-tok-$2}" > "$1/vault/$2.json"
    }
    dcarm() {  # WORLD stop|pair|prompt|unarmed|none — the rewake entries in settings.json
        local rw="bash $SDIR/session --rewake-waiter"
        case "$2" in
            stop)    jq -n --arg rw "$rw" '{hooks: {StopFailure: [{hooks: [{type:"command", command:$rw, asyncRewake:true, timeout:700000}]}]}}' ;;
            pair)    jq -n --arg rw "$rw" '{hooks: {UserPromptSubmit: [{hooks: [{type:"command", command:$rw, asyncRewake:true, timeout:700000}]}],
                                                    StopFailure:      [{hooks: [{type:"command", command:$rw, asyncRewake:true, timeout:700000}]}]}}' ;;
            prompt)  jq -n --arg rw "$rw" '{hooks: {UserPromptSubmit: [{hooks: [{type:"command", command:$rw, asyncRewake:true, timeout:700000}]}]}}' ;;
            unarmed) jq -n --arg rw "$rw" '{hooks: {StopFailure:      [{hooks: [{type:"command", command:$rw, timeout:700000}]}]}}' ;;
            none)    printf '{}\n' ;;
        esac > "$1/cfg/settings.json"
    }
    dcworld() {  # -> a world in which every state the switcher reads is healthy
        local w n
        w=$(world); mkdir -p "$w/vault"; chmod 700 "$w/data"; n=$(date +%s)
        mklogin "$w" a@example.com
        printf '{"claudeAiOauth":{"accessToken":"live-a","expiresAt":9999999999000}}\n' > "$w/cfg/.credentials.json"
        dcvent "$w" a@example.com; dcvent "$w" b@example.com
        dcarm "$w" stop
        mkcache "$w" a@example.com 10 10 $(( n + 600 )) $(( n + 6000 ))
        # 601 and 301 seconds: acct_age floors at the minute, so the rendered
        # "10m" and "5m" survive any delay under 59s between here and the run.
        printf '%s\t%s\ts\tp1\t-\t-\n%s\t%s\tf\tp1\trate_limit\t-\n' \
            $(( n - 400 )) "$UUID" $(( n - 301 )) "$UUID" > "$w/data/turn-log.tsv"
        printf '%s\tswitch\ta@example.com\tb@example.com\tcap\tclimbed\t-\tsid=x;tier=2\n' \
            $(( n - 601 )) > "$w/data/switch-log.tsv"
        printf '%s\n' "$w"
    }

    # ── everything wired: the ok line carries the five facts a reader needs ──
    WDC=$(dcworld)
    DCOK=$(ddoc "$WDC"); rc=$?
    report 0 "$rc" "doctor: a switcher with everything it needs is not a failure"
    report ok "$(dcstate "$DCOK" switcher)" "doctor: ... and the switcher check reads ok"
    report yes "$(dcsays "$DCOK" switcher 'on ·')" "doctor: ... naming the mode it is in"
    report yes "$(dcsays "$DCOK" switcher 'notify none')" "doctor: ... the notify target"
    report yes "$(dcsays "$DCOK" switcher '2 logins, 2 with a token')" \
        "doctor: ... the vault's size beside how many of its entries carry a token at all"
    report yes "$(dcsays "$DCOK" switcher 'newest decision: switch (10m)')" \
        "doctor: ... and the newest decision with its age"
    report yes "$(dcsays "$DCOK" switcher 'newest cap death (5m)')" \
        "doctor: the newest cap death is printed beside it, so a switcher that runs and records nothing reads as a gap"

    # ── the notify seam ──────────────────────────────────────────────────────
    DCNOT="$TMP/dc-notify.sh"; printf '#!/bin/sh\nexit 0\n' > "$DCNOT"; chmod 755 "$DCNOT"
    out=$(ddoc "$WDC" SESSION_SWITCH_NOTIFY="$DCNOT")
    report yes "$(dcsays "$out" switcher "notify $DCNOT")" "doctor: an executable notify seam is named on the line"
    chmod 644 "$DCNOT"
    out=$(ddoc "$WDC" SESSION_SWITCH_NOTIFY="$DCNOT"); rc=$?
    report 1 "$rc" "doctor: a notify path that cannot be run is a failure"
    report FAIL "$(dcstate "$out" switcher)" \
        "doctor: ... because the switch would be taken and never announced"
    chmod 755 "$DCNOT"

    # ── the kill switch, and a value it cannot read ──────────────────────────
    out=$(ddoc "$WDC" SESSION_AUTO_SWITCH=off); rc=$?
    report 0 "$rc" "doctor: a switcher deliberately turned off is not a failure"
    report pending "$(dcstate "$out" switcher)" "doctor: ... it is pending"
    report yes "$(dcsays "$out" switcher SESSION_AUTO_SWITCH)" "doctor: ... naming the knob that turned it off"

    out=$(ddoc "$WDC" SESSION_AUTO_SWITCH=yes); rc=$?
    report 1 "$rc" "doctor: a mode the verb cannot read is a failure, not an absence"
    report FAIL "$(dcstate "$out" switcher)" "doctor: ... every decision would refuse on it"

    out=$(ddoc "$WDC" SESSION_PRE_SWITCH_COMPACT=off); rc=$?
    report 0 "$rc" "doctor: the compaction ahead of a switch turned off is not a failure"
    report yes "$(dcsays "$out" switcher 'compaction ahead of a switch off')" "doctor: ... and the switcher line says so"
    out=$(ddoc "$WDC")
    report yes "$(dcsays "$out" switcher 'compaction ahead of a switch on')" "doctor: ... where it is on, the line says that"
    out=$(ddoc "$WDC" SESSION_PRE_SWITCH_COMPACT=sometimes); rc=$?
    report 1 "$rc" "doctor: a value for it that is neither on nor off is a failure"
    report yes "$(dcsays "$out" switcher SESSION_PRE_SWITCH_COMPACT)" "doctor: ... naming the knob"

    # ── the compaction of a closed session: its own line, whatever the switcher is ──
    DCCL=$(mktemp -d "$TMP/dccl.XXXXXX"); printf '#!/bin/sh\nexit 0\n' > "$DCCL/claude"; chmod +x "$DCCL/claude"
    dcend() {  # WORLD — settings.json with the SessionEnd entry the installer writes
        jq --arg c "bash $SDIR/session --session-end || true" \
           '.hooks.SessionEnd = [{hooks: [{type:"command", command:$c, timeout:2}]}]' "$1/cfg/settings.json" > "$1/cfg/s.tmp" \
            && mv "$1/cfg/s.tmp" "$1/cfg/settings.json"
    }
    out=$(ddoc "$WDC" SESSION_CLOSE_COMPACT=off); rc=$?
    report 0 "$rc" "doctor [close compaction]: turned off is not a failure"
    report pending "$(dcstate "$out" compaction)" "doctor [close compaction]: ... it is pending"
    report yes "$(dcsays "$out" compaction SESSION_CLOSE_COMPACT)" "doctor [close compaction]: ... naming the knob"
    out=$(ddoc "$WDC" SESSION_CLOSE_COMPACT=sometimes); rc=$?
    report 1 "$rc" "doctor [close compaction]: a value that is neither on nor off is a failure"
    report yes "$(dcsays "$out" compaction SESSION_CLOSE_COMPACT)" "doctor [close compaction]: ... naming the knob"
    out=$(ddoc "$WDC" SESSION_AUTO_SWITCH=off SESSION_CLOSE_COMPACT=off)
    report pending "$(dcstate "$out" compaction)" "doctor [close compaction]: the switcher being off does not turn it off, nor decide its line"

    # ── the attended hold's own switch: a line only when its value is unreadable ──
    out=$(ddoc "$WDC" SESSION_COMPACT_HOLD=sometimes); rc=$?
    report 1 "$rc" "doctor [compaction hold]: a value that is neither attended nor off is a failure"
    report FAIL "$(dcstate "$out" hold)" "doctor [compaction hold]: ... on a line of its own"
    report yes "$(dcsays "$out" hold SESSION_COMPACT_HOLD)" "doctor [compaction hold]: ... naming the knob"
    for v in off attended; do
        out=$(ddoc "$WDC" SESSION_COMPACT_HOLD=$v); rc=$?
        report "0 []" "$rc [$(dcstate "$out" hold)]" "doctor [compaction hold]: $v is not a failure and adds no line"
    done
    out=$(ddoc "$WDC" PATH="$DCCL:$DCC:$DCB:$PATH")
    report pending "$(dcstate "$out" compaction)" "doctor [close compaction]: no SessionEnd entry: nothing starts it"
    report yes "$(dcsays "$out" compaction '--session-end')" "doctor [close compaction]: ... and the line says which entry"
    WDC3=$(dcworld); dcend "$WDC3"
    out=$(ddoc "$WDC3" PATH="$DCC:$DCB:$(minipath claude)"); rc=$?
    report pending "$(dcstate "$out" compaction)" "doctor [close compaction]: no claude on PATH: the run could not start"
    report 0 "$rc" "doctor [close compaction]: ... which is not a failure"
    out=$(ddoc "$WDC3" PATH="$DCCL:$DCC:$DCB:$PATH"); rc=$?
    report ok "$(dcstate "$out" compaction)" "doctor [close compaction]: wired, with claude on PATH: ok"
    report yes "$(dcsays "$out" compaction 'nothing logged yet')" "doctor [close compaction]: ... and says nothing has been logged"
    printf '%s\t%s\tskipped\topen again in process 1\t-\n%s\t%s\tcompacted\t-\ttokens=1->1\n' \
        $(( $(date +%s) - 7200 )) "$UUID" $(( $(date +%s) - 120 )) "$UUID" > "$WDC3/data/close-compact-log.tsv"
    out=$(ddoc "$WDC3" PATH="$DCCL:$DCC:$DCB:$PATH")
    report yes "$(dcsays "$out" compaction 'newest compacted 0h02m ago')" "doctor [close compaction]: ... and, once it has, the newest row's event and age"

    # ── the trigger's wiring, probed structurally rather than by grep ────────
    WDC2=$(dcworld); dcarm "$WDC2" prompt
    out=$(ddoc "$WDC2"); rc=$?
    report 1 "$rc" "doctor: an armed waiter on UserPromptSubmit alone carries no cap death to a decision"
    report FAIL "$(dcstate "$out" switcher)" "doctor: ... so the switcher check fails"
    report pending "$(dcstate "$out" auto-resume)" \
        "doctor: ... and auto-resume reads off, since an entry on that event arms nothing"

    WDC2b=$(dcworld); dcarm "$WDC2b" pair
    out=$(ddoc "$WDC2b"); rc=$?
    report 0 "$rc" "doctor: the pair an earlier install wrote is not a failure"
    report ok "$(dcstate "$out" switcher)" "doctor: ... the StopFailure entry is what the switcher needs"
    report yes "$(dcsays "$out" auto-resume '1 StopFailure entr')" "doctor: ... and the only entry auto-resume counts"

    WDC3=$(dcworld); dcarm "$WDC3" unarmed
    out=$(ddoc "$WDC3"); rc=$?
    report 1 "$rc" "doctor: a StopFailure entry without asyncRewake runs synchronously and wakes nobody"
    report FAIL "$(dcstate "$out" switcher)" \
        "doctor: ... and a grep for the command would have passed it, which is why the probe is structural"

    # ── the states that are pending rather than wrong ────────────────────────
    WDC4=$(dcworld); rm -f "$WDC4/cfg/.credentials.json"
    out=$(ddoc "$WDC4"); rc=$?
    report 0 "$rc" "doctor: a config dir with no credentials file is pending, not a failure"
    report pending "$(dcstate "$out" switcher)" "doctor: ... the shape a macOS Keychain install has, which this build cannot swap"
    report yes "$(dcsays "$out" switcher '.credentials.json')" "doctor: ... naming the file it looked for"

    WDC5=$(dcworld); rm -f "$WDC5/vault/b@example.com.json"
    out=$(ddoc "$WDC5"); rc=$?
    report 0 "$rc" "doctor: one vaulted login is pending — there is nowhere to switch to yet"
    report pending "$(dcstate "$out" switcher)" "doctor: ... rather than a failure"
    report yes "$(dcsays "$out" switcher '1 vaulted login')" "doctor: ... counting what the vault holds"

    WDC6=$(dcworld); rm -f "$WDC6/data/last-status.a@example.com.json"
    out=$(ddoc "$WDC6"); rc=$?
    report 0 "$rc" "doctor: a live login with no statusline cache is not a failure"
    report ok "$(dcstate "$out" switcher)" \
        "doctor: ... and reads ok, because a decision needs no cache"

    WDC7=$(dcworld)
    out=$(ddoc "$WDC7" PATH="$(minipath curl):$DCB"); rc=$?
    report 0 "$rc" "doctor: a host without curl still reaches a decision, on frozen figures"
    report pending "$(dcstate "$out" switcher)" "doctor: ... so it is pending, not a failure"
    report yes "$(dcsays "$out" switcher curl)" "doctor: ... naming what is missing"

    # ── a decision in flight ─────────────────────────────────────────────────
    WDC8=$(dcworld)
    hold_lock "$WDC8"
    out=$(ddoc "$WDC8")
    report yes "$(dcsays "$out" switcher 'lock not free')" "doctor: a decision in flight is visible on the lock"
    release_lock
    out=$(ddoc "$WDC8")
    report no "$(dcsays "$out" switcher 'lock not free')" "doctor: ... and once it has finished the lock is free again"

    # ── the deferred guard, made visible ─────────────────────────────────────
    WDC9=$(dcworld); dcn=$(date +%s)
    { printf '%s\tswitch\ta@example.com\tb@example.com\tcap\tclimbed\t-\tsid=x;scoped=2\n' $(( dcn - 615 ))
      printf '%s\trefuse\tb@example.com\t-\tmanual\tblank-credential\t-\tnotify=off\n' $(( dcn - 60 ))
    } > "$WDC9/data/switch-log.tsv"
    out=$(ddoc "$WDC9"); rc=$?
    report 0 "$rc" "doctor: a second model-scoped weekly window is information, not a failure"
    report yes "$(dcsays "$out" switcher '2 model-scoped')" \
        "doctor: ... read from the newest row that CARRIES scoped=, which the refusal above it does not"
    report no "$(dcsays "$DCOK" switcher 'model-scoped')" \
        "doctor: a log whose newest row counted one window says nothing about it"

    WDC10=$(dcworld)
    printf '{"error":{"type":"rate_limit_error"}}\n' > "$WDC10/data/probe-body.b@example.com.json"
    out=$(ddoc "$WDC10"); rc=$?
    report 0 "$rc" "doctor: a usage response no window could be read from is reported, not failed on"
    report yes "$(dcsays "$out" switcher 'probe-body.b@example.com.json')" \
        "doctor: ... naming the file, because a good probe deletes it and its presence describes the LAST response"
    report no "$(dcsays "$DCOK" switcher 'probe-body')" "doctor: ... and says nothing when no such body is on disk"

    # ── how many of the vault's entries could authenticate ───────────────────
    WDC11=$(dcworld)
    printf '{"email":"c@example.com","login":"c@example.com","oauthAccount":{"emailAddress":"c@example.com"},"claudeAiOauth":{"accessToken":"","expiresAt":9999999999000}}\n' \
        > "$WDC11/vault/c@example.com.json"
    out=$(ddoc "$WDC11")
    report yes "$(dcsays "$out" switcher '3 logins, 2 with a token')" \
        "doctor: an entry whose access token is empty is in the vault and is not a login anything could authenticate as"

    # The figure is about what the vault CARRIES. A token that has since lapsed
    # is still a token; the probe is what calls it lapsed, and the decision then
    # runs on that login's frozen figures rather than skipping it.
    WDC11b=$(dcworld)
    printf '{"email":"c@example.com","login":"c@example.com","oauthAccount":{"emailAddress":"c@example.com"},"claudeAiOauth":{"accessToken":"t","expiresAt":1000000000000}}\n' \
        > "$WDC11b/vault/c@example.com.json"
    out=$(ddoc "$WDC11b"); rc=$?
    report 0 "$rc" "doctor: a vault entry whose token has lapsed is not a failure"
    report yes "$(dcsays "$out" switcher '3 logins, 3 with a token')" \
        "doctor: ... and it still counts, because the figure names what the entry carries, not what the endpoint would say"

    # ── the gap, with nothing on the switcher's side of it ───────────────────
    WDC12=$(dcworld); rm -f "$WDC12/data/switch-log.tsv"
    out=$(ddoc "$WDC12")
    report yes "$(dcsays "$out" switcher 'no decision recorded yet')" \
        "doctor: a switcher that has decided nothing says so"
    report yes "$(dcsays "$out" switcher 'newest cap death (5m)')" \
        "doctor: ... beside the cap death it did not act on, which is the gap worth seeing"

    report "" "$(dcstate "$DCOK" vault)" "doctor: a vault with nothing mislabelled says nothing"

    # ── a setting nothing reads is not the doctor's business ────────────────
    WDC13=$(dcworld)   # the section's first world has outlived the doctor's two-minute cache age
    out=$(ddoc "$WDC13" USAGE_WARN_PCT=ninety); rc=$?
    report 0 "$rc" "doctor: a USAGE_WARN_PCT that is not a number is not a failure"
    report "" "$(dcstate "$out" 'warn pct')" "doctor: ... and has no line of its own"
fi
}

sec_swap_save() {
echo "--- swap-save: the blank-credential refusal inside a locked decision ---"

# The 2026-09-15 shape met by the DECISION rather than by the statusline: the
# live credential is structurally perfect and empty, so the swap's "never lose
# the login being replaced" save refuses — and it refuses inside the lock,
# because lock_run execs its command. Anything that refusal backgrounds there
# inherits the lock descriptor and holds switch.lock for as long as it lives,
# so a notifier that hangs (a push to a phone on a dead network) would leave
# every later decision reading the lock as another decision in flight.
if ! have jq || ! have perl; then
    skip "swap-save: the refusal inside the lock" "needs jq and perl"
else
    svent() {  # WORLD LOGIN TOKEN — a vault entry the candidate screening accepts
        printf '{"email":"%s","login":"%s","oauthAccount":{"emailAddress":"%s"},"claudeAiOauth":{"accessToken":"%s","expiresAt":9999999999000}}\n' \
            "$2" "$2" "$2" "$3" > "$1/vault/$2.json"
    }
    sbody() {  # STUB TOKEN FIVE WEEK FABLE
        local iso='2099-01-01T00:00:00+00:00'
        printf '{"limits":[{"kind":"session","percent":%s,"resets_at":"%s"},{"kind":"weekly_all","percent":%s,"resets_at":"%s"},{"kind":"weekly_scoped","percent":%s,"resets_at":"%s","scope":{"model":{"display_name":"Fable"}}}]}\n' \
            "$3" "$iso" "$4" "$iso" "$5" "$iso" > "$1/body.$2"
    }
    sworld() {  # -> a world whose live credential is blank and whose frozen 5h window is spent
        local w n; w=$(world); mkdir -p "$w/vault"; n=$(date +%s)
        mklogin "$w" a@example.com
        printf '{"claudeAiOauth":{"accessToken":"","refreshToken":"","expiresAt":0},"mcpOAuth":{"granola":"keep-me"}}\n' \
            > "$w/cfg/.credentials.json"
        svent "$w" a@example.com tok-a; svent "$w" b@example.com tok-b
        # A blank live token already serves nothing (see blank-live), so this
        # spent cache is not what makes the candidate admissible; it only keeps
        # the world looking like a capped one.
        mkcache "$w" a@example.com 100 10 $(( n + 600 )) $(( n + 6000 ))
        printf '%s\n' "$w"
    }
    sauto() {  # WORLD PATH NOTIFY — one decision, stderr folded in
        sess "$1" PATH="$2" SESSION_ACCOUNTS_DIR="$1/vault" \
            SESSION_SWITCH_NOTIFY="$3" -- account auto --trigger cap --sid sid-s 2>&1
    }
    skv() {  # KEY OUTPUT -> the value of one k=v line
        printf '%s\n' "$2" | awk -F= -v k="$1" '$1 == k { print substr($0, length(k) + 2); exit }'
    }
    swait() {  # FILE LINES — the seam fires in the background, so poll for it
        # `grep -c` prints its count AND exits 1 on zero matches, so a trailing
        # `|| echo 0` appends a second line to the count rather than supplying a
        # missing one, and the comparison is handed "0\n0" instead of 0.
        local n=0 have
        while have=$(grep -c . "$1" 2>/dev/null); [ "${have:-0}" -lt "$2" ] && [ "$n" -lt 25 ]; do
            sleep 0.2 2>/dev/null || sleep 1
            n=$(( n + 1 ))
        done
    }

    # ── a notifier that never returns must not pin the decision lock ─────────
    WS1=$(sworld); CS1=$(curlstub)
    sbody "$CS1" tok-b 10 10 10
    SHANG="$TMP/swap-save-hang.sh"; printf '#!/bin/sh\nsleep 30\n' > "$SHANG"; chmod 755 "$SHANG"
    out=$(sauto "$WS1" "$CS1:$PATH" "$SHANG"); rc=$?
    report 0 "$rc" "swap-save: a decision whose outgoing credential cannot be vaulted still switches"
    report switch "$(skv ev "$out")" "swap-save: ... saying so on its own output channel"
    report tok-b "$(jq -r '.claudeAiOauth.accessToken' "$WS1/cfg/.credentials.json")" \
        "swap-save: ... having installed the candidate's credential"
    report 0 "$(lock_run "$WS1/data/switch.lock" true >/dev/null 2>&1; echo $?)" \
        "swap-save: ... and holding the lock no longer, which a refusal fired inside it would"

    # ── the row is the durable record; the push is what the lock forbids ─────
    WS2=$(sworld); CS2=$(curlstub); SLOG2="$WS2/data/switch-log.tsv"
    sbody "$CS2" tok-b 10 10 10
    SNOTE="$TMP/swap-save-notified"; SNOTIFY="$TMP/swap-save-notify.sh"
    printf '#!/bin/sh\nprintf "%%s\\n" "$1" >> "%s"\n' "$SNOTE" > "$SNOTIFY"; chmod 755 "$SNOTIFY"
    sauto "$WS2" "$CS2:$PATH" "$SNOTIFY" >/dev/null
    report 1 "$(awk -F'\t' '$2 == "refuse"' "$SLOG2" | grep -c . || true)" \
        "swap-save: the refusal still writes its audit row, which is the record doctor reads"
    report 'refuse a@example.com - manual blank-credential -' \
        "$(awk -F'\t' '$2 == "refuse" { print $2, $3, $4, $5, $6, $7 }' "$SLOG2")" \
        "swap-save: ... naming the login it refused and why"
    report notify=off "$(awk -F'\t' '$2 == "refuse" { print $8 }' "$SLOG2")" \
        "swap-save: ... and recording that nothing was pushed, rather than claiming a push"
    # Two lines are waited for and one must arrive: the switch's, fired by the
    # parent once the locked child is gone. The wait has to outlast a second
    # that never comes, or a passing run would only be a fast one.
    swait "$SNOTE" 2
    report 1 "$(grep -c . "$SNOTE" 2>/dev/null || true)" \
        "swap-save: the switch is still announced, from outside the lock"
    report no "$(grep -q 'is signed out' "$SNOTE" && echo yes || echo no)" \
        "swap-save: ... and the refusal beneath it announces nothing at all"

    # ── the swap's other caller, where no lock is involved at all ────────────
    # `use` is quiet for a different reason: the swap discards acct_save's
    # stderr, so this path has never shown the refusal either way, and the row
    # is the whole record of it.
    WS4=$(sworld); CS4=$(curlstub)
    sbody "$CS4" tok-a 10 10 10; sbody "$CS4" tok-b 10 10 10
    : > "$SNOTE"
    sess "$WS4" PATH="$CS4:$PATH" SESSION_ACCOUNTS_DIR="$WS4/vault" \
        SESSION_SWITCH_NOTIFY="$SNOTIFY" -- account use b@example.com >/dev/null 2>&1
    report notify=off "$(awk -F'\t' '$2 == "refuse" { print $8 }' "$WS4/data/switch-log.tsv")" \
        "swap-save [use]: a blank outgoing credential is recorded by the manual switch too"
    swait "$SNOTE" 1
    report 0 "$(grep -c . "$SNOTE" 2>/dev/null || true)" \
        "swap-save [use]: ... and announces nothing, there being no switch seam on this verb"

    # ── the same on the backend macOS runs ───────────────────────────────────
    # Without flock(1), lock_run locks through perl, which pins the descriptor
    # across the exec ($^F=10) — so a grandchild inherits the lock there too,
    # and the case has to be answered on both backends, not on this host's.
    SNOFLOCK=$(minipath flock)
    if PATH="$SNOFLOCK" command -v flock >/dev/null 2>&1; then
        skip "swap-save [perl]" "flock is still on the minimal PATH"
    else
        WS3=$(sworld); CS3=$(curlstub)
        sbody "$CS3" tok-b 10 10 10
        out=$(sauto "$WS3" "$CS3:$SNOFLOCK" "$SHANG")
        report switch "$(skv ev "$out")" "swap-save [perl]: the decision switches under the perl lock too"
        report 0 "$(lock_run "$WS3/data/switch.lock" true >/dev/null 2>&1; echo $?)" \
            "swap-save [perl]: ... and leaves the lock free behind it"
    fi
fi
}

sec_wake_channel() {
echo "--- wake-channel: on the rewake entry, only the wake-up itself may speak ---"

# `--rewake-waiter` is an asyncRewake hook: exiting 2 with text on stderr
# delivers that text to the model as an automated wake-up. So stderr there is a
# channel into a live session rather than a log, and it is shared — whatever any
# earlier line wrote to it arrives glued to the front of the wake message. Every
# session on the box runs this hook, unattended, so both halves of that are
# box-wide.
if ! have jq; then
    skip "wake-channel: the rewake stderr channel" "no jq"
else
    WWC=$(world); mkdir -p "$WWC/vault"; mklogin "$WWC" me@example.com
    WCREW=$(printf '{"session_id":"%s","hook_event_name":"StopFailure","error_type":"rate_limit"}' "$UUID")
    WCERR="$TMP/wake-channel.err"

    # The waiter fails closed without a claude ancestor, so reaching the channel
    # at all needs one. Same shape as case 17's, kept local so this block stands
    # on its own.
    cat > "$TMP/wc-asclaude.sh" <<'WCEOF'
b=$1; shift
timeout 60 bash "$b" "$@"
WCEOF
    wc_sess() {  # WORLD [VAR=VAL ...] -- <session args>
        local w=$1; shift
        local e=""
        while [ $# -gt 0 ] && [ "$1" != -- ]; do e="$e $1"; shift; done
        [ "${1:-}" = -- ] && shift
        env -i PATH="$PATH" HOME="$FH" TZ=UTC \
            CLAUDE_CONFIG_DIR="$w/cfg" SESSION_DATA_DIR="$w/data" \
            SESSION_ACCOUNTS_DIR="$w/vault" SESSION_SWITCH_NOTIFY="" \
            CLAUDE_CODE_SESSION_ID="$UUID" $e \
            bash -c 'exec -a claude bash "$@"' _ "$TMP/wc-asclaude.sh" "$BIN" "$@"
    }

    # ── a refusal is not a wake-up ────────────────────────────────────────────
    # Exit 2 on this entry would be a wake-up carrying the refusal as its
    # message, so a spawn that cannot go on exits 0. It is also what says no
    # waiter was armed: this world's reset is an hour out, so a spawn that armed
    # would still be sleeping when `timeout 60` cut it down, and the status
    # would be 124.
    NOWC=$(date +%s)
    mkcache "$WWC" me@example.com 95 10 $(( NOWC + 3600 )) $(( NOWC + 36000 ))

    # An argument this build does not know: the door an install whose
    # settings.json has drifted from its binary would take. Silence beats a
    # wake-up carrying an empty message.
    err=$( (printf '%s' "$WCREW" | wc_sess "$WWC" -- --rewake-waiter --no-such-flag >/dev/null) 2>&1 ); rc=$?
    report 0 "$rc" "wake-channel: an argument this build does not know does not wake the session"
    report "" "$err" "wake-channel: ... nor put its complaint where the wake-up goes"

    # ── nothing rides in front of a wake that does fire ───────────────────────
    # The conf permission warning is the producer nearest the top of the file:
    # the lib emits it at source time, long before any wake is decided.
    NOWC=$(date +%s)
    mkcache "$WWC" me@example.com 95 10 $(( NOWC + 6 )) $(( NOWC + 8 ))
    printf 'SESSION_AUTO_SWITCH="${SESSION_AUTO_SWITCH:-on}"\n' > "$WWC/cfg/session.conf"
    chmod 666 "$WWC/cfg/session.conf"
    printf '%s' "$WCREW" | wc_sess "$WWC" -- --rewake-waiter >/dev/null 2>"$WCERR"; rc=$?
    report 2 "$rc" "wake-channel: a group-writable session.conf still lets the reset wake fire"
    report 1 "$(grep -c . "$WCERR")" "wake-channel: ... on exactly one line"
    report yes "$(grep -q 'rate-limit window has reset' "$WCERR" && echo yes || echo no)" \
        "wake-channel: ... which is the wake-up"
    report no "$(grep -q 'group- or world-writable' "$WCERR" && echo yes || echo no)" \
        "wake-channel: ... and not the lib's warning about the conf glued to its front"
    rm -f "$WWC/cfg/session.conf"

    # The other confirmed producer is the statusline cache read, whose jq is the
    # one on this path that never had its stderr redirected. A cap death a
    # switch can answer is the wake that reaches the model with it: the decision
    # runs before the cache is consulted for a sleep target, so an unreadable
    # cache does not stop it.
    if ! have perl; then
        skip "wake-channel: the switch wake behind an unreadable cache" "no perl"
    else
        WWC2=$(world); mkdir -p "$WWC2/vault"; mklogin "$WWC2" a@example.com
        WCEXP=$(( $(date +%s) + 86400 ))
        printf '{"claudeAiOauth":{"accessToken":"tok-a","expiresAt":%s000}}\n' "$WCEXP" \
            > "$WWC2/cfg/.credentials.json"
        for wcl in a b; do
            printf '{"email":"%s@example.com","login":"%s@example.com","oauthAccount":{"emailAddress":"%s@example.com"},"claudeAiOauth":{"accessToken":"tok-%s","expiresAt":%s000}}\n' \
                "$wcl" "$wcl" "$wcl" "$wcl" "$WCEXP" > "$WWC2/vault/$wcl@example.com.json"
        done
        WCC=$(curlstub)
        wcbody() {  # STUB TOKEN FIVE%
            local iso='2099-01-01T00:00:00+00:00'
            printf '{"limits":[{"kind":"session","percent":%s,"resets_at":"%s"},{"kind":"weekly_all","percent":10,"resets_at":"%s"},{"kind":"weekly_scoped","percent":10,"resets_at":"%s","scope":{"model":{"display_name":"Fable"}}}]}\n' \
                "$3" "$iso" "$iso" "$iso" > "$1/body.$2"
        }
        wcbody "$WCC" tok-a 100   # the live login's five-hour window is spent
        wcbody "$WCC" tok-b 10   # a candidate clear on every window
        # The shape a torn read leaves: the statusline rewrites this file every
        # few seconds, so a reader catching it mid-write gets a prefix of it.
        printf '{"rate_limits":{"five_hour":{' > "$WWC2/data/last-status.a@example.com.json"
        printf '{"session_id":"%s","hook_event_name":"StopFailure","error_type":"rate_limit"}' "$UUID" \
            | wc_sess "$WWC2" PATH="$WCC:$PATH" -- --rewake-waiter >/dev/null 2>"$WCERR"; rc=$?
        report 2 "$rc" "wake-channel: a cap death a switch can answer wakes although the cache is unreadable"
        report 1 "$(grep -c . "$WCERR")" "wake-channel: ... on exactly one line"
        report yes "$(grep -q 'login switched (a@example.com → b@example.com)' "$WCERR" && echo yes || echo no)" \
            "wake-channel: ... which is the switch wake and nothing else"
        report no "$(grep -q 'parse error' "$WCERR" && echo yes || echo no)" \
            "wake-channel: ... with jq's complaint about the cache kept off it"
    fi
fi
}

sec_lock_open() {
echo "--- lock-open: an unopenable lock file is not a busy lock ---"

# A backend has to separate "somebody holds this lock" from "this lock file
# cannot be opened". Every caller reads the busy codes — 1 from flock(1), 75
# from the perl fallback — as "another decision is in flight" and falls through
# with no retry, no audit row and no message; busy clears by itself and an
# unopenable lock file does not, so reported as busy it would disable automatic
# switching for ever and say nothing about it.
#
# The perl fallback is where that bites, and it is the backend macOS takes: it
# opens the lock file for append, so a read-only or foreign-owned one stops it
# dead, while flock(1) opens O_RDONLY|O_CREAT and takes the lock on both. The
# fixture below is therefore a mode-444 file and the perl path only — 66 is
# flock(1)'s own <sysexits.h> code for a file it cannot open, which is why it is
# the code to answer with, not a condition both backends meet here.
LKO="$TMP/lockopen-unopenable"
: > "$LKO"
chmod 444 "$LKO"
if ! have perl; then
    skip "lock-open [perl]" "no perl"
elif ( : >> "$LKO" ) 2>/dev/null; then
    skip "lock-open [perl]" "a mode-444 file is still openable here (running as root)"
else
    LKOBIN=$(minipath flock)
    if PATH="$LKOBIN" command -v flock >/dev/null 2>&1; then
        skip "lock-open [perl]" "flock is still on the minimal PATH"
    else
        lko_rc=$( PATH="$LKOBIN"; lock_run "$LKO" ls >/dev/null 2>&1; echo $? )
        report 66 "$lko_rc" "lock-open [perl]: a lock file that cannot be opened reports 66"
        report no "$( { [ "$lko_rc" = 1 ] || [ "$lko_rc" = 75 ]; } && echo yes || echo no)" \
            "lock-open [perl]: ... which is outside the busy set a caller falls through on"

        # The other half of the same contract: a lock somebody holds still reports
        # busy, so the two conditions are separated rather than one renamed.
        LKOH="$TMP/lockopen-held"
        rm -f "$LKOH" "$TMP/lockopen.ran" "$TMP/lockopen.release"
        ( PATH="$LKOBIN"; lock_run "$LKOH" sh -c "$HOLD_SH" _ "$TMP/lockopen.ran" "$TMP/lockopen.release" ) &
        lkopid=$!
        wait_exists "$TMP/lockopen.ran"
        lkoh_rc=$( PATH="$LKOBIN"; lock_run "$LKOH" ls >/dev/null 2>&1; echo $? )
        : > "$TMP/lockopen.release"
        wait "$lkopid"
        rm -f "$TMP/lockopen.ran" "$TMP/lockopen.release"
        report 75 "$lkoh_rc" "lock-open [perl]: a lock another process holds still reports busy"

        # What the decision verb does with it. Not an exit code left for a caller
        # to branch on: nothing did, which is how the condition stayed invisible.
        WLKO=$(world); mkdir -p "$WLKO/vault"
        mklogin "$WLKO" a@example.com
        printf '{"claudeAiOauth":{"accessToken":"tok-a","expiresAt":9999999999000}}\n' \
            > "$WLKO/cfg/.credentials.json"
        for lkl in a@example.com b@example.com; do
            printf '{"email":"%s","login":"%s","oauthAccount":{"emailAddress":"%s"},"claudeAiOauth":{"accessToken":"tok-%s","expiresAt":9999999999000}}\n' \
                "$lkl" "$lkl" "$lkl" "${lkl%%@*}" > "$WLKO/vault/$lkl.json"
        done
        : > "$WLKO/data/switch.lock"
        chmod 444 "$WLKO/data/switch.lock"
        out=$(sess "$WLKO" PATH="$LKOBIN" SESSION_ACCOUNTS_DIR="$WLKO/vault" \
                -- account auto --trigger cap --sid sid-lko 2>&1); rc=$?
        report 3 "$rc" "lock-open [perl]: a decision whose lock file cannot be opened holds"
        report 'hold lock-unopenable' \
            "$(printf '%s\n' "$out" | awk -F= '$1=="ev"{e=$2} $1=="reason"{r=$2} END{print e, r}')" \
            "lock-open [perl]: ... saying which of the two lock conditions it met, since this one does not clear on its own"
        report absent "$([ -e "$WLKO/data/switch-log.tsv" ] && echo present || echo absent)" \
            "lock-open [perl]: ... and writes no row, no decision having been taken"
        out=$(sess "$WLKO" PATH="$LKOBIN" SESSION_ACCOUNTS_DIR="$WLKO/vault" \
                -- account auto --trigger manual --exclude a@example.com 2>&1); rc=$?
        report '3 hold lock-unopenable a@example.com' \
            "$rc $(printf '%s\n' "$out" | awk -F= '$1=="ev"{e=$2} $1=="reason"{r=$2} $1=="live"{l=$2} END{print e, r, l}')" \
            "lock-open [perl]: ... also when the live login is excluded, which names it as still live"
        chmod 644 "$WLKO/data/switch.lock"
    fi
fi
rm -f "$LKO"
}

sec_mis_filed() {
echo "--- mis-filed: a vault entry holding the live credential is not a switch target ---"

# The statusline's unlocked autosave can land inside the swap's two-file window
# and file the incoming credential under the outgoing login's name. The
# screening excludes the live login BY NAME and acct_swap's post-condition
# compares what it installed against the ENTRY's credential, so such an entry
# passes both: nothing is installed, the readback confirms success, and the box
# announces a switch and wakes a capped session onto a login it never left. The
# session then retries into the same cap.
if ! have jq || ! have perl; then
    skip "mis-filed: an entry holding the live credential" "needs jq and perl"
else
    MNOW=$(date +%s); MFUT=$(( MNOW + 36000 )); MEXP=$(( MNOW + 3600 ))
    mvent() {  # WORLD LOGIN TOKEN — a vault entry under LOGIN's name carrying TOKEN
        printf '{"email":"%s","login":"%s","oauthAccount":{"emailAddress":"%s"},"claudeAiOauth":{"accessToken":"%s","expiresAt":%s000}}\n' \
            "$2" "$2" "$2" "$3" "$MEXP" > "$1/vault/$2.json"
    }
    # The box live on b@ and capped, with a@ vaulted and clean. Both logins are
    # read from their frozen caches: the endpoint answers nothing here, the state
    # `doctor` reports as a supported pending rather than a fault, and the one in
    # which a mis-filed entry ranks on the figures of the login it is named for.
    mworld() {
        local w; w=$(world); mkdir -p "$w/vault"
        mklogin "$w" b@example.com
        # The live file carries a refresh token the vault entries do not, so the
        # screening cannot rest on the two claudeAiOauth objects being equal
        # byte for byte: what decides whether a switch moves the box to another
        # account is the ACCESS token, and an entry holding the live one moves
        # nothing whatever else it carries.
        printf '{"claudeAiOauth":{"accessToken":"tok-b","refreshToken":"rt-b","expiresAt":%s000},"mcpOAuth":{"granola":"keep-me"}}\n' \
            "$MEXP" > "$w/cfg/.credentials.json"
        mvent "$w" b@example.com tok-b
        mkcache "$w" b@example.com 100 100 "$MFUT" "$MFUT"
        mkcache "$w" a@example.com 3 3 "$MFUT" "$MFUT"
        printf '{"fable":{"used_percentage":3,"resets_at":%s}}\n' "$MFUT" > "$w/data/fable.a@example.com.json"
        printf '%s\n' "$w"
    }
    # One decision, stderr folded in. Its output is read with `dkv`, from the
    # `decide` cases above; the world is this block's own, because what the
    # mis-filing needs is frozen figures rather than a probed table.
    mauto() {  # WORLD STUB SID
        sess "$1" PATH="$2:$PATH" SESSION_ACCOUNTS_DIR="$1/vault" SESSION_NOW="$MNOW" \
            SESSION_SWITCH_NOTIFY="$MNOTIFY" -- account auto --trigger cap --sid "$3" 2>&1
    }
    # The seam fires in the background, so poll for it. Counted with awk rather
    # than `grep -c .`, which exits 1 on an empty file: a `|| echo 0` beside it
    # then prints two zeroes, the comparison is not an integer, and the loop
    # falls through having waited for nothing — which is how an assertion that
    # nothing was announced passes without ever giving it time to arrive.
    mwait() {  # FILE LINES
        local n=0
        while [ "$(awk 'END { print NR + 0 }' "$1" 2>/dev/null || echo 0)" -lt "$2" ] && [ "$n" -lt 25 ]; do
            sleep 0.2 2>/dev/null || sleep 1
            n=$(( n + 1 ))
        done
    }

    MNOTE="$TMP/misfiled-notified"
    MNOTIFY="$TMP/misfiled-notify.sh"
    printf '#!/bin/sh\nprintf "%%s\\n" "$1" >> "%s"\n' "$MNOTE" > "$MNOTIFY"; chmod 755 "$MNOTIFY"

    MW1=$(mworld); MC1=$(curlstub); MLOG1="$MW1/data/switch-log.tsv"
    mvent "$MW1" a@example.com tok-b        # a@'s name over the credential already live
    printf '000' > "$MC1/status.tok-b"
    : > "$MNOTE"
    out=$(mauto "$MW1" "$MC1" sid-m1); rc=$?
    report 3 "$rc" "mis-filed: an entry carrying the live credential is held on, never switched to"
    report 'hold no-candidate' "$(dkv ev "$out") $(dkv reason "$out")" \
        "mis-filed: ... there being nothing left to rank once it is screened out"
    report tok-b "$(jq -r '.claudeAiOauth.accessToken' "$MW1/cfg/.credentials.json")" \
        "mis-filed: ... with the live credential where it was"
    report b@example.com "$(jq -r '.oauthAccount.emailAddress' "$MW1/cfg/.claude.json")" \
        "mis-filed: ... and the identity still naming the login actually serving requests"
    report 0 "$(awk -F'\t' '$2 == "switch"' "$MLOG1" | grep -c . || true)" \
        "mis-filed: ... no switch row, which is what a waiter with no output of its own reads back"
    mwait "$MNOTE" 1
    report 0 "$(grep -c . "$MNOTE" 2>/dev/null || true)" \
        "mis-filed: ... and nothing announced, the announcement being what wakes a capped session"

    # The same world with a@'s own credential in its entry: the screen rejects a
    # duplicate of the live credential and nothing else.
    MW2=$(mworld); MC2=$(curlstub)
    mvent "$MW2" a@example.com tok-a
    printf '000' > "$MC2/status.tok-b"; printf '000' > "$MC2/status.tok-a"
    : > "$MNOTE"
    out=$(mauto "$MW2" "$MC2" sid-m2); rc=$?
    report 0 "$rc" "mis-filed: an entry carrying its own login's credential is still a candidate"
    report 'switch a@example.com' "$(dkv ev "$out") $(dkv to "$out")" \
        "mis-filed: ... and the box moves to it"
    report tok-a "$(jq -r '.claudeAiOauth.accessToken' "$MW2/cfg/.credentials.json")" \
        "mis-filed: ... having installed the credential that was not there before"
    mwait "$MNOTE" 1
    report 1 "$(grep -c . "$MNOTE" 2>/dev/null || true)" \
        "mis-filed: ... and says so, which is the wake a real switch owes a capped session"

    # The screening is silent by construction, and what it screens out is a box
    # that cannot move: every decision after it holds on no candidate while the
    # entry stands. `doctor` is where that has to become visible.
    mdoc() { sess "$1" SESSION_ACCOUNTS_DIR="$1/vault" -- doctor 2>&1; }
    out=$(mdoc "$MW1")
    report yes "$(printf '%s\n' "$out" | grepq 'FAIL *vault .*holds the access token that is installed' && echo yes || echo no)" \
        "mis-filed: doctor names an entry holding the installed access token under another login's name"
    report yes "$(printf '%s\n' "$out" | grepq 'a@example.com.json' && echo yes || echo no)" \
        "mis-filed: ... naming the entry, the remedy being per file"
    report yes "$(printf '%s\n' "$out" | grepq 'session account use' && echo yes || echo no)" \
        "mis-filed: ... and the verb that makes the two files agree again"
    # MW2 switched to a@ with a@'s own credential, so a@'s entry now holds the
    # live token under the live name — which is what the autosave keeps it doing.
    report no "$(mdoc "$MW2" | grepq 'holds the access token that is installed' && echo yes || echo no)" \
        "mis-filed: ... and says nothing of the live login's own entry, which is meant to hold it"

    # A second vault entry for the live account in the live organisation, under
    # another name and with an older token of its own, is the same rate-limit
    # pool: switching to it leaves the box on the same capped seat, with a
    # credential whose refresh token the live copy's renewal has already spent.
    msorg() {  # FILE EMAIL ORG — replace FILE's oauthAccount with just EMAIL and ORG
        jq --arg e "$2" --arg o "$3" '.oauthAccount = {emailAddress: $e, organizationUuid: $o}' "$1" > "$1.tmp" && mv "$1.tmp" "$1"
    }
    MW3=$(mworld); MC3=$(curlstub)
    msorg "$MW3/cfg/.claude.json" b@example.com org-1
    mvent "$MW3" a@example.com tok-old
    msorg "$MW3/vault/a@example.com.json" b@example.com org-1
    printf '000' > "$MC3/status.tok-b"; printf '000' > "$MC3/status.tok-old"
    : > "$MNOTE"
    out=$(mauto "$MW3" "$MC3" sid-m3); rc=$?
    report 'hold no-candidate' "$(dkv ev "$out") $(dkv reason "$out")" \
        "same seat: an entry for the live account in the live organisation is not a switch target"
    report tok-b "$(jq -r '.claudeAiOauth.accessToken' "$MW3/cfg/.credentials.json")" \
        "same seat: ... with the live credential where it was"
    # The same account in another organisation is another seat, with its own limits.
    MW4=$(mworld); MC4=$(curlstub)
    msorg "$MW4/cfg/.claude.json" b@example.com org-1
    mvent "$MW4" a@example.com tok-old
    msorg "$MW4/vault/a@example.com.json" b@example.com org-2
    printf '000' > "$MC4/status.tok-b"; printf '000' > "$MC4/status.tok-old"
    out=$(mauto "$MW4" "$MC4" sid-m4); rc=$?
    report 'switch a@example.com' "$(dkv ev "$out") $(dkv to "$out")" \
        "same seat: ... while the same account in another organisation still is"
fi
}

sec_cooldown_refuse() {
echo "--- cooldown-refuse: a blank-credential refusal is not a decision to wait behind ---"

# The cooldown is measured against the newest row THIS VERB wrote. A refusal is
# another producer's: the statusline writes one per login per cooldown while the
# live access token is blank, and the outage that produces a run of them is
# exactly when an authentication death most needs a decision. Counting one would
# park the box on a login that cannot authenticate for as long as the refusals
# kept coming. The fixture is the decision verb's, built with the `decide` cases
# above and guarded the same way.
if ! have jq || ! have perl; then
    skip "cooldown-refuse: a refusal does not hold a decision" "needs jq and perl"
else
    DCLOCK=$DNOW; DNOTIFY=""
    WCR=$(dworld); CCR=$(curlstub); DLOGCR="$WCR/data/switch-log.tsv"
    dlive "$WCR" a@example.com tok-a
    dvent "$WCR" a@example.com tok-a; dvent "$WCR" b@example.com tok-b
    dbody "$CCR" tok-a 100 10 10; dbody "$CCR" tok-b 10 10 10
    printf '%s\trefuse\ta@example.com\t-\tmanual\tblank-credential\t-\tnotify=off\n' \
        $(( DNOW - 100 )) > "$DLOGCR"
    out=$(dauto "$WCR" "$CCR" --trigger auth --sid sid-cr); rc=$?
    report 0 "$rc" "cooldown-refuse: an authentication death 100s after a refusal still decides"
    report 'switch b@example.com' "$(dkv ev "$out") $(dkv to "$out")" \
        "cooldown-refuse: ... the refusal being another producer's row, not a decision to wait behind"
    report tok-b "$(jq -r '.claudeAiOauth.accessToken' "$WCR/cfg/.credentials.json")" \
        "cooldown-refuse: ... so the box reaches the login that can serve it"
fi
}

sec_blank_live() {
echo "--- blank-live: an empty live access token serves nothing, whatever the cache says ---"

# The 2026-09-29 outage: Claude Code could not renew the live login and left an
# empty access token, while that login's statusline cache still read clean. A
# blank token is never sent, so the probe says `lapsed`, and read like the
# network-down case the live login stayed tier 2 and nothing could climb above
# it — the box sat on a login that could not authenticate all night.
if ! have jq || ! have perl; then
    skip "blank-live: a blank live token is dead" "needs jq and perl"
else
    DCLOCK=$DNOW; DNOTIFY=""
    WBL=$(dworld); CBL=$(curlstub); DLOGBL="$WBL/data/switch-log.tsv"
    dlive "$WBL" a@example.com tok-a
    printf '{"claudeAiOauth":{"accessToken":"","refreshToken":"","expiresAt":0},"mcpOAuth":{}}\n' \
        > "$WBL/cfg/.credentials.json"
    dvent "$WBL" a@example.com tok-a; dvent "$WBL" b@example.com tok-b
    mkcache "$WBL" a@example.com 3 40 "$DE1" "$DE1"
    printf '{"fable":{"used_percentage":20,"resets_at":%s}}\n' "$DE1" > "$WBL/data/fable.a@example.com.json"
    dbody "$CBL" tok-b 10 10 10
    out=$(dauto "$WBL" "$CBL" --trigger auth --sid sid-bl); rc=$?
    report 0 "$rc" "blank-live: a decision on a blank live token switches"
    report 'switch b@example.com' "$(dkv ev "$out") $(dkv to "$out")" \
        "blank-live: ... to the login that can serve, although the dead one's cache reads clean"
    # The swap's save of the outgoing (blank) login writes its refusal row first,
    # so the decision is row 2.
    report 'refuse switch' "$(awk -F'\t' '{ printf "%s%s", sep, $2; sep = " " }' "$DLOGBL")" \
        "blank-live: ... the swap's refusal to vault the blank row first, then the decision"
    report blank "$(ddet http "$DLOGBL" 2)" \
        "blank-live: ... and the decision row says the live token was blank"
    report 'credential blank' "$(sed -n 's/^reason=//p' "$WBL/cfg/.session-login-switch")" \
        "blank-live: ... and the switch marker gives the blank token as the reason"
fi
}

sec_ended_entry() {
echo "--- ended-entry: a vault entry whose sign-in has ended is never a candidate ---"

# Claude Code renews an expired access token with the refresh token, but the
# refresh token carries a fixed end (`refreshTokenExpiresAt`) that renewal does
# not move. Once both are past, installing the entry only reproduces the blank
# credential; the login needs a fresh /login.
if ! have jq || ! have perl; then
    skip "ended-entry: an ended sign-in is screened out" "needs jq and perl"
else
    DCLOCK=$DNOW; DNOTIFY=""
    eworld() {  # REFRESH_END_EPOCH -> a world with one candidate whose access token has expired and whose refresh end is REFRESH_END_EPOCH
        local w; w=$(dworld)
        dlive "$w" a@example.com tok-a
        dvent "$w" a@example.com tok-a
        printf '{"email":"b@example.com","login":"b@example.com","oauthAccount":{"emailAddress":"b@example.com"},"claudeAiOauth":{"accessToken":"tok-b","expiresAt":%s000,"refreshTokenExpiresAt":%s000}}\n' \
            $(( DNOW - 3600 )) "$1" > "$w/vault/b@example.com.json"
        mkcache "$w" b@example.com 1 1 "$DE1" "$DE1"
        printf '{"fable":{"used_percentage":1,"resets_at":%s}}\n' "$DE1" > "$w/data/fable.b@example.com.json"
        printf '%s\n' "$w"
    }
    edead() {  # STUB — the live token rejected
        printf '401' > "$1/status.tok-a"
        printf '%s\n' '{"type":"error","error":{"type":"authentication_error"}}' > "$1/body.tok-a"
    }
    WEE=$(eworld $(( DNOW - 60 ))); CEE=$(curlstub); edead "$CEE"
    out=$(dauto "$WEE" "$CEE" --trigger auth); rc=$?
    report 'hold no-candidate' "$(dkv ev "$out") $(dkv reason "$out")" \
        "ended-entry: an entry past both its access and refresh expiry is not switched to"
    report tok-a "$(jq -r '.claudeAiOauth.accessToken' "$WEE/cfg/.credentials.json")" \
        "ended-entry: ... and nothing is installed"

    # The control: an expired access token alone is what Claude Code renews.
    WEO=$(eworld $(( DNOW + 86400 ))); CEO=$(curlstub); edead "$CEO"
    out=$(dauto "$WEO" "$CEO" --trigger auth)
    report 'switch b@example.com' "$(dkv ev "$out") $(dkv to "$out")" \
        "ended-entry: an entry whose access token expired but whose refresh token has not is still a candidate"
fi
}

sec_next_eligible() {
echo "--- next-eligible: a candidate's Fable reset promotes it only above a Fable-only live login ---"

# Rows are `login TAB blocks TAB 5h_reset TAB week_reset TAB fable_reset TAB
# state`, as the decision builds them. A tier-0 live login — a general window
# spent — is beaten by any tier-1 candidate, so a candidate blocked on its
# five-hour window and on Fable climbs the moment the five-hour one clears:
# naming its Fable reset as well would send a waiter to sleep past the time
# something changed. Only a live login blocked on nothing but Fable makes the
# candidate clear all three.
report 1000 "$(printf 'x\t5h,fable\t1000\t0\t5000\tgood\n' | _acct_next_eligible 0)" \
    "next-eligible: a tier-0 live login is climbed as soon as the candidate's five-hour window clears"
report 5000 "$(printf 'x\t5h,fable\t1000\t0\t5000\tgood\n' | _acct_next_eligible 1)" \
    "next-eligible: ... while over a Fable-only live login the candidate's Fable window has to clear too"
report - "$(printf 'x\t5h,fable\t1000\t0\t5000\tgood\n' | _acct_next_eligible 2)" \
    "next-eligible: ... and nothing stands above tier 2, so no reset promotes anything"
}


sec_case27() {
echo "--- case 27: --compact-gate holds an auto compaction for an attended session ---"

# PreCompact fires before every API request once the context passes the
# auto-compact threshold, so the gate is asked again each time. An attended
# session is always held, and a request Claude Code then refuses as too long
# fails its turn, which is the outcome asked for: /compact and the rewind menu
# still work from there. Attendance is input within the bridge
# (SESSION_ATTEND_GRACE), not the tail: the fixtures set the tail to 10 s and
# the bridge to 300 s.
if ! have jq; then
    skip "case 27: compact gate" "no jq"
else
    W27=$(world)
    FT27=$(mktemp -d "$TMP/ft27.XXXXXX")
    cat > "$FT27/tmux" <<FAKETMUX27
#!/bin/sh
printf '%s\n' "\$*" >> "$FT27/log"
case "\${1:-}" in
  list-clients) [ -s "$FT27/clients" ] && cat "$FT27/clients" ;;
esac
exit 0
FAKETMUX27
    chmod +x "$FT27/tmux"
    NOW27=$(date +%s)
    TR27="$W27/transcript.jsonl"
    # The PreCompact payload as captured from Claude Code 2.1.301.
    PAYLOAD27=$(printf '{"session_id":"%s","transcript_path":"%s","cwd":"/w","prompt_id":"p1","hook_event_name":"PreCompact","trigger":"auto","custom_instructions":null}' "$UUID" "$TR27")
    # A subagent's, as captured from Claude Code 2.1.335: the parent's session id
    # and transcript, and the subagent's own agent_id and agent_type.
    PAYLOADSUB27=$(printf '{"session_id":"%s","transcript_path":"%s","cwd":"/w","prompt_id":"p1","agent_id":"aea1bc459afca0fd2","agent_type":"general-purpose","hook_event_name":"PreCompact","trigger":"auto","custom_instructions":null}' "$UUID" "$TR27")

    # A transcript whose last request carried TOTAL tokens of context, then a
    # tool result whose message is TAIL bytes that no request has measured yet.
    # The row shapes are the captured ones, trimmed: a real assistant row with
    # its usage, and a tool result stored twice, in the message and again in
    # toolUseResult, where the request carries only the message.
    mk27() {  # TOTAL [TAIL_BYTES]
        local total=$1 tail=${2:-0}
        printf '{"type":"user","isSidechain":false,"message":{"role":"user","content":"go"}}\n' > "$TR27"
        jq -cn --argjson t "$total" '{type:"assistant",isSidechain:false,
            message:{model:"claude-opus-5-5",role:"assistant",content:[{type:"text",text:"ok"}],
              usage:{input_tokens:10,cache_creation_input_tokens:1000,cache_read_input_tokens:($t-1510),output_tokens:500}}}' >> "$TR27"
        if [ "$tail" -gt 0 ]; then
            jq -cn --argjson n "$tail" '
                def row($c): {type:"user",isSidechain:false,
                    message:{role:"user",content:[{type:"tool_result",tool_use_id:"t1",content:$c}]},
                    toolUseResult:{stdout:$c}};
                (row("").message | tojson | utf8bytelength) as $o
                | row("x" * ($n - $o))' >> "$TR27"
        fi
    }
    # The same, but the tool result is IMAGES screenshots of DATA base64 bytes
    # each, and TEXT bytes of text, stored as Claude Code stores a screenshot: a
    # content list in the message and the same list again in toolUseResult.
    img27() {  # TOTAL IMAGES DATA [TEXT]
        local total=$1 n=$2 data=$3 text=${4:-0}
        mk27 "$total"
        jq -cn --argjson n "$n" --argjson d "$data" --argjson t "$text" '
            ([range($n) | {type:"image",source:{type:"base64",media_type:"image/jpeg",data:("A" * $d)}}]
             + (if $t > 0 then [{type:"text",text:("x" * $t)}] else [] end)) as $c
            | {type:"user",isSidechain:false,
               message:{role:"user",content:[{type:"tool_result",tool_use_id:"t1",content:$c}]},
               toolUseResult:$c}' >> "$TR27"
    }
    # ctx27 TOKENS WINDOW CEILING: what the status line publishes
    ctx27() { printf '%s %s %s\n' "$1" "$2" "$3" > "$W27/data/sessions/$UUID.ctx"; }
    # clients27 PANE SECONDS_AGO [CLIENT]: the one tmux client and its last input
    clients27() { printf '%s\t%s\t%s\n' "$1" "$(( NOW27 - $2 ))" "${3:-pts/9}" > "$FT27/clients"; }
    reset27() {
        : > "$W27/data/turn-log.tsv"; : > "$FT27/log"; rm -f "$W27/data/sessions/$UUID.hold"
        rm -rf "$W27/cfg/.session-compact-off"; rm -f "$W27/cfg/session.conf"
        ctx27 970000 1000000 967000; mk27 970000; clients27 %14 3
    }
    gate27() {  # [VAR=VAL ...] — payload on stdin via $PAYLOAD27
        printf '%s' "$PAYLOAD27" | sess "$W27" PATH="$FT27:$PATH" TMUX_PANE=%14 SESSION_NOW="$NOW27" \
            SESSION_ATTEND_TAIL=10 SESSION_ATTEND_GRACE=300 "$@" -- --compact-gate 2>/dev/null
    }
    gatesub27() { PAYLOAD27=$PAYLOADSUB27 gate27 "$@"; }   # the same, from a subagent
    row27() { awk -F'\t' 'END{print $3 "\t" $5 "\t" $4}' "$W27/data/turn-log.tsv"; }

    # The hold.
    reset27
    out=$(gate27); rc=$?
    report 0 "$rc" "case 27 [hold]: exits 0"
    report block "$(printf '%s' "$out" | jq -r '.decision')" "case 27 [hold]: an attended auto compaction is blocked"
    report yes "$(case "$(printf '%s' "$out" | jq -r '.reason')" in *held*) echo yes ;; *) echo no ;; esac)" \
        "case 27 [hold]: ... with a reason, which only the debug log shows"
    report "h	hold	p1" "$(row27)" "case 27 [hold]: one turn-log row per decision, with the prompt id"
    report 6 "$(awk -F'\t' 'END{print NF}' "$W27/data/turn-log.tsv")" "case 27 [hold]: ... of six columns"
    report present "$([ -e "$W27/data/sessions/$UUID.hold" ] && echo present || echo absent)" \
        "case 27 [hold]: the status line's hold marker is written"
    report no "$(grep -q 'display-message' "$FT27/log" && echo yes || echo no)" \
        "case 27 [hold]: no tmux message is sent (the status line's marker is the signal)"
    reset27; mk27 990000 74000; ctx27 990000 1000000 967000
    report block "$(gate27 | jq -r '.decision')" "case 27 [hold]: ... however far past the ceiling the context is: there is no room to let go at"
    reset27; rm -f "$W27/data/sessions/$UUID.ctx" "$TR27"
    report block "$(gate27 | jq -r '.decision')" "case 27 [hold]: ... and the context figures are not needed to hold"

    # Not auto, or nobody there: the compaction proceeds as it would.
    reset27
    out=$(printf '%s' "$PAYLOAD27" | sed 's/"auto"/"manual"/' \
          | sess "$W27" PATH="$FT27:$PATH" TMUX_PANE=%14 SESSION_NOW="$NOW27" SESSION_ATTEND_GRACE=300 -- --compact-gate 2>/dev/null)
    report "" "$out" "case 27 [manual]: a manual compaction (the rewind menu's included) is never blocked"
    report "h	allow-manual	p1" "$(row27)" "case 27 [manual]: ... and the row says so"
    report absent "$([ -e "$W27/data/sessions/$UUID.hold" ] && echo present || echo absent)" "case 27 [manual]: ... leaving no marker"

    reset27; clients27 %14 300
    report block "$(gate27 | jq -r '.decision')" "case 27 [attended]: input exactly SESSION_ATTEND_GRACE seconds ago still counts"
    reset27; clients27 %14 100
    report block "$(gate27 | jq -r '.decision')" "case 27 [attended]: ... and so does input long past SESSION_ATTEND_TAIL"
    reset27; clients27 %14 301
    out=$(gate27)
    report "" "$out" "case 27 [unattended]: input one second past the bridge is not attended"
    report "h	allow-unattended	p1" "$(row27)" "case 27 [unattended]: ... and the row says so"
    reset27; clients27 %15 1
    report "" "$(gate27)" "case 27 [unattended]: a client typing in another pane is not attention on this one"
    reset27
    report "" "$(gate27 TMUX_PANE=)" "case 27 [unattended]: outside tmux nobody is attending"
    reset27
    report "" "$(printf '%s' "$PAYLOAD27" | sess "$W27" PATH="$(minipath tmux)" TMUX_PANE=%14 SESSION_NOW="$NOW27" -- --compact-gate 2>/dev/null)" \
        "case 27 [unattended]: a host without tmux has no one to hold for"
    report "h	allow-unattended	p1" "$(row27)" "case 27 [unattended]: ... and the row says so"

    # Claude Code 2.1.301 sent a subagent's compaction with the parent's session
    # id and no agent field, so an open subagent makes any compaction of an
    # attended session ambiguous. It is the subagent's only when the main
    # conversation is not at its own ceiling.
    open27() { printf '%s\t%s\ta\t-\tExplore\tag1\n' "$(( NOW27 - ${1:-60} ))" "${2:-$UUID}" >> "$W27/data/turn-log.tsv"; }
    reset27; open27; mk27 600000; ctx27 600000 1000000 967000
    out=$(gate27)
    report "" "$out" "case 27 [subagent]: a subagent is running and the main conversation is far from its ceiling: the compaction is the subagent's"
    report "a	Explore	ag1" "$(awk -F'\t' 'NR==1{print $3 "\t" $5 "\t" $6}' "$W27/data/turn-log.tsv")" "case 27 [subagent]: (the fixture row is the open subagent)"
    report "h	allow-subagent	p1" "$(row27)" "case 27 [subagent]: ... and the row says so"
    reset27; open27; mk27 964000; ctx27 964000 1000000 967000
    report block "$(gate27 | jq -r '.decision')" "case 27 [subagent]: ... but with the main conversation within 3,000 of its ceiling it is the main one that compacts, and it is held"
    reset27; open27; mk27 963999; ctx27 963999 1000000 967000
    report "h	allow-subagent	p1" "$(gate27 >/dev/null; row27)" "case 27 [subagent]: ... the boundary being 3,000 short of the ceiling"
    reset27; open27; mk27 600000 74000; ctx27 600000 1000000 967000
    report "h	allow-subagent	p1" "$(gate27 >/dev/null; row27)" "case 27 [subagent]: a tool result since the last request counts at three bytes a token (24k: still far)"
    reset27; open27; mk27 950000 74000; ctx27 950000 1000000 967000
    report block "$(gate27 | jq -r '.decision')" "case 27 [subagent]: ... and near the ceiling it tips the main conversation over"
    reset27; open27; rm -f "$W27/data/sessions/$UUID.ctx"
    out=$(gate27)
    report "" "$out" "case 27 [subagent]: with a subagent running and no ceiling published, the two cannot be distinguished: let through"
    report "h	allow-unknown	p1" "$(row27)" "case 27 [subagent]: ... and the row says so"
    reset27; open27; ctx27 600000 1000000 -
    report "h	allow-unknown	p1" "$(gate27 >/dev/null; row27)" "case 27 [subagent]: a ceiling of - (automatic compaction off or unreadable) cannot discriminate either"
    reset27; open27; rm -f "$TR27"
    report "h	allow-unknown	p1" "$(gate27 >/dev/null; row27)" "case 27 [subagent]: nor can a missing transcript"
    reset27; open27 7260
    report block "$(gate27 | jq -r '.decision')" "case 27 [subagent]: a start with no stop over two hours ago is a dead subagent, not a running one"
    reset27; open27 60 "$UUID2"
    report block "$(gate27 | jq -r '.decision')" "case 27 [subagent]: another session's subagent says nothing about this one"
    reset27; open27
    printf '%s\t%s\tz\t-\tExplore\tag1\n' "$(( NOW27 - 30 ))" "$UUID" >> "$W27/data/turn-log.tsv"
    report block "$(gate27 | jq -r '.decision')" "case 27 [subagent]: a finished subagent no longer excuses the hold"

    # Since 2.1.335 a subagent's payload says whose it is, and nothing is guessed.
    reset27
    out=$(gatesub27)
    report "" "$out" "case 27 [agent]: a payload that names an agent is that subagent's compaction: let through, though the main conversation is past its ceiling"
    report "h	allow-subagent	p1" "$(row27)" "case 27 [agent]: ... and the row says so"
    reset27; clients27 %14 301
    report "h	allow-subagent	p1" "$(gatesub27 >/dev/null; row27)" "case 27 [agent]: ... also when nobody is attending"
    reset27
    report "h	allow-subagent	p1" "$(gatesub27 SESSION_COMPACT_HOLD=off >/dev/null; row27)" "case 27 [agent]: ... and under SESSION_COMPACT_HOLD=off"

    # What cannot be read is not a reason to hold.
    for bad in "" "not json" '{"hook_event_name":"PreCompact","trigger":"auto"}'; do
        reset27
        out=$(printf '%s' "$bad" | sess "$W27" PATH="$FT27:$PATH" TMUX_PANE=%14 SESSION_NOW="$NOW27" -- --compact-gate 2>/dev/null); rc=$?
        report "0 []" "$rc [$out]" "case 27 [stdin='$bad']: exits 0 and blocks nothing"
    done

    # The hold ends when the compaction happens, or with the next prompt if no
    # request asks for it again.
    reset27; gate27 >/dev/null
    printf '{"session_id":"%s","prompt_id":"p2"}' "$UUID" | sess "$W27" -- --hook >/dev/null 2>&1
    report absent "$([ -e "$W27/data/sessions/$UUID.hold" ] && echo present || echo absent)" \
        "case 27 [marker]: a new prompt clears a hold marker no request has re-touched"
    report s "$(awk -F'\t' 'END{print $3}' "$W27/data/turn-log.tsv")" "case 27 [marker]: ... and still logs the turn start"
    reset27; gate27 >/dev/null
    printf '{"session_id":"%s","hook_event_name":"PostCompact","trigger":"manual","compact_summary":"s"}' "$UUID" \
        | sess "$W27" -- --compact-mark >/dev/null 2>&1
    report absent "$([ -e "$W27/data/sessions/$UUID.hold" ] && echo present || echo absent)" \
        "case 27 [marker]: a PostCompact clears the hold marker"
    report "c	manual" "$(awk -F'\t' 'END{print $3 "\t" $5}' "$W27/data/turn-log.tsv")" "case 27 [marker]: ... and still logs the compaction"

    # ── one session switched off (`session autocompact off`) ──────────────────
    # The marker holds every automatic compaction of its session below the
    # model's full window, attended or not, and leaves no row: PreCompact fires
    # before every request past the ceiling. A manual one is never touched.
    off27() { mkdir -p "$W27/cfg/.session-compact-off"; : > "$W27/cfg/.session-compact-off/${1:-$UUID}"; }
    rows27() { grep -c . "$W27/data/turn-log.tsv" || true; }
    mid27() { mk27 500000; ctx27 500000 1000000 367000; }   # a context far from the model's window

    reset27; mid27; off27
    out=$(gate27); rc=$?
    report "0 block" "$rc $(printf '%s' "$out" | jq -r '.decision')" "case 27 [off]: an automatic compaction of a switched-off session is blocked"
    report yes "$(case "$(printf '%s' "$out" | jq -r '.reason')" in *'switched off'*'session autocompact on'*) echo yes ;; *) echo no ;; esac)" \
        "case 27 [off]: ... with a reason that says so and how to turn it back on"
    report 0 "$(rows27)" "case 27 [off]: ... and writes no turn-log row, since PreCompact fires before every request past the ceiling"
    report absent "$([ -e "$W27/data/sessions/$UUID.hold" ] && echo present || echo absent)" "case 27 [off]: ... nor the attended hold's marker"
    reset27; mid27; off27; clients27 %14 301
    report block "$(gate27 | jq -r '.decision')" "case 27 [off]: nobody attending makes no difference"
    reset27; mid27; off27
    report block "$(gate27 TMUX_PANE= | jq -r '.decision')" "case 27 [off]: nor does having no tmux pane"
    reset27; mid27; off27
    out=$(printf '%s' "$PAYLOAD27" | sed 's/"auto"/"manual"/' \
          | sess "$W27" PATH="$FT27:$PATH" TMUX_PANE=%14 SESSION_NOW="$NOW27" SESSION_ATTEND_GRACE=300 -- --compact-gate 2>/dev/null)
    report "" "$out" "case 27 [off]: a manual compaction (/compact, the rewind menu) is never blocked"
    report "h	allow-manual	p1" "$(row27)" "case 27 [off]: ... and the row says so"
    reset27; off27 "$UUID2"
    report block "$(gate27 | jq -r '.decision')" "case 27 [off]: another session's marker leaves this attended session to the attended hold"
    report "h	hold	p1" "$(row27)" "case 27 [off]: ... with its row"
    reset27; off27 "$UUID2"; clients27 %14 301
    report "" "$(gate27)" "case 27 [off]: ... and an unattended one to Claude Code"

    # A subagent's own compaction names its agent, so a payload without one is the
    # main conversation's whatever subagents are open and whatever ceiling the
    # status line publishes: 967,000 when no window is set, which the main
    # conversation's compaction never waits for.
    reset27; off27; open27; mk27 400000; ctx27 400000 1000000 967000
    report block "$(gate27 | jq -r '.decision')" "case 27 [off]: a running subagent does not let the main conversation's compaction through"
    report 1 "$(rows27)" "case 27 [off]: ... and the hold has no row of its own (the one there is the open subagent's)"
    reset27; off27; open27; mk27 300000; ctx27 300000 1000000 367000
    report block "$(gate27 | jq -r '.decision')" "case 27 [off]: ... nor when the main conversation is short of its own ceiling"
    reset27; off27; open27; rm -f "$W27/data/sessions/$UUID.ctx"
    report block "$(gate27 | jq -r '.decision')" "case 27 [off]: ... nor when no figures are published"
    reset27; off27; open27; mk27 400000; ctx27 400000 1000000 967000
    out=$(gatesub27)
    report "" "$out" "case 27 [off]: a payload that names an agent is the subagent's compaction, which is let through"
    report "h	allow-subagent	p1" "$(row27)" "case 27 [off]: ... and the row says so"
    reset27; off27; mid27
    report "h	allow-subagent	p1" "$(gatesub27 >/dev/null; row27)" "case 27 [off]: ... with no subagent row open either"

    # The full window: a switched-off session is still compacted where Claude
    # Code would compact one whose auto-compact window is the model's whole
    # window, 33,000 short of it, with the same 3,000 of margin the PostToolBatch
    # stop keeps. The transcript is read on every decision: the published figure
    # is the last response's, and a tool result since then, or a request refused
    # as too long, would leave it behind for good.
    blind27() { jq -cn '{type:"user",isSidechain:false,message:{role:"user",content:[{type:"tool_result",tool_use_id:"t1",content:("x" * 1200000)}]}}' > "$TR27"; }
    reset27; off27; mk27 967000; ctx27 967000 1000000 367000
    out=$(gate27)
    report "" "$out" "case 27 [full]: at the window less 33,000 the compaction is let run"
    report "h	allow-full	p1" "$(row27)" "case 27 [full]: ... with one row saying so"
    report absent "$([ -e "$W27/data/sessions/$UUID.hold" ] && echo present || echo absent)" "case 27 [full]: ... and no hold marker"
    reset27; off27; mk27 964000; ctx27 964000 1000000 367000
    report "h	allow-full	p1" "$(gate27 >/dev/null; row27)" "case 27 [full]: ... 3,000 short of that, to compact slightly early rather than late"
    reset27; off27; mk27 963999; ctx27 963999 1000000 367000
    report "block 0" "$(gate27 | jq -r '.decision') $(rows27)" "case 27 [full]: ... and one token further down it is still held, with no row"
    reset27; off27; mk27 940000 72000; ctx27 940000 1000000 367000
    report "h	allow-full	p1" "$(gate27 >/dev/null; row27)" "case 27 [full]: a tool result since the last request counts at three bytes a token: 24,000 of them tip it"
    reset27; off27; mk27 940000 71999; ctx27 940000 1000000 367000
    report "block 0" "$(gate27 | jq -r '.decision') $(rows27)" "case 27 [full]: ... and a byte fewer does not, though its copy in toolUseResult would"
    reset27; off27; mk27 940000 6000; ctx27 940000 1000000 367000
    report block "$(gate27 | jq -r '.decision')" "case 27 [full]: ... a small one does not tip it"
    reset27; off27; mk27 500000; ctx27 500000 1000000 367000
    report "block 0" "$(gate27 | jq -r '.decision') $(rows27)" "case 27 [full]: a context well short of the window stays held, with no row"
    reset27; off27; mk27 990000; ctx27 800000 1000000 367000
    report "h	allow-full	p1" "$(gate27 >/dev/null; row27)" "case 27 [full]: a published figure far behind the transcript does not hold the session"
    reset27; off27; mk27 900000 400000; ctx27 900000 1000000 367000
    report "h	allow-full	p1" "$(gate27 >/dev/null; row27)" "case 27 [full]: ... nor does one large tool result since the last request"
    # A screenshot is a few thousand tokens whatever its size, and its base64 is
    # stored twice in the row.
    reset27; off27; img27 700000 1 420000; ctx27 700000 1000000 367000
    report "block 0" "$(gate27 | jq -r '.decision') $(rows27)" "case 27 [full]: a 420 KB screenshot since the last request does not fill a window at 700,000"
    reset27; off27; img27 800000 1 270000; ctx27 800000 1000000 367000
    report "block 0" "$(gate27 | jq -r '.decision') $(rows27)" "case 27 [full]: ... nor does a 270 KB one at 800,000"
    reset27; off27; img27 959500 1 100; ctx27 959500 1000000 367000
    report "h	allow-full	p1" "$(gate27 >/dev/null; row27)" "case 27 [full]: a screenshot counts 5,000 tokens however small it is"
    reset27; off27; img27 958500 1 100; ctx27 958500 1000000 367000
    report "block 0" "$(gate27 | jq -r '.decision') $(rows27)" "case 27 [full]: ... and no more"
    reset27; off27; img27 949500 3 100; ctx27 949500 1000000 367000
    report "h	allow-full	p1" "$(gate27 >/dev/null; row27)" "case 27 [full]: each screenshot in a result counts"
    reset27; off27; img27 949500 2 100; ctx27 949500 1000000 367000
    report "block 0" "$(gate27 | jq -r '.decision') $(rows27)" "case 27 [full]: ... and one fewer leaves it held"
    reset27; off27; img27 910000 1 200000 150000; ctx27 910000 1000000 367000
    report "h	allow-full	p1" "$(gate27 >/dev/null; row27)" "case 27 [full]: the text beside a screenshot counts as text, which passes the full point"
    reset27; off27; img27 910000 1 200000; ctx27 910000 1000000 367000
    report "block 0" "$(gate27 | jq -r '.decision') $(rows27)" "case 27 [full]: ... and the screenshot alone does not"
    reset27; off27; mk27 200000; ctx27 990000 1000000 367000
    report "block 0" "$(gate27 | jq -r '.decision') $(rows27)" "case 27 [full]: the transcript, not the published figure, says where the context is"
    reset27; off27; mk27 164000; ctx27 164000 200000 150000
    report "h	allow-full	p1" "$(gate27 >/dev/null; row27)" "case 27 [full]: the window is the published one: 164,000 of 200,000 is its 33,000 less the margin"
    reset27; off27; mk27 163999; ctx27 163999 200000 150000
    report "block 0" "$(gate27 | jq -r '.decision') $(rows27)" "case 27 [full]: ... and one token less is held"
    reset27; off27; mk27 967000; ctx27 - 1000000 367000
    report "h	allow-full	p1" "$(gate27 >/dev/null; row27)" "case 27 [full]: a published token count that is not a number leaves the transcript to say"
    reset27; off27; rm -f "$TR27"; ctx27 - 1000000 367000
    report "block 0" "$(gate27 | jq -r '.decision') $(rows27)" "case 27 [full]: ... and with no transcript either the gate cannot tell: held"
    # The last megabyte of a transcript can be one tool result with no request in it.
    reset27; off27; blind27; ctx27 965000 1000000 367000
    report "h	allow-full	p1" "$(gate27 >/dev/null; row27)" "case 27 [full]: a transcript tail with no request falls back to the published figure"
    reset27; off27; blind27; ctx27 960000 1000000 367000
    report "block 0" "$(gate27 | jq -r '.decision') $(rows27)" "case 27 [full]: ... which holds it while that is short of the window"
    reset27; off27; rm -f "$TR27"; ctx27 965000 1000000 367000
    report "h	allow-full	p1" "$(gate27 >/dev/null; row27)" "case 27 [full]: so does a transcript that cannot be read"
    reset27; off27; rm -f "$W27/data/sessions/$UUID.ctx"
    report "block 0" "$(gate27 | jq -r '.decision') $(rows27)" "case 27 [full]: no published figures: held, since the gate does not know the window"
    reset27; off27; ctx27 970000 - 367000
    report "block" "$(gate27 | jq -r '.decision')" "case 27 [full]: ... nor with a window that is not a number"
    reset27; off27; ctx27 970000 0 367000
    report "block" "$(gate27 | jq -r '.decision')" "case 27 [full]: ... or is zero"
    reset27; off27; mk27 967000; ctx27 967000 1000000 -
    report "h	allow-full	p1" "$(gate27 >/dev/null; row27)" "case 27 [full]: the window is the model's, whatever the ceiling says (automatic compaction off in the settings, even)"
    reset27; off27; open27; mk27 967000; ctx27 967000 1000000 367000
    report "h	allow-full	p1" "$(gate27 >/dev/null; row27)" "case 27 [full]: a running subagent changes nothing once the main conversation is that full"

    # SESSION_COMPACT_HOLD=off wires the gate for the marker alone.
    reset27
    out=$(gate27 SESSION_COMPACT_HOLD=off)
    report "" "$out" "case 27 [conf]: SESSION_COMPACT_HOLD=off lets an attended session's automatic compaction run"
    report "h	allow-hold-off	p1" "$(row27)" "case 27 [conf]: ... logged like the other allow verdicts"
    report absent "$([ -e "$W27/data/sessions/$UUID.hold" ] && echo present || echo absent)" "case 27 [conf]: ... with no hold marker"
    reset27; clients27 %14 301
    report "h	allow-hold-off	p1" "$(gate27 SESSION_COMPACT_HOLD=off >/dev/null; row27)" "case 27 [conf]: ... and an unattended one's, under the same verdict"
    reset27; mid27; off27
    out=$(gate27 SESSION_COMPACT_HOLD=off)
    report "block 0" "$(printf '%s' "$out" | jq -r '.decision') $(rows27)" "case 27 [conf]: the marker still holds under SESSION_COMPACT_HOLD=off"
    reset27; off27; mk27 967000; ctx27 967000 1000000 367000
    report "h	allow-full	p1" "$(gate27 SESSION_COMPACT_HOLD=off >/dev/null; row27)" "case 27 [conf]: ... and still lets the full window through"
    reset27
    report block "$(gate27 SESSION_COMPACT_HOLD=attended | jq -r '.decision')" "case 27 [conf]: SESSION_COMPACT_HOLD=attended is the attended hold"
    reset27
    report block "$(gate27 SESSION_COMPACT_HOLD=sometimes | jq -r '.decision')" "case 27 [conf]: ... and so is any other value"
    reset27
    printf 'SESSION_COMPACT_HOLD="${SESSION_COMPACT_HOLD:-off}"\n' > "$W27/cfg/session.conf"; chmod 600 "$W27/cfg/session.conf"
    report "" "$(gate27)" "case 27 [conf]: session.conf can set it, which is how a hook sees it"
    report block "$(gate27 SESSION_COMPACT_HOLD=attended | jq -r '.decision')" "case 27 [conf]: ... and the environment beats it"
    rm -f "$W27/cfg/session.conf"
fi
}

sec_case28() {
echo "--- case 28: --post-tool-batch stops an attended turn before it reaches the compaction ceiling ---"

# Claude Code runs PostToolBatch after every batch of tool calls, before the
# next request, and a hook that returns continue:false ends the loop there. A
# turn that keeps going would cross the ceiling and have the whole conversation
# summarised, or be refused as too long with no room left to compact by hand;
# stopping leaves the 33,000 tokens the manual compaction needs. The mode runs
# in every session on the box after every batch, so it decides from the
# status line's published figures and the payload's size before it touches
# the transcript, jq or tmux.
if ! have jq; then
    skip "case 28: post-tool-batch" "no jq"
else
    W28=$(world)
    FT28=$(mktemp -d "$TMP/ft28.XXXXXX")
    # tmux and jq announce themselves in a log, so the cheap path can be shown to
    # never reach for either.
    cat > "$FT28/tmux" <<FAKETMUX28
#!/bin/sh
printf 'tmux %s\n' "\$*" >> "$FT28/calls"
case "\${1:-}" in
  list-clients) [ -s "$FT28/clients" ] && cat "$FT28/clients" ;;
esac
exit 0
FAKETMUX28
    cat > "$FT28/jq" <<FAKEJQ28
#!/bin/sh
printf 'jq %s\n' "\$*" >> "$FT28/calls"
exec $(command -v jq) "\$@"
FAKEJQ28
    chmod +x "$FT28/tmux" "$FT28/jq"
    NOW28=$(date +%s)
    TR28="$W28/transcript.jsonl"
    # The PostToolBatch payload as captured from Claude Code 2.1.301: the common
    # fields, then (for a subagent's batch only) agent_id and agent_type, then
    # hook_event_name and the batch. The tool_response strings are what the model
    # is sent.
    batch28() {  # RESPONSE_CHARS [agent] [INPUT_CHARS] [FILLER_CHAR] — one Read call
        local resp=$1 agent="" input="/x" fill=${4:-x}
        [ "${2:-}" = agent ] && agent='"agent_id":"a9c6f57f1e251e79e","agent_type":"log-reader",'
        [ -n "${3:-}" ] && input=$(head -c "$3" /dev/zero | tr '\0' 'i')
        printf '{"session_id":"%s","transcript_path":"%s","cwd":"/w","prompt_id":"p1","permission_mode":"default",%s"hook_event_name":"PostToolBatch","tool_calls":[{"tool_name":"Read","tool_input":{"file_path":"%s"},"tool_use_id":"toolu_1","tool_response":"' "$UUID" "$TR28" "$agent" "$input"
        perl -CAO -e 'print $ARGV[1] x $ARGV[0]' "$resp" "$fill"
        printf '"}]}'
    }
    ctx28() { printf '%s %s %s\n' "$1" "$2" "$3" > "$W28/data/sessions/$UUID.ctx"; }
    clients28() { printf '%s\t%s\n' "$1" "$(( NOW28 - $2 ))" > "$FT28/clients"; }
    # The transcript at the moment of the hook: the last request's row, and no
    # tool_result yet (the batch's results are appended after the hooks run).
    mk28() {
        printf '{"type":"user","isSidechain":false,"message":{"role":"user","content":"go"}}\n' > "$TR28"
        jq -cn --argjson t "$1" '{type:"assistant",isSidechain:false,
            message:{model:"claude-opus-5-5",role:"assistant",content:[{type:"tool_use",id:"toolu_1",name:"Read",input:{}}],
              usage:{input_tokens:10,cache_creation_input_tokens:1000,cache_read_input_tokens:($t-1510),output_tokens:500}}}' >> "$TR28"
    }
    reset28() {
        : > "$W28/data/turn-log.tsv"; : > "$FT28/calls"; rm -f "$W28/data/sessions/$UUID.hold"
        rm -rf "$W28/cfg/.session-compact-off"; rm -f "$W28/cfg/session.conf"
        ctx28 960000 1000000 967000; mk28 960000; clients28 %14 3
    }
    ptb28() {  # PAYLOAD [VAR=VAL ...]
        local pl=$1; shift
        printf '%s' "$pl" | sess "$W28" PATH="$FT28:$PATH" TMUX_PANE=%14 SESSION_NOW="$NOW28" \
            SESSION_ATTEND_GRACE=300 "$@" -- --post-tool-batch 2>/dev/null
    }
    row28() { awk -F'\t' '{printf "%s%s", (NR>1?";":""), $3 ":" $5}' "$W28/data/turn-log.tsv"; }

    # Far from the ceiling: nothing, and nothing expensive.
    reset28; ctx28 100000 1000000 967000; mk28 100000
    out=$(ptb28 "$(batch28 30000)"); rc=$?
    report "0 []" "$rc [$out]" "case 28 [far]: well short of the ceiling the mode is silent and exits 0"
    report "" "$(cat "$FT28/calls")" "case 28 [far]: ... without a call to jq or tmux"
    report 0 "$(grep -c . "$W28/data/turn-log.tsv" || true)" "case 28 [far]: ... or a turn-log row"
    reset28; rm -f "$W28/data/sessions/$UUID.ctx"
    out=$(ptb28 "$(batch28 30000)"); rc=$?
    report "0 []" "$rc [$out]" "case 28 [far]: no published figures: let the turn go"
    reset28; ctx28 990000 1000000 -
    report "" "$(ptb28 "$(batch28 30000)")" "case 28 [far]: no ceiling (automatic compaction is off, or settings are unreadable): let the turn go"
    reset28; ctx28 990000 1000000 967000
    report "" "$(ptb28 "$(batch28 600 agent)")" "case 28 [subagent]: a subagent's batch is never stopped, however near the main conversation is"
    report "" "$(cat "$FT28/calls")" "case 28 [subagent]: ... and it is told by the payload alone"

    # Near the ceiling the exact figures decide.
    reset28; mk28 960000
    out=$(ptb28 "$(batch28 12000)")
    report "false" "$(printf '%s' "$out" | jq -r '.continue')" "case 28 [stop]: 960,000 and a 4,000-token batch (3,000 short of the 967,000 ceiling): the loop is stopped"
    report "Stopped before auto-compaction (context 96%)." "$(printf '%s' "$out" | jq -r '.stopReason')" "case 28 [stop]: ... with a one-line reason"
    report "h:stop;e:-" "$(row28)" "case 28 [stop]: ... logged as a decision and as the turn's end, which the Stop hook will not do"
    report p1 "$(awk -F'\t' 'END{print $4}' "$W28/data/turn-log.tsv")" "case 28 [stop]: ... the end carrying the prompt id"
    report present "$([ -e "$W28/data/sessions/$UUID.hold" ] && echo present || echo absent)" "case 28 [stop]: ... and the status line's hold marker is written"
    reset28; mk28 959900
    out=$(ptb28 "$(batch28 12000)")
    report "" "$out" "case 28 [near]: 100 tokens further from the ceiling the turn goes on"
    report 0 "$(grep -c . "$W28/data/turn-log.tsv" || true)" "case 28 [near]: ... without a row"
    reset28; mk28 900000
    report "" "$(ptb28 "$(batch28 12000)")" "case 28 [near]: a published figure that runs ahead of the transcript does not stop a turn the transcript says is short"
    reset28; ctx28 100000 1000000 967000; mk28 962900
    report "" "$(ptb28 "$(batch28 12000)")" "case 28 [near]: (control) a low published figure skips the transcript altogether"
    report "" "$(cat "$FT28/calls")" "case 28 [near]: ... and the jq and tmux calls it never made"
    reset28; mk28 900000; ctx28 900000 1000000 967000
    out=$(ptb28 "$(batch28 600000)")
    report "false" "$(printf '%s' "$out" | jq -r '.continue')" "case 28 [stop]: a 200k-token batch from far below the ceiling is caught by the payload's size"
    reset28; mk28 940000; ctx28 940000 1000000 967000
    out=$(ptb28 "$(batch28 90000)")
    report "false" "$(printf '%s' "$out" | jq -r '.continue')" "case 28 [stop]: the response counts three bytes a token (30k: 970,000, where four would say 962,500)"
    # The hook's estimate counts what the model will be sent: the tool_response
    # strings, in bytes. The tool_input is the model's own output, which the last
    # request's usage already includes.
    reset28; mk28 955000; ctx28 955000 1000000 967000
    report "" "$(ptb28 "$(batch28 600 "" 90000)")" "case 28 [near]: a large tool_input (a file being written) is not new context"
    reset28; mk28 960000
    out=$(ptb28 "$(batch28 6000 "" "" é)")
    report "false" "$(printf '%s' "$out" | jq -r '.continue')" "case 28 [stop]: a 6,000-character response of two-byte characters is 12,000 bytes: 4,000 tokens"
    # The published figure lags the transcript by up to a response; the slack
    # past the ceiling is what lets the transcript decide.
    reset28; ctx28 920000 1000000 967000; mk28 960000
    report "false" "$(ptb28 "$(batch28 12000)" | jq -r '.continue')" "case 28 [stop]: a published figure 40,000 behind the transcript still gets the transcript consulted"
    reset28; ctx28 960000 1000000 ""; mk28 960000
    report "" "$(ptb28 "$(batch28 12000)")" "case 28 [far]: a published line with no ceiling lets the turn go"
    # Whether the batch's tool_result rows are in the transcript when the hook
    # runs is a race (they were absent in one capture and present in another),
    # so the hook counts the payload and never the rows after the last request.
    reset28; mk28 955000; ctx28 955000 1000000 967000
    printf '{"type":"user","isSidechain":false,"message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_1","content":"%s"}]}}\n' "$(head -c 60000 /dev/zero | tr '\0' y)" >> "$TR28"
    report "" "$(ptb28 "$(batch28 600)")" "case 28 [near]: a tool_result already in the transcript is not counted again on top of the payload"

    # Attended, or not at all.
    reset28; mk28 960000; clients28 %14 301
    out=$(ptb28 "$(batch28 12000)")
    report "" "$out" "case 28 [unattended]: input past the bridge: the session auto-compacts as it always did"
    report 0 "$(grep -c . "$W28/data/turn-log.tsv" || true)" "case 28 [unattended]: ... and no row is written for it"
    reset28; mk28 960000; clients28 %15 1
    report "" "$(ptb28 "$(batch28 12000)")" "case 28 [unattended]: a client in another pane is not attention here"
    reset28; mk28 960000
    report "" "$(ptb28 "$(batch28 12000)" TMUX_PANE=)" "case 28 [unattended]: outside tmux nobody is attending"
    reset28; mk28 960000; rm -f "$TR28"
    report "" "$(ptb28 "$(batch28 12000)")" "case 28 [unknown]: an unreadable transcript lets the turn go"

    # Claude Code hands a hook its stdin as a socket, not a pipe or a file (seen
    # in its debug log: /dev/stdin cannot be reopened). A reader that needs a
    # path to stdin stops nothing there.
    if have perl; then
        reset28; mk28 960000
        batch28 12000 > "$W28/payload"
        out=$(perl -MSocket -e '
            my $file = shift;
            socketpair(my $a, my $b, AF_UNIX, SOCK_STREAM, PF_UNSPEC) or die;
            my $pid = fork;
            if (!$pid) { close $a; open(STDIN, "<&", $b) or die; exec @ARGV or die }
            close $b; open(my $f, "<", $file) or die; local $/; my $p = <$f>; print $a $p; close $a; waitpid($pid, 0)' \
            "$W28/payload" env -i PATH="$FT28:$PATH" HOME="$FH" CLAUDE_CONFIG_DIR="$W28/cfg" SESSION_DATA_DIR="$W28/data" \
            TMUX_PANE=%14 SESSION_NOW="$NOW28" SESSION_ATTEND_GRACE=300 bash "$BIN" --post-tool-batch 2>/dev/null)
        report false "$(printf '%s' "$out" | jq -r '.continue')" "case 28 [socket]: a payload arriving on a socket is read whole"
    else
        skip "case 28 [socket]: stdin as a socket" "no perl"
    fi

    # Fail open on anything that is not the captured shape.
    for bad in "" "not json" '{"hook_event_name":"PostToolBatch"}' '{"session_id":"x"}'; do
        reset28
        out=$(printf '%s' "$bad" | sess "$W28" PATH="$FT28:$PATH" -- --post-tool-batch 2>/dev/null); rc=$?
        report "0 []" "$rc [$out]" "case 28 [stdin='$bad']: exits 0 and stops nothing"
    done

    # SESSION_COMPACT_HOLD=off leaves the attended hold unwired: nothing to do.
    reset28; mk28 960000
    out=$(ptb28 "$(batch28 12000)" SESSION_COMPACT_HOLD=off); rc=$?
    report "0 []" "$rc [$out]" "case 28 [conf]: SESSION_COMPACT_HOLD=off stops no turn, however near the ceiling"
    report "0 absent" "$(grep -c . "$W28/data/turn-log.tsv" || true) $([ -e "$W28/data/sessions/$UUID.hold" ] && echo present || echo absent)" \
        "case 28 [conf]: ... writes no row and no hold marker"
    report "" "$(cat "$FT28/calls")" "case 28 [conf]: ... and runs neither jq nor tmux"
    reset28; mk28 960000
    report false "$(ptb28 "$(batch28 12000)" SESSION_COMPACT_HOLD=attended | jq -r '.continue')" "case 28 [conf]: SESSION_COMPACT_HOLD=attended is the default behaviour"
    reset28; mk28 960000
    report false "$(ptb28 "$(batch28 12000)" SESSION_COMPACT_HOLD=sometimes | jq -r '.continue')" "case 28 [conf]: ... as is any other value"

    # A switched-off session is not stopped ahead of a compaction that will not come.
    reset28; mk28 960000; mkdir -p "$W28/cfg/.session-compact-off"; : > "$W28/cfg/.session-compact-off/$UUID"
    out=$(ptb28 "$(batch28 12000)"); rc=$?
    report "0 []" "$rc [$out]" "case 28 [off]: a session whose automatic compaction is switched off is not stopped"
    report "0 absent" "$(grep -c . "$W28/data/turn-log.tsv" || true) $([ -e "$W28/data/sessions/$UUID.hold" ] && echo present || echo absent)" \
        "case 28 [off]: ... and nothing is logged or marked"
    report "" "$(cat "$FT28/calls")" "case 28 [off]: ... without a call to jq or tmux"
    reset28; mk28 960000; mkdir -p "$W28/cfg/.session-compact-off"; : > "$W28/cfg/.session-compact-off/$UUID2"
    report false "$(ptb28 "$(batch28 12000)" | jq -r '.continue')" "case 28 [off]: another session's marker says nothing about this one"
fi
}


sec_case29() {
echo "--- case 29: reading the last request out of a transcript ---"

if ! have jq; then
    skip "case 29: compact_last_request" "no jq"
else
    CL29=$(mktemp -d "$TMP/cl29.XXXXXX")
    # A request row as Claude Code writes it, trimmed to what is read.
    lr29() {  # TIME TOKENS MODEL [EXTRA_JSON] -> an assistant row
        jq -cn --arg t "$1" --argjson n "$2" --arg m "$3" --argjson x "${4:-{\}}" \
            '{type:"assistant",isSidechain:false,timestamp:$t,
              message:{model:$m,usage:{input_tokens:10,cache_creation_input_tokens:1000,cache_read_input_tokens:($n-1010),output_tokens:50}}} + $x'
    }
    rq29() {  # TIME [CACHE_CONTROL_JSON] [QUERY_SOURCE] -> the api-request row sent before an answer
        local d='[{"path":["system",1],"value":{"type":"ephemeral","ttl":"1h"}}]'
        jq -cn --arg t "$1" --argjson c "${2:-$d}" --arg q "${3:-repl_main_thread}" \
            '{type:"api-request",timestamp:$t,querySource:$q,cacheControl:$c}'
    }
    bd29='{"type":"system","subtype":"compact_boundary","timestamp":"2026-11-17T08:00:00.000Z","compactMetadata":{"preTokens":1,"postTokens":1}}'
    last29() {  # runs compact_last_request over $CL29/t.jsonl
        env -i PATH="$PATH" HOME="$FH" bash -c '. "$1/lib/common.sh"; . "$1/lib/compact.sh"; compact_last_request "$2"' _ "$SDIR" "$CL29/t.jsonl"
    }
    { lr29 2026-11-17T07:00:00.000Z 300000 claude-opus-5-5
      lr29 2026-11-17T07:30:00.500Z 450000 claude-fable-5-2
      lr29 2026-11-17T07:40:00.000Z 900000 claude-opus-5-5 '{"isSidechain":true}'
      lr29 2026-11-17T07:41:00.000Z 800000 claude-opus-5-5 '{"isApiErrorMessage":true}'
      lr29 2026-11-17T07:42:00.000Z 0 "<synthetic>" '{"message":{"model":"<synthetic>","usage":{"input_tokens":0,"cache_creation_input_tokens":0,"cache_read_input_tokens":0,"output_tokens":0}}}'
      printf '{"type":"user","timestamp":"2026-11-17T07:50:00.000Z","message":{"content":"x"}}\n'
    } > "$CL29/t.jsonl"
    report "1794900600 450000 claude-fable-5-2 0 -" "$(last29)" \
        "case 29 [last request]: the newest main-loop request with usage: its time, what it carried (output left out), its model; with no request rows the answer's time"
    { cat "$CL29/t.jsonl"; printf '%s\n' "$bd29"; } > "$CL29/t2.jsonl"; mv "$CL29/t2.jsonl" "$CL29/t.jsonl"
    report "1794900600 450000 claude-fable-5-2 1 -" "$(last29)" \
        "case 29 [last request]: a compaction after it is flagged"
    { cat "$CL29/t.jsonl"; lr29 2026-11-17T08:10:00.000Z 60000 claude-fable-5-2; } > "$CL29/t2.jsonl"; mv "$CL29/t2.jsonl" "$CL29/t.jsonl"
    report "1794903000 60000 claude-fable-5-2 0 -" "$(last29)" \
        "case 29 [last request]: a request after the compaction clears the flag"
    printf '{"type":"user","message":{"content":"x"}}\n' > "$CL29/t.jsonl"
    report "" "$(last29)" "case 29 [last request]: no request, nothing printed"
    # A cut row at the start of the tail window is skipped, not fatal.
    { printf '{"type":"assistant","message":{"usage":{"input_tok'; printf '\n'; lr29 2026-11-17T07:00:00.000Z 250000 claude-opus-5-5; } > "$CL29/t.jsonl"
    report "1794898800 250000 claude-opus-5-5 0 -" "$(last29)" "case 29 [last request]: a partial row is skipped"

    # The cache's hour runs from when the request was sent, which is the request
    # row's time; the answer rows come when the answer has finished.
    { rq29 2026-11-17T07:29:50.000Z; lr29 2026-11-17T07:30:00.500Z 450000 claude-fable-5-2; lr29 2026-11-17T07:30:00.600Z 450000 claude-fable-5-2; } > "$CL29/t.jsonl"
    report "1794900590 450000 claude-fable-5-2 0 1h" "$(last29)" \
        "case 29 [request time]: the request row the answer follows gives the time, however long the answer took, for each of the answer's rows"
    { rq29 2026-11-17T07:29:50.000Z; lr29 2026-11-17T07:30:00.500Z 450000 claude-fable-5-2; rq29 2026-11-17T08:00:00.000Z; } > "$CL29/t.jsonl"
    report "1794900590 450000 claude-fable-5-2 0 1h" "$(last29)" \
        "case 29 [request time]: a request row no answer followed refreshed nothing and is ignored"
    { rq29 2026-11-17T07:29:50.000Z; lr29 2026-11-17T07:30:00.500Z 450000 claude-fable-5-2; rq29 2026-11-17T08:00:00.000Z; lr29 2026-11-17T08:00:02.000Z 100000 claude-opus-5-5 '{"isApiErrorMessage":true}'; } > "$CL29/t.jsonl"
    report "1794900590 450000 claude-fable-5-2 0 1h" "$(last29)" \
        "case 29 [request time]: nor does one answered by an API error"
    { rq29 2026-11-17T07:00:00.000Z; rq29 2026-11-17T07:05:00.000Z '[]' agent:custom:reviewer; lr29 2026-11-17T07:10:00.000Z 450000 claude-fable-5-2; } > "$CL29/t.jsonl"
    report "1794898800 450000 claude-fable-5-2 0 1h" "$(last29)" \
        "case 29 [request time]: a subagent's request row is not the main loop's"
    { rq29 2026-11-17T07:00:00.000Z '[]'; lr29 2026-11-17T07:10:00.000Z 450000 claude-fable-5-2; } > "$CL29/t.jsonl"
    report "1794898800 450000 claude-fable-5-2 0 -" "$(last29)" \
        "case 29 [request time]: a request row with no cache markers says nothing of the lifetime"

    # The lifetime the request asked for. A marker with no `ttl` asks for the
    # default five minutes (observed with promptCacheTtl set to 5m).
    cc29() { rq29 2026-11-17T07:29:50.000Z "$1"; lr29 2026-11-17T07:30:00.500Z 450000 claude-fable-5-2; }
    cc29 '[{"path":["system",1],"value":{"type":"ephemeral","ttl":"1h"}},{"path":["messages",1],"value":{"type":"ephemeral","ttl":"1h"}}]' > "$CL29/t.jsonl"
    report "1794900590 450000 claude-fable-5-2 0 1h" "$(last29)" "case 29 [lifetime]: every marker asking for an hour reads 1h"
    cc29 '[{"path":["system",1],"value":{"type":"ephemeral"}},{"path":["messages",1],"value":{"type":"ephemeral"}}]' > "$CL29/t.jsonl"
    report "1794900590 450000 claude-fable-5-2 0 5m" "$(last29)" "case 29 [lifetime]: markers with no ttl read 5m"
    cc29 '[{"path":["system",1],"value":{"type":"ephemeral","ttl":"1h"}},{"path":["messages",1],"value":{"type":"ephemeral"}}]' > "$CL29/t.jsonl"
    report "1794900590 450000 claude-fable-5-2 0 5m" "$(last29)" "case 29 [lifetime]: one marker short of an hour makes it 5m"
fi
}

FT30=$(mktemp -d "$TMP/ft30.XXXXXX")
# `claude -p --resume ID /compact` as the background run calls it. It notes
# how it was called, stands in for Claude Code's own hooks around a headless
# run when asked to, and then does what its mode file says.
cat > "$FT30/claude" <<'STUB30'
#!/bin/sh
d=$(dirname "$0")
printf '%s\n' "$*" >> "$d/argv"
printf 'cwd=%s guard=%s entry=%s sid=%s tmux=%s/%s\n' "$PWD" "${SESSION_CLOSE_COMPACT_RUN-unset}" "${CLAUDE_CODE_ENTRYPOINT-unset}" "${CLAUDE_CODE_SESSION_ID-unset}" "${TMUX-unset}" "${TMUX_PANE-unset}" >> "$d/env"
echo $$ > "$d/pid"
tp=$(cat "$d/transcript"); sid=$(cat "$d/sid")
total=$(cat "$d/total" 2>/dev/null || echo 1.25)
if [ -s "$d/hooks" ]; then
    for h in --hook --turn-end --turn-fail --session-end --subagent-start --subagent-end --compact-mark --perm-mark --compact-gate --post-tool-batch --rewake-waiter; do
        printf '{"session_id":"%s","transcript_path":"%s","cwd":"%s","reason":"other","trigger":"manual","agent_id":"a1","prompt_id":"p9","hook_event_name":"StopFailure","error_type":"rate_limit"}' "$sid" "$tp" "$PWD" \
            | CLAUDE_CODE_ENTRYPOINT=cli bash "$(cat "$d/bin")" "$h" >> "$d/hookout"
    done
fi
case "$(cat "$d/mode" 2>/dev/null)" in
    fail) printf 'API Error:\toverloaded\n' >&2; echo "try again later" >&2; exit 1 ;;
    failjson) printf '{"is_error":true,"result":"usage limit reached"}\n'; exit 1 ;;
    noboundary) printf '{"type":"result","subtype":"success","is_error":false,"result":"Not enough messages to compact","total_cost_usd":%s}\n' "$total"; exit 0 ;;
    noboundaryquiet) printf '{"type":"result","subtype":"success","is_error":false,"result":"","total_cost_usd":%s}\n' "$total"; exit 0 ;;
    noboundarylong) printf 'x%.0s' $(seq 1 500) >&2; printf '{"type":"result","subtype":"success","is_error":false,"result":"","total_cost_usd":%s}\n' "$total"; exit 0 ;;
    hang) exec sleep 60 ;;
esac
printf '{"type":"system","subtype":"compact_boundary","uuid":"b-%s","timestamp":"2099-01-01T00:00:00.000Z","compactMetadata":{"trigger":"manual","preTokens":412000,"postTokens":16000}}\n' "$$" >> "$tp"
printf '{"type":"result","subtype":"success","is_error":false,"duration_ms":4200,"total_cost_usd":%s}\n' "$total"
STUB30
chmod +x "$FT30/claude"
CHILD30=$(mktemp -d "$TMP/cp30.XXXXXX")     # a PATH without claude
for t in bash sh env timeout jq perl sed awk grep cut sort tr find ls cat rm mkdir mv cp touch stat date sleep chmod id wc basename dirname uname flock tail head mktemp printf kill uniq; do
    p=$(command -v "$t" 2>/dev/null) && case "$p" in /*) ln -sf "$p" "$CHILD30/$t" ;; esac
done
LOG30=data/close-compact-log.tsv

# A world as an interactive session left it: the launch folder, a transcript
# in the project folder named for it, a login, and the stub run.
w30() {  # TOKENS AGE_SECONDS [MODEL] [SECONDS_THE_ANSWER_TOOK] -> the world
    local w slug t iso
    w=$(world); mkdir -p "$w/work/sub" "$w/stub"
    slug=$(printf '%s' "$w/work" | sed 's/[^A-Za-z0-9]/-/g')
    mkdir -p "$w/cfg/projects/$slug"
    cp "$FT30/claude" "$w/stub/claude"
    printf '%s\n' "$w/cfg/projects/$slug/$UUID.jsonl" > "$w/stub/transcript"
    printf '%s\n' "$UUID" > "$w/stub/sid"; printf '%s\n' "$BIN" > "$w/stub/bin"
    t=$(( $(date +%s) - $2 ))
    iso=$(perl -MPOSIX -e 'print POSIX::strftime("%Y-%m-%dT%H:%M:%S.250Z", gmtime($ARGV[0]))' "$t")
    isa=$(perl -MPOSIX -e 'print POSIX::strftime("%Y-%m-%dT%H:%M:%S.250Z", gmtime($ARGV[0] + $ARGV[1]))' "$t" "${4:-1}")
    { jq -cn --arg c "$w/work" --arg t "$iso" '{type:"user",isSidechain:false,cwd:$c,timestamp:$t,message:{content:"go"}}'
      # The request goes out at $iso and its answer is written a second later.
      [ -n "${NOROW30:-}" ] || jq -cn --arg t "$iso" '{type:"api-request",timestamp:$t,querySource:"repl_main_thread",
          cacheControl:[{path:["system",1],value:{type:"ephemeral",ttl:"1h",scope:"global"}},{path:["messages",1,"content",8],value:{type:"ephemeral",ttl:"1h"}}]}'
      jq -cn --arg t "$isa" --arg m "${3:-claude-opus-5-5}" --argjson n "$1" '{type:"assistant",isSidechain:false,timestamp:$t,
          message:{model:$m,usage:{input_tokens:10,cache_creation_input_tokens:1000,cache_read_input_tokens:($n-1010),output_tokens:50}}}'
      printf '{"type":"cost-state","totalCostUSD":1.0}\n'
    } > "$(cat "$w/stub/transcript")"
    mklogin "$w" a@example.com
    printf '%s\n' "$w"
}
# The SessionEnd hook of an interactive session: payload on stdin.
close30() {  # WORLD REASON [VAR=VAL ...]
    local w=$1 r=$2; shift 2
    printf '{"session_id":"%s","transcript_path":"%s","cwd":"%s","hook_event_name":"SessionEnd","reason":"%s"}' \
        "$UUID" "$(cat "$w/stub/transcript")" "${CWD30:-$w/work}" "$r" \
        | sess "$w" PATH="$w/stub:$PATH" CLAUDE_CODE_ENTRYPOINT=cli TMUX=/tmp/none,1,0 TMUX_PANE=%9 SESSION_CLOSE_COMPACT_DELAY=1 \
              SESSION_CLOSE_COMPACT_LATEST=4 SESSION_CLOSE_COMPACT_LIMIT=60 "$@" -- --session-end
}
lines30() { if [ -f "$1" ]; then grep -c . "$1" || true; else echo 0; fi; }   # WORLD/FILE -> its line count
wait30() {  # WORLD LINES [SECONDS] -> waits for that many log lines
    local w=$1 n=$2 i=0 max=$(( ${3:-20} * 5 ))
    while [ "$(lines30 "$w/$LOG30")" -lt "$n" ] && [ "$i" -lt "$max" ]; do sleep 0.2; i=$(( i + 1 )); done
}
row30() {  # WORLD -> "event<TAB>reason" of the last log row
    [ -f "$1/$LOG30" ] && awk -F'\t' 'END { print $3 "\t" $4 }' "$1/$LOG30"
}
detail30() { [ -f "$1/$LOG30" ] && awk -F'\t' 'END { print $5 }' "$1/$LOG30"; }
calls30() { lines30 "$1/stub/argv"; }

sec_case30() {
echo "--- case 30: a session closed holding a large context is compacted in the background ---"

if ! have jq || ! have perl; then
    skip "case 30: close compaction" "needs jq and perl"
else

    report "on 200000 3000 3420 600 yes" \
        "$(probe 'printf "%s %s %s %s %s " "$SESSION_CLOSE_COMPACT" "$SESSION_CLOSE_COMPACT_FLOOR" "$SESSION_CLOSE_COMPACT_DELAY" "$SESSION_CLOSE_COMPACT_LATEST" "$SESSION_CLOSE_COMPACT_LIMIT"
                if [ "$SESSION_CLOSE_COMPACT_DELAY" -lt "$SESSION_CLOSE_COMPACT_LATEST" ] && [ "$SESSION_CLOSE_COMPACT_LATEST" -lt 3600 ]; then echo yes; else echo no; fi')" \
        "case 30 [defaults]: on, a 200,000-token floor, a start 50 minutes after the last request and no later than 57, a 10-minute run, all inside the hour"


    # ── a session that qualifies is compacted, about DELAY after its last request ──
    W30=$(w30 450000 0)
    # In milliseconds: whole seconds would count a hook that took one and a bit as two.
    t0=$(perl -MTime::HiRes=time -e 'printf "%d", time * 1000')
    out=$(close30 "$W30" prompt_input_exit); rc=$?
    t1=$(perl -MTime::HiRes=time -e 'printf "%d", time * 1000')
    report 0 "$rc" "case 30 [close]: the hook exits 0"
    report "" "$out" "case 30 [close]: ... prints nothing"
    report 1 "$(( t1 - t0 < 2000 ? 1 : 0 ))" "case 30 [close]: ... and returns at once, inside its two seconds"
    report 1 "$(awk -F'\t' '$3 == "x"' "$W30/data/turn-log.tsv" | grep -c .)" "case 30 [close]: the session-end row is still logged"
    wait30 "$W30" 1
    report "compacted	-" "$(row30 "$W30")" "case 30 [compacted]: one log row, compacted"
    report 5 "$(awk -F'\t' 'END { print NF }' "$W30/$LOG30")" "case 30 [compacted]: ... of five columns"
    report "$UUID" "$(awk -F'\t' 'END { print $2 }' "$W30/$LOG30")" "case 30 [compacted]: ... naming the session"
    case "$(detail30 "$W30")" in
        *tokens=412000-\>16000*) r=yes ;; *) r=no ;; esac
    report yes "$r" "case 30 [compacted]: ... with the tokens before and after, from the boundary row"
    case "$(detail30 "$W30")" in *cost=0.25*) r=yes ;; *) r=no ;; esac
    report yes "$r" "case 30 [compacted]: ... and the run's own cost: the reported total less what the session had spent"
    case "$(detail30 "$W30")" in *secs=[0-9]*) r=yes ;; *) r=no ;; esac
    report yes "$r" "case 30 [compacted]: ... and the seconds it took"
    report "-p --resume $UUID --model claude-opus-5-5 --output-format json /compact" "$(cat "$W30/stub/argv")" \
        "case 30 [run]: headless resume of the session on the model of its last request"
    report "cwd=$W30/work guard=1 entry=unset sid=unset tmux=unset/unset" "$(cat "$W30/stub/env")" \
        "case 30 [run]: ... from the launch folder, with the guard set and the closed session's identity and pane left out"
    report absent "$([ -e "$W30/data/sessions/$UUID.closecompact" ] && echo present || echo absent)" "case 30 [compacted]: the waiter's state is gone"

    # The payload's folder is where the shell had wandered to, not where the
    # session was launched: the run goes from the folder the transcript is kept for.
    W30=$(w30 450000 0)
    CWD30="$W30/work/sub" close30 "$W30" other >/dev/null; wait30 "$W30" 1
    report "compacted	-" "$(row30 "$W30")" "case 30 [folder]: a session that had moved into a subfolder is still compacted"
    report "cwd=$W30/work guard=1 entry=unset sid=unset tmux=unset/unset" "$(cat "$W30/stub/env")" "case 30 [folder]: ... from its launch folder"
fi
}

# A session that ends away from its own folder would be compacted on the borrowed
# login, after its window is gone, so none is started; one that ends at home on
# a borrow link is compacted as any other. The link is the world's own config
# dir at home, and a copy of it as the folder borrowed.
sec_case30_borrowed() {
if have jq && have perl; then
    W30=$(w30 450000 0)
    cp -a "$W30/cfg" "$W30/primary"
    mkdir "$W30/link"
    ln -s "$W30/cfg" "$W30/link/home"
    ln -s "$W30/primary" "$W30/link/cfg"
    out=$(close30 "$W30" prompt_input_exit CLAUDE_CONFIG_DIR="$W30/link/cfg" SESSION_PRIMARY_CFG="$W30/primary"); rc=$?
    sleep 2
    report "0 []" "$rc [$out]" "case 30 [borrowed]: the hook of a session that ends borrowed exits 0 and prints nothing"
    report 0 "$(lines30 "$W30/$LOG30")" "case 30 [borrowed]: ... and no compaction is logged"
    report 0 "$(calls30 "$W30")" "case 30 [borrowed]: ... and claude is not run"

    W30=$(w30 450000 0)
    mkdir "$W30/link"
    ln -s "$W30/cfg" "$W30/link/home"
    ln -s "$W30/cfg" "$W30/link/cfg"
    close30 "$W30" prompt_input_exit CLAUDE_CONFIG_DIR="$W30/link/cfg" SESSION_PRIMARY_CFG="$W30/primary" >/dev/null
    wait30 "$W30" 1
    report "compacted	-" "$(row30 "$W30")" "case 30 [borrowed]: a session that ends at home on a borrow link is compacted as any other"
fi
}

sec_case30_timing() {
if have jq && have perl; then
    # ── when it starts is set by the last request, not by the close ───────────
    # Two sessions closed together with DELAY 30 and LATEST 60. The first made its
    # last request 20 s ago, so it is due 10 s after the close: counted from the
    # close it would be 30 s, and counted from nothing it would be at once. The
    # second's was 40 s ago, past DELAY, so it starts at once.
    WA=$(w30 450000 20); WB=$(w30 450000 40)
    t0=$(date +%s)
    close30 "$WA" prompt_input_exit SESSION_CLOSE_COMPACT_DELAY=30 SESSION_CLOSE_COMPACT_LATEST=60 >/dev/null
    close30 "$WB" other SESSION_CLOSE_COMPACT_DELAY=30 SESSION_CLOSE_COMPACT_LATEST=60 >/dev/null
    wait30 "$WB" 1 45; wait30 "$WA" 1 45
    dA=$(( $(awk -F'\t' 'END { print $1 }' "$WA/$LOG30") - t0 )); dB=$(( $(awk -F'\t' 'END { print $1 }' "$WB/$LOG30") - t0 ))
    report "compacted	-" "$(row30 "$WA")" "case 30 [timing]: a session left idle before it was closed is compacted"
    report 1 "$(( dA >= 5 && dA <= 20 ? 1 : 0 ))" "case 30 [timing]: ... DELAY after its last request: 10 s after the close, not 30 and not at once (took ${dA}s)"
    report "compacted	-" "$(row30 "$WB")" "case 30 [timing]: a session closed after that moment is compacted"
    report 1 "$(( dB <= 12 ? 1 : 0 ))" "case 30 [timing]: ... at once, nowhere near the 30 s DELAY (took ${dB}s)"
    W30=$(w30 450000 6)
    close30 "$W30" other >/dev/null; wait30 "$W30" 1
    case "$(row30 "$W30")" in "skipped	cache cold: last request "[0-9]*"s ago") r=yes ;; *) r=no ;; esac
    report yes "$r" "case 30 [cold]: a session closed too long after its last request is left alone: the compaction would read it uncached"
    report 0 "$(calls30 "$W30")" "case 30 [cold]: ... and claude is not run"
    # The hour runs from when the request was sent: this one 30 s ago, its answer
    # finished 2 s ago, and 15 s are allowed. Counted from the answer it would
    # still be compacted.
    W30=$(w30 450000 30 claude-opus-5-5 28)
    close30 "$W30" other SESSION_CLOSE_COMPACT_LATEST=15 >/dev/null; wait30 "$W30" 1
    case "$(row30 "$W30")" in "skipped	cache cold: last request "[0-9]*"s ago") r=yes ;; *) r=no ;; esac
    report yes "$r" "case 30 [cold]: ... counted from the request, not from the end of its answer"

    # A login switch after the last request and before the close: the cache is the old login's although the box was on the new one at the close.
    WA=$(w30 450000 20); WB=$(w30 450000 20)
    : > "$WA/cfg/.session-login-switch"; perl -e 'utime $ARGV[0], $ARGV[0], $ARGV[1]' $(( $(date +%s) - 10 )) "$WA/cfg/.session-login-switch"
    : > "$WB/cfg/.session-login-switch"; perl -e 'utime $ARGV[0], $ARGV[0], $ARGV[1]' $(( $(date +%s) - 60 )) "$WB/cfg/.session-login-switch"
    close30 "$WA" other SESSION_CLOSE_COMPACT_LATEST=60 >/dev/null; close30 "$WB" other SESSION_CLOSE_COMPACT_LATEST=60 >/dev/null
    wait30 "$WA" 1; wait30 "$WB" 1
    report "skipped	login changed since the last request" "$(row30 "$WA")" \
        "case 30 [login]: a switch after the last request and before the close is left alone: the cache is the old login's"
    report 0 "$(calls30 "$WA")" "case 30 [login]: ... and claude is not run"
    report "compacted	-" "$(row30 "$WB")" "case 30 [login]: a switch before the last request does not matter"

    # The cache lifetime the request asked for: only an hour makes the 50 minutes safe.
    W5=$(w30 450000 0); W6=$(w30 450000 0); WN=$(NOROW30=1 w30 450000 0)
    sed -i.bak 's/"ttl":"1h"/"ttl":"5m"/g' "$(cat "$W5/stub/transcript")"
    sed -i.bak 's/,"ttl":"1h"//g' "$(cat "$W6/stub/transcript")"
    for w in "$W5" "$W6" "$WN"; do close30 "$w" other >/dev/null; done
    wait30 "$W5" 1; wait30 "$W6" 1; wait30 "$WN" 1
    report "skipped	cache lifetime 5m" "$(row30 "$W5")" "case 30 [lifetime]: a request that asked for five minutes is skipped, with the lifetime named"
    report "skipped	cache lifetime 5m" "$(row30 "$W6")" "case 30 [lifetime]: ... and so is one whose markers carry no lifetime, which is the default five minutes"
    report 0 "$(( $(calls30 "$W5") + $(calls30 "$W6") ))" "case 30 [lifetime]: ... and claude is not run"
    report "compacted	-" "$(row30 "$WN")" "case 30 [lifetime]: a transcript with no request rows says nothing of it and is compacted"
fi
}

sec_case30_wake() {
if have jq && have perl; then
    # ── decided when the waiter wakes ─────────────────────────────────────────
    W30=$(w30 450000 0); close30 "$W30" other SESSION_CLOSE_COMPACT_DELAY=5 SESSION_CLOSE_COMPACT_LATEST=11 >/dev/null
    printf 'SESSION_CLOSE_COMPACT=off\n' > "$W30/cfg/session.conf"; chmod 600 "$W30/cfg/session.conf"
    wait30 "$W30" 1
    report "skipped	switched off" "$(row30 "$W30")" "case 30 [off]: turned off while the waiter slept, it does nothing, and says so"
    report 0 "$(calls30 "$W30")" "case 30 [off]: ... and claude is not run"
fi
}

sec_case30_wake_off() {
if have jq && have perl; then
    # A session whose automatic compaction was switched off (`session autocompact off`) is not compacted after its close either.
    W30=$(w30 450000 0); mkdir -p "$W30/cfg/.session-compact-off"; : > "$W30/cfg/.session-compact-off/$UUID"
    close30 "$W30" other >/dev/null; wait30 "$W30" 1
    report "skipped	automatic compaction off for this session" "$(row30 "$W30")" "case 30 [session off]: a session switched off is left alone, and the row says why"
    report 0 "$(calls30 "$W30")" "case 30 [session off]: ... and claude is not run"
    W30=$(w30 450000 0); close30 "$W30" other SESSION_CLOSE_COMPACT_DELAY=5 SESSION_CLOSE_COMPACT_LATEST=11 >/dev/null
    mkdir -p "$W30/cfg/.session-compact-off"; : > "$W30/cfg/.session-compact-off/$UUID"
    wait30 "$W30" 1
    report "skipped	automatic compaction off for this session" "$(row30 "$W30")" "case 30 [session off]: ... also when it is switched off while the waiter sleeps"
    W30=$(w30 450000 0); mkdir -p "$W30/cfg/.session-compact-off"; : > "$W30/cfg/.session-compact-off/$UUID2"
    close30 "$W30" other >/dev/null; wait30 "$W30" 1
    report "compacted	-" "$(row30 "$W30")" "case 30 [session off]: another session's marker does not stop it"
fi
}

sec_case30_open() {
if have jq && have perl; then
    # ── a session open again, worked in since, or moved on ────────────────────
    W30=$(w30 450000 0); close30 "$W30" other SESSION_CLOSE_COMPACT_DELAY=5 SESSION_CLOSE_COMPACT_LATEST=11 >/dev/null
    jq -cn --argjson p "$$" --arg s "$UUID" '{pid:$p,sessionId:$s,kind:"interactive",entrypoint:"cli"}' > "$W30/cfg/sessions/$$.json"
    wait30 "$W30" 1
    case "$(row30 "$W30")" in "skipped	open again in process $$") r=yes ;; *) r=no ;; esac
    report yes "$r" "case 30 [open]: a session open again in any process is left alone"
    report 0 "$(calls30 "$W30")" "case 30 [open]: ... and claude is not run"
    W30=$(w30 450000 0); close30 "$W30" other SESSION_CLOSE_COMPACT_DELAY=5 SESSION_CLOSE_COMPACT_LATEST=11 >/dev/null
    jq -cn --argjson p 2999999 --arg s "$UUID" '{pid:$p,sessionId:$s,kind:"interactive"}' > "$W30/cfg/sessions/2999999.json"
    jq -cn --argjson p "$$" --arg s "$UUID2" '{pid:$p,sessionId:$s,kind:"interactive"}' > "$W30/cfg/sessions/other.json"
    wait30 "$W30" 1
    report "compacted	-" "$(row30 "$W30")" "case 30 [open]: a record of a dead process, or of another session, does not count"

    W30=$(w30 450000 0); close30 "$W30" other SESSION_CLOSE_COMPACT_DELAY=5 SESSION_CLOSE_COMPACT_LATEST=11 >/dev/null
    # The waiter names itself in its state file once it has read the transcript.
    i=0; while [ ! -e "$W30/data/sessions/$UUID.closecompact" ] && [ "$i" -lt 50 ]; do sleep 0.1; i=$(( i + 1 )); done
    nt=$(perl -MPOSIX -e 'print POSIX::strftime("%Y-%m-%dT%H:%M:%S.500Z", gmtime(time + 1))')
    { jq -cn --arg t "$nt" '{type:"api-request",timestamp:$t,querySource:"repl_main_thread",cacheControl:[]}'
      jq -cn --arg t "$nt" '{type:"assistant",isSidechain:false,timestamp:$t,message:{model:"claude-opus-5-5",usage:{input_tokens:10,cache_creation_input_tokens:1000,cache_read_input_tokens:300000,output_tokens:5}}}'
    } >> "$(cat "$W30/stub/transcript")"
    wait30 "$W30" 1
    report "skipped	further work since the close" "$(row30 "$W30")" "case 30 [work]: a session that was worked in since the close is left alone"

    W30=$(w30 450000 0); close30 "$W30" other SESSION_CLOSE_COMPACT_DELAY=5 SESSION_CLOSE_COMPACT_LATEST=11 >/dev/null
    mklogin "$W30" b@example.com
    wait30 "$W30" 1
    report "skipped	login changed" "$(row30 "$W30")" "case 30 [login]: a box on another login than at the close is left alone: the cache is the old login's"

    W30=$(w30 450000 0); close30 "$W30" other SESSION_CLOSE_COMPACT_DELAY=5 SESSION_CLOSE_COMPACT_LATEST=11 >/dev/null
    rm -rf "$W30/work"
    wait30 "$W30" 1
    case "$(row30 "$W30")" in "skipped	folder gone: $W30/work") r=yes ;; *) r=no ;; esac
    report yes "$r" "case 30 [folder]: a launch folder that no longer exists is skipped, and named"

    W30=$(w30 450000 0)
    close30 "$W30" other PATH="$CHILD30" >/dev/null
    wait30 "$W30" 1
    report "skipped	claude not on PATH" "$(row30 "$W30")" "case 30 [claude]: no claude on the hook's PATH is skipped, and said"

    W30=$(w30 450000 0)
    { cat "$(cat "$W30/stub/transcript")"; printf '{"type":"system","subtype":"compact_boundary","uuid":"b0","timestamp":"2026-01-01T00:00:00.000Z","compactMetadata":{"preTokens":1,"postTokens":1}}\n'; } > "$W30/t.tmp"
    mv "$W30/t.tmp" "$(cat "$W30/stub/transcript")"
    close30 "$W30" other >/dev/null; wait30 "$W30" 1
    report "skipped	last event was a compaction" "$(row30 "$W30")" "case 30 [compacted]: a session whose last event was a compaction does not qualify"
    report 0 "$(calls30 "$W30")" "case 30 [compacted]: ... and claude is not run"
fi
}

sec_case30_supersede() {
if have jq && have perl; then
    # ── a newer close supersedes the waiter of an older one ───────────────────
    W30=$(w30 450000 0)
    close30 "$W30" other SESSION_CLOSE_COMPACT_DELAY=5 SESSION_CLOSE_COMPACT_LATEST=11 >/dev/null
    wait_exists "$W30/data/sessions/$UUID.closecompact"
    close30 "$W30" prompt_input_exit SESSION_CLOSE_COMPACT_DELAY=5 SESSION_CLOSE_COMPACT_LATEST=11 >/dev/null
    wait30 "$W30" 1; sleep 3
    report 1 "$(lines30 "$W30/$LOG30")" "case 30 [supersede]: two closes of one session compact it once"
    report 1 "$(calls30 "$W30")" "case 30 [supersede]: ... and run claude once"
    # A newer close that does not qualify withdraws the older waiter's claim as well.
    W30=$(w30 450000 0)
    close30 "$W30" other SESSION_CLOSE_COMPACT_DELAY=5 SESSION_CLOSE_COMPACT_LATEST=11 >/dev/null
    wait_exists "$W30/data/sessions/$UUID.closecompact"
    { cat "$(cat "$W30/stub/transcript")"; printf '{"type":"system","subtype":"compact_boundary","uuid":"b0","timestamp":"2026-01-01T00:00:00.000Z","compactMetadata":{"preTokens":1,"postTokens":1}}\n'; } > "$W30/t.tmp"
    mv "$W30/t.tmp" "$(cat "$W30/stub/transcript")"
    close30 "$W30" other SESSION_CLOSE_COMPACT_DELAY=5 SESSION_CLOSE_COMPACT_LATEST=11 >/dev/null
    sleep 9   # four seconds past the older waiter's wake
    report 0 "$(calls30 "$W30")" "case 30 [supersede]: a newer close that does not qualify leaves the older waiter nothing to do"
fi
}

sec_case30_never() {
if have jq && have perl; then
    # ── what never starts a waiter ────────────────────────────────────────────
    QW=()
    q30() {  # LABEL WORLD (the hook is run by the caller)
        QW[${#QW[@]}]="$1|$2"
    }
    W=$(w30 450000 0); close30 "$W" clear >/dev/null;    q30 "reason clear" "$W"
    W=$(w30 450000 0); close30 "$W" resume >/dev/null;   q30 "reason resume" "$W"
    W=$(w30 450000 0); close30 "$W" logout >/dev/null;   q30 "reason logout" "$W"
    W=$(w30 450000 0); close30 "$W" other CLAUDE_CODE_ENTRYPOINT=sdk-cli >/dev/null; q30 "headless run" "$W"
    W=$(w30 450000 0); close30 "$W" other CLAUDE_CODE_ENTRYPOINT= >/dev/null; q30 "no entrypoint" "$W"
    W=$(w30 450000 0); close30 "$W" other SESSION_CLOSE_COMPACT_RUN=1 >/dev/null; q30 "guard variable set" "$W"
    W=$(w30 450000 0); close30 "$W" other SESSION_CLOSE_COMPACT=off >/dev/null; q30 "switched off in the environment" "$W"
    W=$(w30 450000 0); printf 'SESSION_CLOSE_COMPACT=off\n' > "$W/cfg/session.conf"; chmod 600 "$W/cfg/session.conf"
    close30 "$W" other >/dev/null; q30 "switched off in session.conf" "$W"
    W=$(w30 450000 0); close30 "$W" other SESSION_CLOSE_COMPACT=maybe >/dev/null; q30 "a value that is neither on nor off" "$W"
    W=$(w30 150000 0); close30 "$W" other >/dev/null;   q30 "below the floor" "$W"
    W=$(w30 450000 0); printf '{"type":"user","message":{"content":"x"}}\n' > "$(cat "$W/stub/transcript")"; close30 "$W" other >/dev/null; q30 "no request in the transcript" "$W"
    W=$(w30 150000 0); close30 "$W" other SESSION_CLOSE_COMPACT_FLOOR=100000 >/dev/null; q30 "floor moved down (compacts)" "$W"
    wait30 "$W" 1
    sleep 3
    for e in "${QW[@]}"; do
        l=${e%%|*}; W=${e#*|}
        case "$l" in
            *compacts*)
                report 1 "$(calls30 "$W")" "case 30 [floor]: SESSION_CLOSE_COMPACT_FLOOR moves the floor" ;;
            "below the floor"|"no request in the transcript")
                report "0 0" "$(calls30 "$W") $(lines30 "$W/$LOG30")" "case 30 [skip]: $l: nothing is run and nothing is logged" ;;
            *)
                report "0 0" "$(calls30 "$W") $(lines30 "$W/$LOG30")" "case 30 [skip]: $l: no waiter, nothing is run, nothing is logged" ;;
        esac
    done
fi
}

sec_case30_run() {
if have jq && have perl; then
    # ── the run ───────────────────────────────────────────────────────────────
    W30=$(w30 450000 0); printf fail > "$W30/stub/mode"
    close30 "$W30" other >/dev/null; wait30 "$W30" 1
    report "failed	exit 1" "$(row30 "$W30")" "case 30 [failed]: a run that fails is logged with its exit status"
    case "$(detail30 "$W30")" in *"API Error: overloaded | try again later"*) r=yes ;; *) r=no ;; esac
    report yes "$r" "case 30 [failed]: ... and the tail of its stderr on one line"
    report 1 "$(lines30 "$W30/$LOG30")" "case 30 [failed]: ... in a single row"

    W30=$(w30 450000 0); printf failjson > "$W30/stub/mode"
    close30 "$W30" other >/dev/null; wait30 "$W30" 1
    report "failed	exit 1	usage limit reached" "$(awk -F'\t' 'END { print $3 "\t" $4 "\t" $5 }' "$W30/$LOG30")" \
        "case 30 [failed]: an error that comes back as the result, with nothing on stderr, is logged from the result"

    W30=$(w30 450000 0); printf noboundary > "$W30/stub/mode"
    close30 "$W30" other >/dev/null; wait30 "$W30" 1
    report "failed	no compaction recorded	Not enough messages to compact cost=0.25" "$(awk -F'\t' 'END { print $3 "\t" $4 "\t" $5 }' "$W30/$LOG30")" \
        "case 30 [failed]: a run that exits 0 and leaves no compaction row is a failure, with what it said and what it cost"
    W30=$(w30 450000 0); printf noboundaryquiet > "$W30/stub/mode"
    close30 "$W30" other >/dev/null; wait30 "$W30" 1
    report "failed	no compaction recorded	success cost=0.25" "$(awk -F'\t' 'END { print $3 "\t" $4 "\t" $5 }' "$W30/$LOG30")" \
        "case 30 [failed]: ... the result's subtype when it said nothing"
    W30=$(w30 450000 0); printf noboundarylong > "$W30/stub/mode"
    close30 "$W30" other >/dev/null; wait30 "$W30" 1
    case "$(detail30 "$W30")" in xxx*" cost=0.25") r=yes ;; *) r=no ;; esac
    report yes "$r" "case 30 [failed]: ... and when it printed a great deal, that is cut, not the cost after it"
    # A session compacted before and grown past the floor again holds an older boundary row.
    W30=$(w30 450000 0); printf noboundary > "$W30/stub/mode"
    { printf '{"type":"system","subtype":"compact_boundary","uuid":"b-old","timestamp":"2026-01-01T00:00:00.000Z","compactMetadata":{"preTokens":9,"postTokens":1}}\n'; cat "$(cat "$W30/stub/transcript")"; } > "$W30/t.tmp"
    mv "$W30/t.tmp" "$(cat "$W30/stub/transcript")"
    close30 "$W30" other >/dev/null; wait30 "$W30" 1
    report "failed	no compaction recorded" "$(row30 "$W30")" "case 30 [failed]: an older boundary row is not this run's compaction"
    # The session's earlier spending is the newest cost-state row, not the first.
    W30=$(w30 450000 0); printf 3.25 > "$W30/stub/total"
    printf '{"type":"cost-state","totalCostUSD":3.0}\n' >> "$(cat "$W30/stub/transcript")"
    close30 "$W30" other >/dev/null; wait30 "$W30" 1
    case "$(detail30 "$W30")" in *"cost=0.25") r=yes ;; *) r=no ;; esac
    report yes "$r" "case 30 [compacted]: the run's cost is taken against the newest of the transcript's cost-state rows"
    W30=$(w30 450000 0); printf fail > "$W30/stub/mode"
    close30 "$W30" other >/dev/null; wait30 "$W30" 1
    report "5 API Error: overloaded | try again later" "$(awk -F'\t' 'END { print NF " " $5 }' "$W30/$LOG30")" \
        "case 30 [failed]: a tab in what the run printed does not add a column to the row"

    W30=$(w30 450000 0)
    grep -v '"cost-state"' "$(cat "$W30/stub/transcript")" > "$W30/t.tmp"; mv "$W30/t.tmp" "$(cat "$W30/stub/transcript")"
    close30 "$W30" other >/dev/null; wait30 "$W30" 1
    report "compacted	-	tokens=412000->16000 secs=0" "$(awk -F'\t' 'END { print $3 "\t" $4 "\t" $5 }' "$W30/$LOG30" | sed 's/secs=[0-9]*/secs=0/')" \
        "case 30 [compacted]: with no earlier spending recorded the run's cost is left out, not guessed"

    W30=$(w30 450000 0); sed 's/"cwd":"[^"]*"/"cwd":"\/elsewhere"/' "$(cat "$W30/stub/transcript")" > "$W30/t.tmp"; mv "$W30/t.tmp" "$(cat "$W30/stub/transcript")"
    CWD30="$W30/work/sub" close30 "$W30" other >/dev/null; wait30 "$W30" 1
    report "skipped	launch folder unknown" "$(row30 "$W30")" "case 30 [folder]: no recorded folder that the transcript is filed under: skipped at the close, and said"
    report 0 "$(calls30 "$W30")" "case 30 [folder]: ... and claude is not run"

    W30=$(w30 450000 0); close30 "$W30" other SESSION_CLOSE_COMPACT_DELAY=5 SESSION_CLOSE_COMPACT_LATEST=11 >/dev/null
    i=0; while [ ! -e "$W30/data/sessions/$UUID.closecompact" ] && [ "$i" -lt 50 ]; do sleep 0.1; i=$(( i + 1 )); done
    rm -f "$(cat "$W30/stub/transcript")"
    wait30 "$W30" 1
    report "skipped	transcript gone" "$(row30 "$W30")" "case 30 [transcript]: a transcript that is gone when the compaction is due is skipped"

    W30=$(w30 450000 0); printf hang > "$W30/stub/mode"
    close30 "$W30" other >/dev/null
    i=0; while [ ! -s "$W30/stub/pid" ] && [ "$i" -lt 100 ]; do sleep 0.1; i=$(( i + 1 )); done
    cpid=$(cat "$W30/stub/pid")
    report yes "$(kill -0 "$cpid" 2>/dev/null && echo yes || echo no)" "case 30 [reopened]: the run is under way"
    jq -cn --argjson p "$$" --arg s "$UUID" '{pid:$p,sessionId:$s,kind:"interactive",entrypoint:"cli"}' > "$W30/cfg/sessions/$$.json"
    wait30 "$W30" 1 15
    case "$(row30 "$W30")" in "stopped	open again in process $$") r=yes ;; *) r=no ;; esac
    report yes "$r" "case 30 [reopened]: a session opened again while the compaction runs stops it, and the row says so"
    report no "$(kill -0 "$cpid" 2>/dev/null && echo yes || echo no)" "case 30 [reopened]: ... the run is gone"

    W30=$(w30 450000 0); printf hang > "$W30/stub/mode"
    close30 "$W30" other SESSION_CLOSE_COMPACT_LIMIT=4 >/dev/null
    i=0; while [ ! -s "$W30/stub/pid" ] && [ "$i" -lt 100 ]; do sleep 0.1; i=$(( i + 1 )); done
    cpid=$(cat "$W30/stub/pid")
    wait30 "$W30" 1 20
    case "$(row30 "$W30")" in "stopped	over the 4s limit") r=yes ;; *) r=no ;; esac
    report yes "$r" "case 30 [limit]: a run still going at the time limit is stopped, and the row says so"
    report no "$(kill -0 "$cpid" 2>/dev/null && echo yes || echo no)" "case 30 [limit]: ... the run is gone"
    kill "$cpid" 2>/dev/null || true

    # A record the run itself leaves in the presence registry is not the session reopened.
    W30=$(w30 450000 0); printf hang > "$W30/stub/mode"
    close30 "$W30" other SESSION_CLOSE_COMPACT_LIMIT=5 >/dev/null
    i=0; while [ ! -s "$W30/stub/pid" ] && [ "$i" -lt 100 ]; do sleep 0.1; i=$(( i + 1 )); done
    cpid=$(cat "$W30/stub/pid")
    jq -cn --argjson p "$cpid" --arg s "$UUID" '{pid:$p,sessionId:$s,kind:"interactive",entrypoint:"sdk-cli"}' > "$W30/cfg/sessions/$cpid.json"
    wait30 "$W30" 1 20
    case "$(row30 "$W30")" in "stopped	over the 5s limit") r=yes ;; *) r=no ;; esac
    report yes "$r" "case 30 [own record]: the run's own presence record does not stop it: only the limit does"
fi
}

sec_case30_logs() {
if have jq && have perl; then
    # ── the run leaves the logs as they were ──────────────────────────────────
    W30=$(w30 450000 0); printf 1 > "$W30/stub/hooks"
    close30 "$W30" prompt_input_exit >/dev/null; wait30 "$W30" 1; sleep 2
    report "compacted	-" "$(row30 "$W30")" "case 30 [guard]: a run whose hooks fire is still compacted"
    report 1 "$(lines30 "$W30/$LOG30")" "case 30 [guard]: ... starts no second waiter: one log row"
    report absent "$([ -e "$W30/data/sessions/$UUID.closecompact" ] && echo present || echo absent)" "case 30 [guard]: ... and leaves no waiter's state"
    report "x" "$(awk -F'\t' '{print $3}' "$W30/data/turn-log.tsv" | tr '\n' ' ' | sed 's/ $//')" \
        "case 30 [guard]: ... and the turn log holds the close's own row alone: no turn, compaction, subagent, gate or session-end row from the run"
    report "" "$(cat "$W30/stub/hookout" 2>/dev/null)" "case 30 [guard]: ... and none of the run's hooks printed anything"
    # Every entry of the guard, each fed a payload on stdin, with and without it.
    entries30="--hook --turn-end --turn-fail --session-end --subagent-start --subagent-end --compact-mark --perm-mark --compact-gate --post-tool-batch --rewake-waiter"
    pl30=$(printf '{"session_id":"%s","transcript_path":"/t.jsonl","cwd":"/w","reason":"other","trigger":"manual","agent_id":"a1","prompt_id":"p9","hook_event_name":"StopFailure","error_type":"rate_limit"}' "$UUID")
    GW=$(world); GC=$(world); gout=""; cout=""
    for h in $entries30; do
        gout="$gout$(printf '%s' "$pl30" | sess "$GW" SESSION_CLOSE_COMPACT_RUN=1 CLAUDE_CODE_ENTRYPOINT=cli -- "$h")"
        cout="$cout$(printf '%s' "$pl30" | sess "$GC" -- "$h")"
    done
    report "0 0 0" "$(lines30 "$GW/data/turn-log.tsv") $(ls "$GW/data/sessions" | grep -c .) ${#gout}" \
        "case 30 [guard]: all eleven entries leave the turn log, the session state and the output alone under the guard"
    report 9 "$(lines30 "$GC/data/turn-log.tsv")" "case 30 [guard]: ... where the same calls without it write nine rows (the control)"
fi
}

sec_case31() {
echo "--- case 31: account lists the other config dirs' logins, for reading only ---"

if ! have jq || ! have perl; then
    skip "case 31: other config dirs' logins" "needs jq and perl"
else
    # One machine, two config dirs: the session's own (two logins) and another
    # with its own vault (one login). SESSION_PEER_CFGS names both, as a conf
    # shared by the two would, plus a directory that does not exist.
    N31=$(date +%s)
    pvent() {  # VAULT_DIR LOGIN TOKEN EXPIRES_S
        printf '{"email":"%s","login":"%s","oauthAccount":{"emailAddress":"%s"},"claudeAiOauth":{"accessToken":"%s","expiresAt":%s000}}\n' \
            "$2" "$2" "$2" "$3" "$4" > "$1/$2.json"
    }
    W31=$(world); V31="$W31/vault"; P31="$W31/other"; C31=$(curlstub)
    mkdir -p "$V31" "$P31/accounts"
    pvent "$V31" a@example.com tok-a $(( N31 + 3600 )); pvent "$V31" b@example.com tok-b $(( N31 + 3600 ))
    mklogin "$W31" a@example.com
    jq -c '{claudeAiOauth}' "$V31/a@example.com.json" > "$W31/cfg/.credentials.json"
    pvent "$P31/accounts" p@example.com tok-p $(( N31 + 3600 ))
    printf '{"oauthAccount":{"emailAddress":"p@example.com"}}\n' > "$P31/.claude.json"
    jq -c '{claudeAiOauth}' "$P31/accounts/p@example.com.json" > "$P31/.credentials.json"
    printf '{"limits":[{"kind":"weekly_all","group":"weekly","percent":50,"resets_at":"2099-01-01T00:00:00.5+00:00","scope":null},{"kind":"weekly_scoped","group":"weekly","percent":83,"resets_at":"2099-01-01T00:00:00.123456+00:00","scope":{"model":{"id":null,"display_name":"Fable"},"surface":null}}]}\n' \
        > "$C31/body.tok-p"
    PEERS31="$W31/cfg:$TMP/no-such-config-dir:$P31"
    (cd "$P31" && find . | LC_ALL=C sort; cat .credentials.json accounts/p@example.com.json) > "$TMP/other-before"
    cp "$W31/cfg/.credentials.json" "$TMP/own-creds-31"

    out=$(sess "$W31" PATH="$C31:$PATH" SESSION_ACCOUNTS_DIR="$V31" SESSION_PEER_CFGS="$PEERS31" -- account 2>&1); rc=$?
    report 0 "$rc" "case 31: account list exits 0 with other config dirs named"
    report "live -" "$(printf '%s\n' "$out" | awk '$3 == "p@example.com" { print $1, $2 }')" \
        "case 31: the other dir's login is listed, marked live there, with no row number to switch by"
    report "50% 83% now" "$(printf '%s\n' "$out" | awk '$3 == "p@example.com" { print $6, $8, $9 }')" \
        "case 31: ... with its weekly and Fable figures read from the usage endpoint"
    report yes "$(printf '%s\n' "$out" | awk -v d="$P31" 'index($0, d) { seen = 1 } $3 == "p@example.com" && seen { print "yes" }')" \
        "case 31: ... under a line naming the config dir it belongs to"
    report "1 1 1" "$(printf '%s\n' "$out" | grep -c 'a@example.com') $(printf '%s\n' "$out" | grep -c 'b@example.com') $(printf '%s\n' "$out" | grep -c 'p@example.com')" \
        "case 31: the session's own dir, named in the same setting, is not listed a second time"
    report "1 2" "$(printf '%s\n' "$out" | awk '$3 == "a@example.com" { print $2 } $2 == "b@example.com" { print $1 }' | tr '\n' ' ' | sed 's/ $//')" \
        "case 31: ... and its own logins keep their row numbers"
    report yes "$( (cd "$P31" && find . | LC_ALL=C sort; cat .credentials.json accounts/p@example.com.json) | cmp -s - "$TMP/other-before" && echo yes || echo no)" \
        "case 31: listing writes nothing in the other config dir"

    out=$( (sess "$W31" PATH="$C31:$PATH" SESSION_ACCOUNTS_DIR="$V31" SESSION_PEER_CFGS="$PEERS31" -- account use p@ >/dev/null) 2>&1 ); rc=$?
    report 1 "$rc" "case 31: account use refuses a login of another config dir"
    report yes "$(printf '%s\n' "$out" | grepq -F "$P31" && echo yes || echo no)" \
        "case 31: ... naming the config dir it is saved in"
    report yes "$(cmp -s "$TMP/own-creds-31" "$W31/cfg/.credentials.json" && (cd "$P31" && find . | LC_ALL=C sort; cat .credentials.json accounts/p@example.com.json) | cmp -s - "$TMP/other-before" && echo yes || echo no)" \
        "case 31: ... with both dirs' credentials untouched"
    # A substring that several of this dir's own logins share fails as
    # ambiguous, and that is the whole reason: nothing about the other dir.
    out=$( (sess "$W31" PATH="$C31:$PATH" SESSION_ACCOUNTS_DIR="$V31" SESSION_PEER_CFGS="$PEERS31" -- account use example >/dev/null) 2>&1 ); rc=$?
    report "1 yes no" "$rc $(printf '%s\n' "$out" | grepq 'matches 2 logins' && echo yes || echo no) $(printf '%s\n' "$out" | grepq -F "$P31" && echo yes || echo no)" \
        "case 31: an ambiguous name is refused as ambiguous, with no line about the other config dir"

    # A login saved in both dirs is asked about once, with this dir's token:
    # two fetches of one login at once would share their scratch files.
    pvent "$P31/accounts" a@example.com tok-dup $(( N31 + 3600 ))
    rm -f "$C31"/asked.*
    out=$(sess "$W31" PATH="$C31:$PATH" SESSION_ACCOUNTS_DIR="$V31" SESSION_PEER_CFGS="$PEERS31" -- account 2>&1); rc=$?
    report "0 yes no" "$rc $([ -e "$C31/asked.tok-a" ] && echo yes || echo no) $([ -e "$C31/asked.tok-dup" ] && echo yes || echo no)" \
        "case 31: a login saved in both dirs is fetched once, with this dir's own token"

    # The automatic switch ranks the session's own vault alone: both of its
    # logins spent, and a clear one in the other dir, is a hold with no target.
    WA31=$(dworld); CA31=$(curlstub); PA31="$WA31/other"; mkdir -p "$PA31/accounts"
    dlive "$WA31" a@example.com tok-a
    dvent "$WA31" a@example.com tok-a; dvent "$WA31" b@example.com tok-b
    printf '{"email":"p@example.com","login":"p@example.com","oauthAccount":{"emailAddress":"p@example.com"},"claudeAiOauth":{"accessToken":"tok-p","expiresAt":%s000}}\n' \
        "$DEXP" > "$PA31/accounts/p@example.com.json"
    dbody "$CA31" tok-a 100 10 10; dbody "$CA31" tok-b 100 10 10; dbody "$CA31" tok-p 1 1 1
    out=$(sess "$WA31" PATH="$CA31:$PATH" SESSION_ACCOUNTS_DIR="$WA31/vault" SESSION_PEER_CFGS="$PA31" \
            SESSION_NOW="$DNOW" SESSION_SWITCH_NOTIFY="" -- account auto --dry-run --trigger cap 2>&1)
    report '- no-candidate' "$(dkv to "$out") $(dkv reason "$out")" \
        "case 31: the automatic switch never moves to a login of another config dir"
    report no "$([ -e "$CA31/asked.tok-p" ] && echo yes || echo no)" \
        "case 31: ... and does not ask the usage endpoint about it"
fi
}

sec_case32() {
echo "--- case 32: --focus-mark web counts a page's time as the session's attended time ---"

if ! have jq; then
    skip "case 32: focus-mark web" "no jq"
else
    W32=$(world)
    T32=$(( DAY0 + 3600 ))
    # `time` needs a turn log to exist; this one holds a turn of another session
    printf '%s\t%s\ts\tp1\t-\t-\n%s\t%s\te\tp1\t-\t-\n' \
        $(( DAY0 + 60 )) "$UUID2" $(( DAY0 + 120 )) "$UUID2" > "$W32/data/turn-log.tsv"
    # The rows are stamped with SESSION_NOW, so each call names the second it happens at.
    web32() {  # WORLD AT EVENT CLIENT SID
        sess "$1" SESSION_NOW="$2" -- --focus-mark web "$3" "$4" "$5"
    }
    attended32() {  # WORLD SID [VAR=VAL ...] -> attended_s at noon
        local w=$1 s=$2; shift 2
        sess "$w" CLAUDE_CODE_SESSION_ID="$s" SESSION_NOW=$NOON "$@" -- time --json | jq -r '.attended_s'
    }

    web32 "$W32" "$T32" in web-1a2b3c4d "$UUID"; rc=$?
    report 0 "$rc" "case 32 [in]: exits 0"
    report "$T32.000	in	web-1a2b3c4d	-	web-1a2b3c4d	$UUID" "$(cat "$W32/data/focus-log.tsv")" \
        "case 32 [in]: one row, with the page's client name in the client and pane fields and the session id"
    web32 "$W32" $(( T32 + 30 )) act web-1a2b3c4d "$UUID"
    report "$(( T32 + 30 )).000	act	web-1a2b3c4d	-	web-1a2b3c4d	$UUID" "$(sed -n 2p "$W32/data/focus-log.tsv")" \
        "case 32 [act]: the row is an act, shaped like the in row"
    web32 "$W32" $(( T32 + 60 )) out web-1a2b3c4d "$UUID"
    report 60 "$(attended32 "$W32" "$UUID")" "case 32: in, act, out is the time between in and out"
    report 0 "$(attended32 "$W32" "$UUID2")" "case 32: ... credited to that session alone"

    # A second page on the same session, open inside the first one's span: the
    # one person is at the page they touched last, so the first page's time
    # ends where the second begins instead of both being counted.
    W32b=$(world); cp "$W32/data/turn-log.tsv" "$W32b/data/"
    web32 "$W32b" "$T32" in web-aaaa "$UUID"
    web32 "$W32b" $(( T32 + 10 )) act web-aaaa "$UUID"
    web32 "$W32b" $(( T32 + 60 )) out web-aaaa "$UUID"
    report 60 "$(attended32 "$W32b" "$UUID")" "case 32 [overlap]: one page open for 60 s attends 60 s"
    web32 "$W32b" $(( T32 + 20 )) in web-bbbb "$UUID"
    web32 "$W32b" $(( T32 + 30 )) act web-bbbb "$UUID"
    web32 "$W32b" $(( T32 + 50 )) out web-bbbb "$UUID"
    report 50 "$(attended32 "$W32b" "$UUID")" \
        "case 32 [overlap]: a second page inside it adds nothing for the overlap (20 s + 30 s, not 60 s + 30 s)"

    # An act carries the stretch on: 500 s of silence is inside the bridge, so
    # the window ends an idle tail after the act, not after the in.
    W32f=$(world); cp "$W32/data/turn-log.tsv" "$W32f/data/"
    web32 "$W32f" "$T32" in web-1a2b3c4d "$UUID"
    web32 "$W32f" $(( T32 + 500 )) act web-1a2b3c4d "$UUID"
    report 1100 "$(attended32 "$W32f" "$UUID")" "case 32 [act]: an act extends an open stretch by the idle tail"

    # One client that moves to another session says so with a fresh in, which
    # closes its span on the first; an act alone does not move it.
    W32g=$(world); cp "$W32/data/turn-log.tsv" "$W32g/data/"
    web32 "$W32g" "$T32" in web-1a2b3c4d "$UUID"
    web32 "$W32g" $(( T32 + 10 )) in web-1a2b3c4d "$UUID2"
    web32 "$W32g" $(( T32 + 30 )) out web-1a2b3c4d "$UUID2"
    report "10 20" "$(attended32 "$W32g" "$UUID") $(attended32 "$W32g" "$UUID2")" \
        "case 32 [switch]: a client's in for another session ends its time on the first and starts it on the second"

    # A page that vanished without its out: attention stops at the idle tail
    W32c=$(world); cp "$W32/data/turn-log.tsv" "$W32c/data/"
    web32 "$W32c" "$T32" in web-1a2b3c4d "$UUID"
    report 600 "$(attended32 "$W32c" "$UUID")" "case 32 [no out]: an in with nothing after it attends the idle tail, not the day"
    report 30 "$(attended32 "$W32c" "$UUID" SESSION_ATTEND_TAIL=30)" \
        "case 32 [no out]: ... which is SESSION_ATTEND_TAIL"

    # Arguments that are not a client, an event or a session id write nothing.
    W32d=$(world)
    bad32() {  # LABEL ARGS... (after `web`)
        local label=$1; shift
        out=$( (sess "$W32d" -- --focus-mark web "$@" >/dev/null) 2>&1 ); rc=$?
        report "2 0 yes" "$rc $(grep -c . "$W32d/data/focus-log.tsv" || true) $(printf '%s' "$out" | grepq 'usage: session --focus-mark web' && echo yes || echo no)" \
            "case 32 [usage]: $label exits 2 with the usage line and writes nothing"
    }
    : > "$W32d/data/focus-log.tsv"
    bad32 "an unknown event" sideways web-1 "$UUID"
    bad32 "an empty client" in "" "$UUID"
    bad32 "a client with a space" in "web 1" "$UUID"
    bad32 "a client with a slash" in web/1 "$UUID"
    bad32 "a client with a tab" in "web$(printf '\t')1" "$UUID"
    bad32 "a 33-character client" in "$(printf 'a%.0s' $(seq 33))" "$UUID"
    bad32 "a client that looks like a tmux pane id" in %14 "$UUID"
    bad32 "a session id that is no uuid" in web-1 not-a-session
    bad32 "an upper-case session id" in web-1 A0000000-0000-0000-0000-00000000000B
    bad32 "a session id one character short" in web-1 a0000000-0000-0000-0000-00000000000
    bad32 "a session id one character long" in web-1 a0000000-0000-0000-0000-00000000000b0
    bad32 "no session id" in web-1
    bad32 "nothing after web"
    bad32 "a stray extra argument" in web-1 "$UUID" extra
    web32 "$W32d" "$T32" in "$(printf 'a%.0s' $(seq 32))" "$UUID"; rc=$?
    report "0 1" "$rc $(grep -c . "$W32d/data/focus-log.tsv")" "case 32 [usage]: a 32-character client is the longest accepted"
    web32 "$W32d" "$T32" in web-1 a0000000-0000-0000-0000-00000000000b; rc=$?
    report "0 a0000000-0000-0000-0000-00000000000b" "$rc $(awk -F'\t' 'END{print $6}' "$W32d/data/focus-log.tsv")" \
        "case 32 [usage]: a session id with hex letters is accepted"

    # The verb is no tmux hook: a host without tmux still gets the row.
    W32e=$(world)
    sess "$W32e" PATH="$(minipath tmux)" SESSION_NOW="$T32" -- --focus-mark web in web-1 "$UUID" >/dev/null 2>&1; rc=$?
    report "0 1" "$rc $(grep -c . "$W32e/data/focus-log.tsv")" "case 32: without tmux, the row is still written"

    # A row that cannot be stamped or written is the caller's error to hear
    # about: the exit says so, since nobody reads this verb's stderr.
    sess "$W32e" SESSION_DATA_DIR="$TMP/no-such-data-root-32" SESSION_NOW="$T32" -- --focus-mark web in web-1 "$UUID" >/dev/null 2>&1; rc=$?
    report 1 "$rc" "case 32: a data root that is not there exits 1"
    : > "$W32e/data/focus-log.tsv"
    sess "$W32e" PATH="$(minipath perl)" -- --focus-mark web in web-1 "$UUID" >/dev/null 2>&1; rc=$?
    report "1 0" "$rc $(grep -c . "$W32e/data/focus-log.tsv" || true)" "case 32: without perl to stamp the row, exit 1 and no row"
fi
}

sec_case33() {
echo "--- case 33: attended time is one person's timeline across every client ---"

if ! have jq; then
    skip "case 33: one timeline" "no jq"
else
    UUID3=33333333-3333-3333-3333-333333333333
    T33=$(( DAY0 + 3600 ))
    MID33=$(( DAY0 + 86400 ))
    NOW33=$(( DAY0 + 3 * 86400 ))   # past both days of the midnight case
    w33() {  # -> a world with an empty focus log; `time` wants a turn log to exist
        local w; w=$(world)
        printf '%s\t%s\ts\tp1\t-\t-\n%s\t%s\te\tp1\t-\t-\n' \
            $(( DAY0 + 60 )) "$UUID2" $(( DAY0 + 120 )) "$UUID2" > "$w/data/turn-log.tsv"
        : > "$w/data/focus-log.tsv"
        printf '%s\n' "$w"
    }
    f33() {  # WORLD OFFSET EVENT CLIENT PANE SID — one focus row at T33+OFFSET
        printf '%s.000\t%s\t%s\tvsc-x\t%s\t%s\n' $(( T33 + $2 )) "$3" "$4" "$5" "$6" >> "$1/data/focus-log.tsv"
    }
    # Spans as "<first char of the session id>:<start>..<end>" in seconds from an
    # origin, in the order printed, so each case reads as the picture it checks.
    rel33() {  # ORIGIN, spans on stdin
        awk -F'\t' -v t0="$1" '{ printf "%s%s:%g..%g", (NR>1?" ":""), substr($1,1,1), $2-t0, $3-t0 }'
    }
    spans33() {  # WORLD [VAR=VAL ...] -- [time args] -> the raw spans
        local w=$1; shift
        sess "$w" SESSION_NOW=$NOON SESSION_ATTEND_GRACE=300 SESSION_ATTEND_TAIL=10 "$@"
    }
    s33() { local w=$1; shift; spans33 "$w" "$@" -- time --spans | rel33 "$T33"; }
    # "sum union": the seconds the spans add up to and the seconds they cover.
    # They are equal exactly when no instant is credited twice.
    su33() {
        local w=$1; shift
        spans33 "$w" "$@" -- time --spans | LC_ALL=C sort -t$'\t' -k2,2n | awk -F'\t' '
            { sum += $3 - $2; if (!n) { cs = $2; ce = $3; n = 1 }
              else if ($2 > ce) { u += ce - cs; cs = $2; ce = $3 } else if ($3 > ce) ce = $3 }
            END { if (n) u += ce - cs; printf "%g %g", sum, u }'
    }

    # Two tabs, moving between them every 40 s for ten minutes: the time after
    # each interaction is time with that session's output, up to the other tab's
    # next interaction, so the minutes are one unbroken stretch: 600 s of
    # switching and the tail after the last interaction.
    W=$(w33)
    f33 "$W" 0 in /dev/pts/1 %1 "$UUID"
    for k in $(seq 1 15); do
        if [ $(( k % 2 )) = 1 ]; then f33 "$W" $(( k * 40 )) in /dev/pts/2 %2 "$UUID2"
        else f33 "$W" $(( k * 40 )) act /dev/pts/1 %1 "$UUID"; fi
    done
    f33 "$W" 600 act /dev/pts/2 %2 "$UUID2"
    out=$(s33 "$W")
    report "1:0..40 9:40..80 1:80..120 9:120..160" "$(printf '%s' "$out" | cut -d' ' -f1-4)" \
        "case 33 [alternate]: a tab is credited until the other tab's next interaction"
    report "9:600..610" "$(printf '%s' "$out" | awk '{print $NF}')" \
        "case 33 [alternate]: the last interaction is followed by the tail"
    report "610 610" "$(su33 "$W")" "case 33 [alternate]: ten minutes of switching are one continuous 610 s"
    # The sessions' columns add up to the wall-clock row, which they never did
    # while each tab was credited by itself.
    out=$(sess "$W" SESSION_NOW=$NOON SESSION_ATTEND_GRACE=300 SESSION_ATTEND_TAIL=10 -- time --all)
    report "5m20s 4m50s 10m10s" "$(printf '%s\n' "$out" | awk '/^  11111111 /{a=$5} /^  99999999 /{b=$5} /^  you /{c=$2} END{print a, b, c}')" \
        "case 33 [alternate]: time --all's attend column adds up to its wall-clock row"

    # The bridge is inclusive: a pause of exactly the bridge is one stretch, one
    # second more is two.
    W=$(w33)
    f33 "$W" 0 act /dev/pts/1 %1 "$UUID"; f33 "$W" 300 act /dev/pts/2 %2 "$UUID2"
    report "1:0..300 9:300..310" "$(s33 "$W")" "case 33 [bridge]: a pause of exactly the bridge is one stretch"
    W=$(w33)
    f33 "$W" 0 act /dev/pts/1 %1 "$UUID"; f33 "$W" 301 act /dev/pts/2 %2 "$UUID2"
    report "1:0..10 9:301..311" "$(s33 "$W")" "case 33 [bridge]: one second more and the first gets only the tail"

    # Leaving the terminal for a browser is no break: a focus-out is ignored
    # inside a stretch, whether the person comes back on another tab or on the
    # same one.
    W=$(w33)
    f33 "$W" 0 in /dev/pts/1 %1 "$UUID"; f33 "$W" 20 act /dev/pts/1 %1 "$UUID"; f33 "$W" 30 out /dev/pts/1 %1 "$UUID"
    f33 "$W" 100 act /dev/pts/2 %2 "$UUID2"
    report "1:0..100 9:100..110" "$(s33 "$W")" \
        "case 33 [focus-out]: a focus-out then input elsewhere within the bridge does not cut the first tab short"
    W=$(w33)
    f33 "$W" 0 in /dev/pts/1 %1 "$UUID"; f33 "$W" 20 act /dev/pts/1 %1 "$UUID"; f33 "$W" 30 out /dev/pts/1 %1 "$UUID"
    f33 "$W" 200 in /dev/pts/1 %1 "$UUID"
    report "1:0..210" "$(s33 "$W")" "case 33 [focus-out]: leaving and returning to the same tab within the bridge is bridged"

    # After the last interaction the tail runs, and a focus-out of the tab it
    # was made in cuts it short: nobody is looking at that tab's output any
    # more. Another tab's focus-out says nothing about this one.
    W=$(w33)
    f33 "$W" 0 act /dev/pts/1 %1 "$UUID"
    report "1:0..10" "$(s33 "$W")" "case 33 [tail]: a lone interaction is followed by the tail"
    report "1:0..25" "$(s33 "$W" SESSION_ATTEND_TAIL=25)" "case 33 [tail]: ... which is SESSION_ATTEND_TAIL"
    W=$(w33)
    f33 "$W" 0 act /dev/pts/1 %1 "$UUID"; f33 "$W" 4 out /dev/pts/1 %1 "$UUID"
    report "1:0..4" "$(s33 "$W")" "case 33 [tail]: a focus-out after the last interaction ends the tail there"
    W=$(w33)
    f33 "$W" 0 act /dev/pts/1 %1 "$UUID"; f33 "$W" 4 out /dev/pts/2 %2 "$UUID2"
    report "1:0..10" "$(s33 "$W")" "case 33 [tail]: ... but only the focus-out of the tab the interaction was made in"
    # A tail longer than the bridge never runs into the next stretch.
    W=$(w33)
    f33 "$W" 0 act /dev/pts/1 %1 "$UUID"; f33 "$W" 50 act /dev/pts/2 %2 "$UUID2"
    report "1:0..50 9:50..150" "$(s33 "$W" SESSION_ATTEND_GRACE=5 SESSION_ATTEND_TAIL=100)" \
        "case 33 [tail]: a tail longer than the bridge stops at the next interaction"
    report "150 150" "$(su33 "$W" SESSION_ATTEND_GRACE=5 SESSION_ATTEND_TAIL=100)" \
        "case 33 [tail]: ... so the sessions' time adds up to the time covered"
    # The bridge and the tail also come as flags, which win over the environment.
    report "1:0..50 9:50..150" "$(spans33 "$W" SESSION_ATTEND_GRACE=600 SESSION_ATTEND_TAIL=600 -- time --spans --bridge 5 --tail 100 | rel33 "$T33")" \
        "case 33 [tail]: --bridge and --tail set the same two figures"
    # With the tail equal to the bridge each interaction gets the gap to the
    # next one, at most the bridge: one idle cap on the person's timeline.
    report "1:0..5 9:50..55" "$(s33 "$W" SESSION_ATTEND_GRACE=5 SESSION_ATTEND_TAIL=5)" \
        "case 33 [tail]: with the tail equal to the bridge each interaction gets at most the bridge"

    # An interaction whose session cannot be told (no id, no earlier stamp for
    # its pane, no live pane map) is still the person acting: it joins the
    # stretch, and the time credited to it belongs to no session.
    W=$(w33)
    f33 "$W" 0 act /dev/pts/1 %1 "$UUID"; f33 "$W" 100 act /dev/pts/2 %9 -; f33 "$W" 200 act /dev/pts/3 %3 "$UUID3"
    report "1:0..100 3:200..210" "$(s33 "$W")" \
        "case 33 [unresolved]: an interaction with no session continues the stretch and is credited to none"
    W=$(w33)
    f33 "$W" 0 act /dev/pts/2 %9 "$UUID2"; f33 "$W" 100 act /dev/pts/2 %9 -
    report "9:0..110" "$(s33 "$W")" "case 33 [unresolved]: an unstamped row takes the id its pane last showed"
    W=$(w33)
    printf '%s' "$UUID3" > "$W/data/panes/8"
    f33 "$W" 0 act /dev/pts/2 %8 -
    report "3:0..10" "$(s33 "$W")" "case 33 [unresolved]: ... and failing that the live pane map's"

    # A phone-style client that only ever logs acts (no focus flanks) is on the
    # same timeline as the terminals.
    W=$(w33)
    f33 "$W" 0 in /dev/pts/1 %1 "$UUID"
    f33 "$W" 60 act phone-1 phone-1 "$UUID2"
    f33 "$W" 120 act /dev/pts/1 %1 "$UUID"
    report "1:0..60 9:60..120 1:120..130" "$(s33 "$W")" "case 33 [phone]: acts of a client with no focus rows join the timeline"
    report "130 130" "$(su33 "$W")" "case 33 [phone]: ... without crediting any instant twice"

    # Clients interacting in the same second credit no instant twice.
    W=$(w33)
    f33 "$W" 0 act /dev/pts/1 %1 "$UUID"; f33 "$W" 0 act /dev/pts/2 %2 "$UUID2"; f33 "$W" 0 act phone-1 phone-1 "$UUID3"
    f33 "$W" 30 act /dev/pts/1 %1 "$UUID"; f33 "$W" 30 act /dev/pts/2 %2 "$UUID2"
    out=$(su33 "$W")
    report yes "$([ "${out% *}" = "${out#* }" ] && echo yes || echo no)" \
        "case 33 [overlap]: interactions in the same second credit no instant twice (sum union: $out)"

    # A day's figure does not depend on how it was asked for. A stretch across
    # midnight is credited to the day on either side of it; --from/--to prints
    # what each --date prints.
    W=$(w33)
    printf '%s.000\tin\t/dev/pts/1\tvsc-x\t%%1\t%s\n%s.000\tact\t/dev/pts/2\tvsc-x\t%%2\t%s\n%s.000\tact\t/dev/pts/2\tvsc-x\t%%2\t%s\n%s.000\tact\t/dev/pts/1\tvsc-x\t%%1\t%s\n' \
        $(( MID33 - 100 )) "$UUID" $(( MID33 - 20 )) "$UUID2" $(( MID33 + 100 )) "$UUID2" $(( MID33 + 5000 )) "$UUID" \
        >> "$W/data/focus-log.tsv"
    d1=$(fmt_epoch "$DAY0" %F); d2=$(fmt_epoch "$MID33" %F)
    day1=$(spans33 "$W" SESSION_NOW=$NOW33 -- time --spans --date "$d1" | rel33 "$MID33")
    day2=$(spans33 "$W" SESSION_NOW=$NOW33 -- time --spans --date "$d2" | rel33 "$MID33")
    rng=$(spans33 "$W" SESSION_NOW=$NOW33 -- time --spans --from "$d1" --to "$d2" | rel33 "$MID33")
    report "1:-100..-20 9:-20..0" "$day1" "case 33 [midnight]: the day before gets the stretch up to midnight"
    report "9:0..110 1:5000..5010" "$day2" "case 33 [midnight]: the day after gets the rest of it, credited to the same session"
    report "$day1 $day2" "$rng" "case 33 [midnight]: --from/--to prints the spans of each --date"
    # The tail reaches into the next day too, and the rows a day reads reach as
    # far back as the longer of the tail and the bridge.
    W=$(w33)
    printf '%s.000\tact\t/dev/pts/1\tvsc-x\t%%1\t%s\n' $(( MID33 - 30 )) "$UUID" >> "$W/data/focus-log.tsv"
    tl="SESSION_ATTEND_GRACE=5 SESSION_ATTEND_TAIL=100 SESSION_NOW=$NOW33"
    day1=$(spans33 "$W" $tl -- time --spans --date "$d1" | rel33 "$MID33")
    day2=$(spans33 "$W" $tl -- time --spans --date "$d2" | rel33 "$MID33")
    rng=$(spans33 "$W" $tl -- time --spans --from "$d1" --to "$d2" | rel33 "$MID33")
    report "1:-30..0 1:0..70" "$day1 $day2" "case 33 [midnight]: a tail longer than the bridge is split at midnight"
    report "$day1 $day2" "$rng" "case 33 [midnight]: ... and --from/--to prints the same"

    # A row with no session id takes the id its pane showed last, however many
    # days back that was: in a --date run and in a range, whose per-day chunks
    # carry the pane map they start from, across a day with no rows at all.
    W=$(w33)
    DAY3=$(( DAY0 + 2 * 86400 ))
    printf '%s.000\tact\t/dev/pts/1\tvsc-x\t%%1\t%s\n%s.000\tact\t/dev/pts/1\tvsc-x\t%%1\t-\n' \
        $(( DAY0 + 3600 )) "$UUID" $(( DAY3 + 3600 )) >> "$W/data/focus-log.tsv"
    d3=$(fmt_epoch "$DAY3" %F)
    one=$(spans33 "$W" SESSION_NOW=$NOW33 -- time --spans --date "$d3" | rel33 "$DAY3")
    rng=$(spans33 "$W" SESSION_NOW=$NOW33 -- time --spans --from "$d1" --to "$d3" | rel33 "$DAY3")
    report "1:3600..3610" "$one" "case 33 [pane map]: a row with no id takes the id its pane showed days before"
    report "1:-169200..-169190 $one" "$rng" "case 33 [pane map]: ... and a range does the same across a day with no rows"
    out=$(spans33 "$W" SESSION_NOW=$NOW33 -- time --from "$d1" --to "$d3")
    report "0:00:00 0:00:20" "$(printf '%s\n' "$out" | awk '$1==d2 {a=$3} $1=="total" {b=$2} END {print a, b}' d2="$d2")" \
        "case 33 [range]: the per-day table prints an empty day as zero and totals the days"
fi
}

sec_case34() {
echo "--- case 34: session autocompact switches automatic compaction off for one session ---"

# The marker is an empty file, <config dir>/.session-compact-off/<session id>,
# which the PreCompact gate, the close compaction, the status line and the
# plugin's compaction ahead of a switch each look for.
W34=$(world)
M34="$W34/cfg/.session-compact-off"
rows34() { grep -c . "$W34/data/turn-log.tsv" || true; }

: > "$W34/data/turn-log.tsv"
out=$(sess "$W34" -- autocompact 2>&1); rc=$?
report "0 absent" "$rc $([ -e "$M34/$UUID" ] && echo present || echo absent)" "case 34 [state]: bare, it only reports, and writes nothing"
report yes "$(case "$out" in *'is on for this session'*) echo yes ;; *) echo no ;; esac)" "case 34 [state]: ... that automatic compaction is on"
report 0 "$(rows34)" "case 34 [state]: ... and logs nothing"

: > "$W34/data/turn-log.tsv"
out=$(sess "$W34" -- autocompact off 2>"$W34/err"); rc=$?
report "0 present" "$rc $([ -e "$M34/$UUID" ] && echo present || echo absent)" "case 34 [off]: off exits 0 and writes the marker, named by the session id"
report 0 "$(wc -c < "$M34/$UUID" | tr -d ' ')" "case 34 [off]: ... an empty file"
report "off for this session only" "$(printf '%s' "$out" | grep -o 'off for this session only')" "case 34 [off]: ... saying what is now true"
report yes "$(case "$out" in *'session autocompact on'*) echo yes ;; *) echo no ;; esac)" "case 34 [off]: ... and how to turn it back on"
report "h	off	-" "$(awk -F'\t' 'END{print $3 "\t" $5 "\t" $4}' "$W34/data/turn-log.tsv")" "case 34 [off]: ... and logs one h row, detail off, prompt id -"
report "$UUID 6 1" "$(awk -F'\t' 'END{print $2, NF, NR}' "$W34/data/turn-log.tsv")" "case 34 [off]: ... for this session, in six columns"
report "700" "$(stat -c %a "$M34" 2>/dev/null || stat -f %Lp "$M34")" "case 34 [off]: ... in a folder only this user reads"
out=$(sess "$W34" -- autocompact 2>&1)
report yes "$(case "$out" in *'is off for this session'*'session autocompact on'*) echo yes ;; *) echo no ;; esac)" "case 34 [state]: bare after off says it is off, and how to turn it on"
report "1" "$(rows34)" "case 34 [state]: ... without another row"
sess "$W34" -- autocompact off >/dev/null 2>&1; rc=$?
report "0 present" "$rc $([ -e "$M34/$UUID" ] && echo present || echo absent)" "case 34 [off]: off twice is fine"

# Another session's marker is its own.
sess "$W34" -- autocompact off --sid "$UUID2" >/dev/null 2>&1
report "present present" "$([ -e "$M34/$UUID2" ] && echo present || echo absent) $([ -e "$M34/$UUID" ] && echo present || echo absent)" "case 34 [sid]: --sid names another session's marker"
report "$UUID2" "$(awk -F'\t' 'END{print $2}' "$W34/data/turn-log.tsv")" "case 34 [sid]: ... and its row"
out=$(sess "$W34" CLAUDE_CODE_SESSION_ID=a0000000-0000-0000-0000-000000000003 -- autocompact --sid "$UUID2" 2>&1)
report yes "$(case "$out" in *'is off for this session'*) echo yes ;; *) echo no ;; esac)" "case 34 [sid]: --sid beats the environment's session"
sess "$W34" -- autocompact --sid a0000000-0000-0000-0000-000000000004 off >/dev/null 2>&1; rc=$?
report "0 present" "$rc $([ -e "$M34/a0000000-0000-0000-0000-000000000004" ] && echo present || echo absent)" "case 34 [sid]: ... and so does it written before the word"

: > "$W34/data/turn-log.tsv"
out=$(sess "$W34" -- autocompact on 2>&1); rc=$?
report "0 absent" "$rc $([ -e "$M34/$UUID" ] && echo present || echo absent)" "case 34 [on]: on exits 0 and removes the marker"
report yes "$(case "$out" in *'on for this session'*) echo yes ;; *) echo no ;; esac)" "case 34 [on]: ... saying so"
report "h	on	-" "$(awk -F'\t' 'END{print $3 "\t" $5 "\t" $4}' "$W34/data/turn-log.tsv")" "case 34 [on]: ... with an h row, detail on"
report present "$([ -e "$M34/$UUID2" ] && echo present || echo absent)" "case 34 [on]: ... leaving another session's marker"
sess "$W34" -- autocompact on >/dev/null 2>&1; rc=$?
report 0 "$rc" "case 34 [on]: on with no marker is fine"
# A marker that cannot be removed is not turned on, whatever the message says.
sess "$W34" -- autocompact off >/dev/null 2>&1; chmod 500 "$M34"
out=$(sess "$W34" -- autocompact on 2>/dev/null); rc=$?
chmod 700 "$M34"
report "1 present []" "$rc $([ -e "$M34/$UUID" ] && echo present || echo absent) [$out]" "case 34 [on]: a marker that cannot be removed exits 1 and does not say it is on"
sess "$W34" -- autocompact on >/dev/null 2>&1

# Without a data root the row cannot be written, and the switch still is.
W34b=$(world); rm -rf "$W34b/data"
sess "$W34b" -- autocompact off >/dev/null 2>&1; rc=$?
report "0 present absent" "$rc $([ -e "$W34b/cfg/.session-compact-off/$UUID" ] && echo present || echo absent) $([ -e "$W34b/data" ] && echo present || echo absent)" "case 34 [off]: with no data root the marker is written and no root is made for a row"

# The PreCompact entry is what makes it hold anything, and the status line's
# figures are what let it release at the full window.
if have jq; then
    W34c=$(world)
    mkdir -p "$W34c/data/sessions"; printf '400000 1000000 367000\n' > "$W34c/data/sessions/$UUID.ctx"
    sess "$W34c" -- autocompact off >/dev/null 2>"$W34c/err"; rc=$?
    report "0 present" "$rc $([ -e "$W34c/cfg/.session-compact-off/$UUID" ] && echo present || echo absent)" "case 34 [warn]: with no settings.json it still switches off and exits 0"
    report yes "$(grep -q 'PreCompact' "$W34c/err" && grep -q -- '--compact-gate' "$W34c/err" && echo yes || echo no)" "case 34 [warn]: ... and says on stderr that no PreCompact --compact-gate entry is wired"
    printf '{"hooks":{"PreCompact":[{"hooks":[{"type":"command","command":"bash /x/session --compact-gate || true","timeout":2}]}]}}\n' > "$W34c/cfg/settings.json"
    sess "$W34c" -- autocompact off >/dev/null 2>"$W34c/err"; rc=$?
    report "0 empty" "$rc $([ -s "$W34c/err" ] && echo 'not empty' || echo empty)" "case 34 [warn]: with the PreCompact --compact-gate entry wired, none"
    printf '{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"bash /x/session --turn-end || true"}]}]}}\n' > "$W34c/cfg/settings.json"
    sess "$W34c" -- autocompact off >/dev/null 2>"$W34c/err"; rc=$?
    report "0 present" "$rc $([ -e "$W34c/cfg/.session-compact-off/$UUID" ] && echo present || echo absent)" "case 34 [warn]: without the entry it still switches off and exits 0"
    report yes "$(grep -q 'PreCompact' "$W34c/err" && grep -q -- '--compact-gate' "$W34c/err" && echo yes || echo no)" "case 34 [warn]: ... and says on stderr that no PreCompact --compact-gate entry is wired"
    rm -f "$W34c/err"; printf 'not json' > "$W34c/cfg/settings.json"
    sess "$W34c" -- autocompact off >/dev/null 2>"$W34c/err"; rc=$?
    report "0 empty" "$rc $([ -s "$W34c/err" ] && echo 'not empty' || echo empty)" "case 34 [warn]: a settings.json that cannot be read says nothing"
    printf '{"hooks":{"Stop":[]}}\n' > "$W34c/cfg/settings.json"
    out=$(sess "$W34c" -- autocompact on 2>&1 >/dev/null)
    report "" "$out" "case 34 [warn]: turning it on warns of nothing"

    W34d=$(world)
    printf '{"hooks":{"PreCompact":[{"hooks":[{"type":"command","command":"bash /x/session --compact-gate || true"}]}]}}\n' > "$W34d/cfg/settings.json"
    sess "$W34d" -- autocompact off >/dev/null 2>"$W34d/err"; rc=$?
    report "0 present" "$rc $([ -e "$W34d/cfg/.session-compact-off/$UUID" ] && echo present || echo absent)" "case 34 [ctx]: with no published figures it still switches off and exits 0"
    report yes "$(grep -q "sessions/$UUID.ctx" "$W34d/err" && grep -q 'any size' "$W34d/err" && echo yes || echo no)" \
        "case 34 [ctx]: ... and says on stderr that the hold then cannot tell when the window is full"
    sess "$W34d" -- autocompact off --sid "$UUID2" >/dev/null 2>"$W34d/err"
    report yes "$(grep -q "sessions/$UUID2.ctx" "$W34d/err" && echo yes || echo no)" "case 34 [ctx]: ... naming the session it was asked about"
    mkdir -p "$W34d/data/sessions"; printf '400000 1000000 367000\n' > "$W34d/data/sessions/$UUID2.ctx"
    sess "$W34d" -- autocompact off --sid "$UUID2" >/dev/null 2>"$W34d/err"
    report "empty" "$([ -s "$W34d/err" ] && echo 'not empty' || echo empty)" "case 34 [ctx]: with that session's figures published, nothing is said"
fi

# What is not a session, or not a command.
bad34() {  # LABEL ARGS...
    local label=$1; shift
    out=$(sess "$W34" -- autocompact "$@" 2>&1 >/dev/null); rc=$?
    report "2 yes" "$rc $(case "$out" in *'Usage: session autocompact'*) echo yes ;; *) echo no ;; esac)" "case 34 [usage]: $label exits 2 with the usage"
}
bad34 "an unknown word" sometimes
bad34 "a second state" off on
bad34 "--sid with no id" off --sid
bad34 "an unknown option" off --force
ls "$M34" > "$W34/before"
for id in "../x" "a/b" "a b" "x;y" ""; do
    out=$(sess "$W34" -- autocompact off --sid "$id" 2>&1 >/dev/null); rc=$?
    report "2 yes" "$rc $(case "$out" in *"not a session id"*) echo yes ;; *) echo no ;; esac)" "case 34 [sid]: '$id' is refused as a session id"
done
report "$(cat "$W34/before")" "$(ls "$M34")" "case 34 [sid]: ... and nothing is written for it"
report 0 "$(sess "$W34" -- autocompact -h >/dev/null 2>&1; echo $?)" "case 34 [usage]: -h exits 0"

# With no session id to be had (nothing in the environment, and no Claude Code
# among the ancestors, which a detached process has not), it says so.
if have perl && [ -d /proc/self ]; then
    W34d=$(world)
    rm -f "$W34d/out" "$W34d/rc"
    perl -e 'use POSIX; defined(my $p = fork) or exit 1; exit if $p; POSIX::setsid(); exec @ARGV' \
        env -i PATH="$PATH" HOME="$FH" CLAUDE_CONFIG_DIR="$W34d/cfg" SESSION_DATA_DIR="$W34d/data" \
        bash -c 'bash "$0" autocompact off >"$1/out" 2>&1 </dev/null; echo $? > "$1/rc"' "$BIN" "$W34d"
    i=0; while [ ! -s "$W34d/rc" ] && [ "$i" -lt 100 ]; do sleep 0.1; i=$(( i + 1 )); done
    report "1 yes absent" "$(cat "$W34d/rc") $(grep -q 'not inside a Claude Code session' "$W34d/out" && echo yes || echo no) $([ -d "$W34d/cfg/.session-compact-off" ] && echo present || echo absent)" \
        "case 34 [sid]: outside any session, it says so, exits 1 and writes nothing"
else
    skip "case 34 [sid]: outside any session" "no perl or /proc"
fi
}

sec_case35() {
echo "--- case 35: the context fill is this session's tokens over its model's window ---"

if ! have jq; then
    skip "case 35: context fill" "no jq"
else
    # A login cache written before the status line stopped storing the context
    # window says 100 here (context_fill says why such a figure is wrong); the
    # overview must not read it.
    W35=$(world)
    mklogin "$W35" me@example.com
    NOW35=$(date +%s)
    mkcache "$W35" me@example.com 10 10 $(( NOW35 + 600 )) $(( NOW35 + 6000 ))
    jq -c '.context_window.used_percentage = 100' "$W35/data/last-status.me@example.com.json" > "$W35/c.tmp" \
        && mv "$W35/c.tmp" "$W35/data/last-status.me@example.com.json"
    # The context line less its label and bar.
    ctx35() { sess "$W35" "$@" | awk '/^  context / {$1 = ""; $2 = ""; sub(/^ +/, ""); print}'; }

    printf '679264 1000000 367000\n' > "$W35/data/sessions/$UUID.ctx"
    printf '221106 1000000 367000\n' > "$W35/data/sessions/$UUID2.ctx"
    report "68% 679k of 1M tokens (this session)" "$(ctx35 --)" \
        "case 35: the overview reads this session's tokens over its window, not the login's cache"
    report 68 "$(sess "$W35" -- --json | jq -r '.context_pct')" "case 35: ... and so does --json"
    report "22% 221k of 1M tokens (this session)" "$(ctx35 CLAUDE_CODE_SESSION_ID="$UUID2" --)" \
        "case 35: another session reads its own figure"

    printf '150000 200000 167000\n' > "$W35/data/sessions/$UUID.ctx"
    report "75% 150k of 200k tokens (this session)" "$(ctx35 --)" \
        "case 35: a 200,000 window is the denominator on a model that has one"

    # No figure of its own yet (no render), or one with no window: unknown, never
    # the cache's figure.
    rm -f "$W35/data/sessions/$UUID.ctx"
    report "n/a (no request measured for this session yet)" "$(ctx35 --)" \
        "case 35: with no figure of its own, the overview says it does not know"
    report null "$(sess "$W35" -- --json | jq -r '.context_pct')" "case 35: ... and --json says null"
    printf '57785 0 -\n' > "$W35/data/sessions/$UUID.ctx"
    report "n/a (no request measured for this session yet)" "$(ctx35 --)" \
        "case 35: ... and so with no window in its figure"
    # Right after a compaction, and before the first request, the payload carries
    # no usage and the status line publishes 0 tokens: unknown, not an empty context.
    printf '0 1000000 367000\n' > "$W35/data/sessions/$UUID.ctx"
    report "n/a (no request measured for this session yet)" "$(ctx35 --)" \
        "case 35: ... and so with no tokens in its figure (a compaction just ran)"
    report null "$(sess "$W35" -- --json | jq -r '.context_pct')" "case 35: ... and --json says null"

    # Outside any session there is no "this session" to report: no id in the
    # environment, and no Claude Code among the ancestors of a detached process.
    if have perl && [ -d /proc/self ]; then
        rm -f "$W35/out" "$W35/rc"
        perl -e 'use POSIX; defined(my $p = fork) or exit 1; exit if $p; POSIX::setsid(); exec @ARGV' \
            env -i PATH="$PATH" HOME="$FH" TZ=UTC CLAUDE_CONFIG_DIR="$W35/cfg" SESSION_DATA_DIR="$W35/data" \
            SESSION_ACCOUNTS_DIR="$W35/cfg/accounts" \
            bash -c 'bash "$0" >"$1/out" 2>&1 </dev/null; echo $? > "$1/rc"' "$BIN" "$W35"
        i=0; while [ ! -s "$W35/rc" ] && [ "$i" -lt 100 ]; do sleep 0.1; i=$(( i + 1 )); done
        report "0 n/a (not run inside a session)" \
            "$(cat "$W35/rc") $(awk '/^  context / {$1 = ""; $2 = ""; sub(/^ +/, ""); print}' "$W35/out")" \
            "case 35: outside any session, the overview says there is no session to read"
    else
        skip "case 35: outside any session" "no perl or /proc"
    fi
fi
}

run_sections

echo
echo "$pass passed, $fail failed, $skipped skipped"
[ "$fail" -eq 0 ]
