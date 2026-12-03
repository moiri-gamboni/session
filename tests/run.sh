#!/usr/bin/env bash
# Runs every session suite: bash tests/run.sh [--serial]
#
# Each *.test.sh beside this runner, with this machine's bash and tools, then a
# summary. The suites run side by side, after plugin.test.sh has run alone: the
# engine it runs times each test out after five seconds of real time, which the
# other suites' load stretches past. Each suite's full output is printed
# unmixed, the suites in alphabetical order. The session, statusline and
# install suites also run their own sections side by side (tests/sections.sh:
# SESSION_TEST_JOBS bounds how many, default twice the number of CPUs).
# --serial runs the suites one after another, each printed as it runs, and
# their sections in file order. Exit status is non-zero if any suite fails.
# That the shipped scripts stay bash 3.2 clean is checked by case 1's lint in
# session.test.sh, not by running a second shell.
set -uo pipefail

serial=0
case "${1:-}" in
    '') ;;
    --serial) serial=1 ;;
    -h|--help) sed -n '2,14p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "run.sh: unknown option $1 (try --help)" >&2; exit 2 ;;
esac

SUITE_DIR=$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)

suites=""
for s in "$SUITE_DIR"/*.test.sh; do
    [ -f "$s" ] && suites="$suites ${s##*/}"
done
[ -n "$suites" ] || { echo "run.sh: no *.test.sh beside this runner" >&2; exit 2; }

failed=0
summary=""
TMPOUT=$(mktemp -d)
trap 'rm -rf "$TMPOUT"' EXIT

# One suite's result: its summary line, then the table row.
report_suite() {  # suite rc
    local suite=$1 rc=$2 line
    line=$(grep -E '^[0-9]+ passed, [0-9]+ failed' "$TMPOUT/$suite" | sed -n '$p')
    [ -n "$line" ] || line="no summary line — the suite died early"
    if [ "$rc" = 0 ]; then
        summary="$summary$(printf '  %-22s ok    %s' "$suite" "$line")
"
    else
        failed=$((failed + 1))
        summary="$summary$(printf '  %-22s FAIL  (exit %s) %s' "$suite" "$rc" "$line")
"
    fi
}

if [ "$serial" = 1 ]; then
    export SESSION_TEST_JOBS=1
    for suite in $suites; do
        echo "===== $suite ($(bash --version | sed -n '1p')) ====="
        bash "$SUITE_DIR/$suite" 2>&1 | tee "$TMPOUT/$suite"
        report_suite "$suite" "${PIPESTATUS[0]}"
        echo
    done
else
    # Each suite is a job of its own process group, so an interrupt can stop
    # what it started: the suite's own handler takes its sections down in turn.
    pids=""
    abort() {
        local p
        for p in $pids; do kill -TERM -- "-$p"; done
        wait
        exit 130
    }
    set -m
    trap abort INT TERM HUP
    alone=plugin.test.sh
    alone_rc=0
    if [ -f "$SUITE_DIR/$alone" ]; then
        bash "$SUITE_DIR/$alone" > "$TMPOUT/$alone" 2>&1 < /dev/null &
        pids=$!
        wait "$pids"
        alone_rc=$?
        pids=""
    fi
    for suite in $suites; do
        [ "$suite" = "$alone" ] && continue
        bash "$SUITE_DIR/$suite" > "$TMPOUT/$suite" 2>&1 < /dev/null &
        pids="$pids $!"
    done
    set +m
    set -- $pids
    for suite in $suites; do
        if [ "$suite" = "$alone" ]; then
            rc=$alone_rc
        else
            wait "$1"
            rc=$?
            shift
        fi
        echo "===== $suite ($(bash --version | sed -n '1p')) ====="
        cat "$TMPOUT/$suite"
        report_suite "$suite" "$rc"
        echo
    done
    trap - INT TERM HUP
fi

echo "===== summary ====="
printf '%s' "$summary"
if [ "$failed" -eq 0 ]; then
    echo "  all suites passed"
else
    echo "  $failed suite(s) failed"
fi
[ "$failed" -eq 0 ]
