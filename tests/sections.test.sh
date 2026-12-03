#!/usr/bin/env bash
# Suite for the section driver the other suites run their cases through: bash tests/sections.test.sh
#
# Small suites are built here and run through tests/sections.sh, side by side
# and in file order, and what the real suites rely on is pinned: the output in
# file order whatever order the sections finish in, the counters summed, a
# section that ends before its last line or is killed counted as a failure,
# the setup and cleanup a suite gives its sections, a serial_ section running
# alone and first, a section the driver cannot see refused rather than left
# out, and an interrupt taking every section, and what it started, down with it.
set -uo pipefail

SUITE=$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
DRIVER=${SECTIONS_SH:-$SUITE/sections.sh}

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

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

# Runs a command for at most TENTHS tenths of a second, then kills it: a driver
# that loops or waits for ever is a failure here, not a hung run. Its status, or
# 124 when it had to be killed.
bounded() {  # TENTHS COMMAND...
    local t=$1 n=0 pid; shift
    "$@" > /dev/null 2>&1 &
    pid=$!
    while [ -n "$(jobs -r -p)" ] && [ "$n" -lt "$t" ]; do sleep 0.1; n=$((n + 1)); done
    if [ -n "$(jobs -r -p)" ]; then kill -9 "$pid"; wait "$pid"; return 124; fi
    wait "$pid"
}

# A suite of its own, as the real ones are: the counters and report/skip first,
# then the sections read from stdin, then run_sections and the closing line.
mksuite() {  # FILE, with the sections on stdin
    local f=$1; shift
    {
        cat <<'HEAD'
#!/usr/bin/env bash
set -uo pipefail
pass=0; fail=0; skipped=0
report() { if [ "$2" = "$1" ]; then pass=$((pass + 1)); printf 'ok    %s\n' "$3"; else fail=$((fail + 1)); printf 'FAIL  want=[%s] got=[%s]  %s\n' "$1" "$2" "$3"; fi; }
skip() { skipped=$((skipped + 1)); printf 'skip  %s (%s)\n' "$1" "$2"; }
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
HEAD
        echo ". '$DRIVER'"
        cat
        cat <<'TAIL'
run_sections
echo "$pass passed, $fail failed, $skipped skipped"
[ "$fail" -eq 0 ]
TAIL
    } > "$f"
}

# The first section is the slowest, so a driver that printed in finishing order
# would print it last. One check fails, one section skips, one dies midway.
mksuite "$TMP/mixed.sh" <<'EOF'
sec_slow() {
    sleep 1
    report 1 1 "slow, first in the file"
    skip "slow skip" "no reason"
}
sec_wrong() {
    report 1 2 "wrong on purpose"
}
sec_fast() {
    report 1 1 "fast"
}
sec_dies() {
    report 1 1 "before dying"
    exit 3
}
EOF

SESSION_TEST_JOBS=1 bash "$TMP/mixed.sh" > "$TMP/mixed.serial" 2>&1; rc_serial=$?
SESSION_TEST_JOBS=4 bash "$TMP/mixed.sh" > "$TMP/mixed.par" 2>&1; rc_par=$?
report "$(cat "$TMP/mixed.serial")" "$(cat "$TMP/mixed.par")" \
    "sections: side by side, the output is the one-after-another output, in file order"
report "$(printf '%s\n' 'ok    slow, first in the file' 'skip  slow skip (no reason)' 'FAIL  want=[1] got=[2]  wrong on purpose' \
    'ok    fast' 'ok    before dying' 'FAIL  section sec_dies ended before it finished (exit status 3)' \
    '3 passed, 2 failed, 1 skipped')" "$(cat "$TMP/mixed.par")" \
    "sections: ... with the counters summed and a section that died counted as a failure, named"
report "1 1" "$rc_serial $rc_par" "sections: ... and the suite exits non-zero in both modes"

# Sections that wait for each other can only pass if they run at the same time.
mksuite "$TMP/overlap.sh" <<EOF
sec_a() {
    : > "$TMP/a.up"
    n=0; while [ ! -e "$TMP/b.up" ] && [ "\$n" -lt 100 ]; do sleep 0.1; n=\$((n + 1)); done
    report yes "\$([ -e "$TMP/b.up" ] && echo yes || echo no)" "a saw b running"
}
sec_b() {
    : > "$TMP/b.up"
    n=0; while [ ! -e "$TMP/a.up" ] && [ "\$n" -lt 100 ]; do sleep 0.1; n=\$((n + 1)); done
    report yes "\$([ -e "$TMP/a.up" ] && echo yes || echo no)" "b saw a running"
}
EOF
report "2 passed, 0 failed, 0 skipped" "$(SESSION_TEST_JOBS=2 bash "$TMP/overlap.sh" 2>&1 | tail -1)" \
    "sections: two sections that each wait for the other both finish, so they ran together"

# A section killed outright writes no counters: it is a failure all the same.
mksuite "$TMP/killed.sh" <<EOF
sec_killed() {
    report 1 1 "before the kill"
    sh -c 'echo \$PPID' > "$TMP/killed.pid"
    kill -9 "\$(cat "$TMP/killed.pid")"
}
sec_after() {
    report 1 1 "after"
}
EOF
out=$(SESSION_TEST_JOBS=2 bash "$TMP/killed.sh" 2>&1); rc=$?
report "1 1 1 passed, 1 failed, 0 skipped" \
    "$rc $(printf '%s\n' "$out" | grep -c '^FAIL  section sec_killed ended before it finished') $(printf '%s\n' "$out" | sed -n '$p')" \
    "sections: a section killed outright is counted as a failure, named, and the rest still runs"

# section_setup runs first in each section's own subshell, section_cleanup as
# the section ends, also when it ends early.
mksuite "$TMP/hooks.sh" <<EOF
section_setup() { own=set; }
section_cleanup() { printf '%s\n' "\$own" >> "$TMP/hooks.log"; }
sec_one() {
    report set "\${own:-unset}" "one starts from its setup"
    own=changed
}
sec_two() {
    report set "\${own:-unset}" "two starts from its own, not from what one left"
    own=left
    exit 4
}
EOF
out=$(SESSION_TEST_JOBS=1 bash "$TMP/hooks.sh" 2>&1)
report "2 passed, 1 failed, 0 skipped" "$(printf '%s\n' "$out" | sed -n '$p')" \
    "section_setup: each section starts from it, in a shell of its own"
report "changed left" "$(tr '\n' ' ' < "$TMP/hooks.log" | sed 's/ $//')" \
    "section_cleanup: runs as each section ends, the one that ended early included"

# A serial_ section runs before the rest and alone, whatever the pool allows.
mksuite "$TMP/lane.sh" <<EOF
mark() { printf '%s\n' "\$1" >> "$TMP/lane.log"; }
sec_x() {
    mark x:start; sleep 0.3; mark x:end
    report 1 1 "x"
}
serial_alone() {
    mark alone:start; sleep 0.3; mark alone:end
    report 1 1 "alone"
}
sec_y() {
    mark y:start; sleep 0.3; mark y:end
    report 1 1 "y"
}
EOF
SESSION_TEST_JOBS=4 bash "$TMP/lane.sh" > "$TMP/lane.out" 2>&1
report "alone:start alone:end" "$(sed -n '1,2p' "$TMP/lane.log" | tr '\n' ' ' | sed 's/ $//')" \
    "serial_: the section runs first and alone, before any other starts"
report "x alone y" "$(grep -o 'ok    .*' "$TMP/lane.out" | sed 's/ok    //' | tr '\n' ' ' | sed 's/ $//')" \
    "serial_: ... and its output is still printed where it stands in the file"

# A section the driver cannot see is refused, not left out of the run with no failure.
mksuite "$TMP/oneline.sh" <<'EOF'
sec_found() {
    report 1 1 "found"
}
sec_oneline() { report 1 1 "never run"; }
EOF
out=$(bash "$TMP/oneline.sh" 2>&1); rc=$?
report "2 yes" "$rc $(printf '%s' "$out" | grep -q 'sec_oneline' && echo yes || echo no)" \
    "sections: a sec_ function that is not opened on a line of its own is refused by name, not left out"
mksuite "$TMP/none.sh" < /dev/null
bash "$TMP/none.sh" > /dev/null 2>&1
report "2" "$?" "sections: a suite with no section function exits 2"

# A bad pool size is refused before anything runs.
SESSION_TEST_JOBS=many bounded 100 bash "$TMP/lane.sh"
report "2" "$?" "sections: a SESSION_TEST_JOBS that is not a positive number exits 2"

# An interrupt takes the sections and what they started down with it.
mksuite "$TMP/hang.sh" <<EOF
sec_hang() {
    sleep 60 &
    echo \$! > "$TMP/hang.pid"
    wait
}
sec_other() {
    report 1 1 "other"
}
EOF
SESSION_TEST_JOBS=4 bash "$TMP/hang.sh" > "$TMP/hang.out" 2>&1 &
HPID=$!
n=0; while [ ! -s "$TMP/hang.pid" ] && [ "$n" -lt 100 ]; do sleep 0.1; n=$((n + 1)); done
CHILD=$(cat "$TMP/hang.pid" 2>/dev/null || echo 0)
kill -TERM "$HPID"
n=0; while [ -n "$(jobs -r -p)" ] && [ "$n" -lt 100 ]; do sleep 0.1; n=$((n + 1)); done
if [ -n "$(jobs -r -p)" ]; then kill -9 "$HPID"; fi
wait "$HPID"; hrc=$?
n=0; while kill -0 "$CHILD" 2>/dev/null && [ "$n" -lt 30 ]; do sleep 0.1; n=$((n + 1)); done
report "130 gone" "$hrc $(kill -0 "$CHILD" 2>/dev/null && echo alive || echo gone)" \
    "interrupt: the suite ends 130 within ten seconds and the process a section had started is gone"
kill "$CHILD" 2>/dev/null || true   # only reached when the driver left it behind

echo "$pass passed, $fail failed, $skipped skipped"
[ "$fail" -eq 0 ]
