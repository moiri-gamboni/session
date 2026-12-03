# Runs a suite's sections side by side. Sourced by the *.test.sh suites, never run.
#
# A suite wraps each top-level section in a function named sec_<name>, opened by
# `sec_<name>() {` alone on a line and closed by a `}` alone at column 0, and
# calls `run_sections` after the last of them. Code
# outside those functions (the fixtures, the helpers, anything a later section
# borrows) runs first, in the suite's own shell, in file order; each section then
# starts from that state alone, as a subshell of it, so nothing one section sets
# is visible to another.
#
# A section that cannot share the machine with the others is named serial_<name>
# instead and runs alone, before the rest; a comment beside it says what it
# shares.
#
# A suite may define section_setup, which each section runs first in its own
# subshell (the place to give it a TMP and fixtures of its own), and
# section_cleanup, which runs as the section ends, however it ends.
#
# Every section's output is buffered and printed in file order. The counters it
# moved (pass, fail, skipped) are added to the suite's own, so the suite's final
# line and exit status read as one run. A section that ends before it finishes
# counts as one failure, and its output is printed anyway.
#
# SESSION_TEST_JOBS bounds how many sections run at once (default: twice the
# number of CPUs, since a section spends much of its time waiting on a timer or a
# process it started); 1 runs them one after another in file order with the
# output unbuffered. The sections with the most source lines start first, which
# is a rough guide to the longest, so the run does not end on one that began
# last; their output is still printed in file order. An interrupt kills every
# running section with whatever it started.
#
# bash 3.2 clean: no wait -n, no associative arrays.

_sections_cpus() {
    local n=""
    if command -v getconf >/dev/null; then n=$(getconf _NPROCESSORS_ONLN); fi
    case "$n" in ''|*[!0-9]*|0) n=4 ;; esac
    printf '%s\n' "$n"
}

# The body of one section's subshell. Its counters are written on the way out,
# whichever way that is, with whether it got to the end; a subshell that is
# killed outright leaves no file, which collecting reads the same way.
_sections_body() {  # i name
    _sections_i=$1
    _sections_p0=$pass _sections_f0=$fail _sections_s0=$skipped _sections_finished=0
    trap '_sections_rc=$?; if declare -F section_cleanup > /dev/null; then section_cleanup; fi; printf "%s %s %s %s %s\n" "$((pass - _sections_p0))" "$((fail - _sections_f0))" "$((skipped - _sections_s0))" "$_sections_finished" "$_sections_rc" > "$_sections_dir/$_sections_i.cnt"' EXIT
    if declare -F section_setup > /dev/null; then section_setup; fi
    "$2"
    _sections_finished=1
}

# Adds the section's counters to the suite's and reports one that never finished.
_sections_collect() {  # i name
    local i=$1 name=$2 p=0 f=0 s=0 finished=0 rc=-
    [ -e "$_sections_dir/$i.cnt" ] && read -r p f s finished rc < "$_sections_dir/$i.cnt"
    pass=$((pass + p)); fail=$((fail + f)); skipped=$((skipped + s))
    if [ "$finished" != 1 ]; then
        fail=$((fail + 1))
        printf 'FAIL  section %s ended before it finished (exit status %s)\n' "$name" "$rc"
    fi
}

_sections_abort() {
    local i
    # Written this way because expanding an empty array is an error under set -u before bash 4.4.
    for i in ${_sections_pid[@]+"${!_sections_pid[@]}"}; do kill -TERM -- "-${_sections_pid[$i]}"; done
    wait
    exit 130
}

run_sections() {
    local suite=${BASH_SOURCE[1]} nj=${SESSION_TEST_JOBS:-$(( $(_sections_cpus) * 2 ))}
    local -a names=() sizes=() order=() state=()
    local n=0 nserial=0 i name size next flushed running alive pid missed
    case "$nj" in ''|*[!0-9]*|0) echo "SESSION_TEST_JOBS must be a positive number, not '$nj'" >&2; exit 2 ;; esac
    while read -r size name; do sizes[${#sizes[@]}]=$size; names[${#names[@]}]=$name; done \
        < <(awk '/^(sec|serial)_[A-Za-z0-9_]+\(\) \{$/ { name = $1; sub(/\(\)$/, "", name); start = NR }
                 /^\}$/ && name != "" { print NR - start, name; name = "" }' "$suite")
    n=${#names[@]}
    [ "$n" -gt 0 ] || { echo "run_sections: no sec_ or serial_ function in $suite" >&2; exit 2; }
    # A section the match above does not see would be left out of the run with
    # no failure: every sec_ or serial_ function has to be one it found.
    missed=$(comm -3 <(printf '%s\n' "${names[@]}" | sort) <(compgen -A function | grep -E '^(sec|serial)_' | sort))
    [ -z "$missed" ] || { echo "run_sections: not opened as '<name>() {' alone on a line, or never defined: $missed" >&2; exit 2; }
    _sections_dir=$(mktemp -d "$TMP/sections.XXXXXX")

    if [ "$nj" -eq 1 ]; then
        for ((i = 0; i < n; i++)); do
            ( _sections_body "$i" "${names[$i]}" ) < /dev/null
            _sections_collect "$i" "${names[$i]}"
        done
        return 0
    fi

    # The serial sections go first and alone; the rest follow, longest first.
    for ((i = 0; i < n; i++)); do
        case "${names[$i]}" in serial_*) order[${#order[@]}]=$i; nserial=$((nserial + 1)) ;; esac
    done
    while read -r size i; do
        order[${#order[@]}]=$i
    done < <(for ((i = 0; i < n; i++)); do
                 case "${names[$i]}" in serial_*) ;; *) echo "${sizes[$i]} $i" ;; esac
             done | sort -rn -k1,1)

    # Each section is a job of its own process group, so an interrupt can take
    # what it started with it; the group is not the terminal's, so the interrupt
    # is caught here instead of reaching them.
    _sections_pid=()
    set -m
    trap _sections_abort INT TERM HUP
    next=0; flushed=0; running=0
    while [ "$flushed" -lt "$n" ]; do
        while [ "$next" -lt "$n" ] && [ "$running" -lt "$nj" ]; do
            # The serial sections run one at a time, and the first section after
            # them waits for them to be gone.
            [ "$next" -le "$nserial" ] && [ "$running" -gt 0 ] && break
            i=${order[$next]}
            ( _sections_body "$i" "${names[$i]}" ) > "$_sections_dir/$i.out" 2>&1 < /dev/null &
            _sections_pid[$i]=$!
            state[$i]=running
            running=$((running + 1)); next=$((next + 1))
        done
        alive=" $(jobs -r -p | tr '\n' ' ') "
        for i in ${_sections_pid[@]+"${!_sections_pid[@]}"}; do
            pid=${_sections_pid[$i]}
            case "$alive" in *" $pid "*) continue ;; esac
            wait "$pid"
            unset "_sections_pid[$i]"
            state[$i]=done
            running=$((running - 1))
        done
        while [ "$flushed" -lt "$n" ] && [ "${state[$flushed]:-}" = done ]; do
            cat "$_sections_dir/$flushed.out"
            _sections_collect "$flushed" "${names[$flushed]}"
            flushed=$((flushed + 1))
        done
        [ "$flushed" -lt "$n" ] && sleep 0.1
    done
    set +m
    trap - INT TERM HUP
}
