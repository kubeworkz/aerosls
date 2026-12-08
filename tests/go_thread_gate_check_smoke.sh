#!/usr/bin/env bash
# tests/go_thread_gate_check_smoke.sh — mutation teeth for
# tests/go_thread_gate_check.sh.
#
# ─── Why this exists ───────────────────────────────────────────────────────
# tests/go_thread_gate_check.sh is a guard, and a guard that has only ever
# been handed a green transcript is a guard nobody has watched fail. The seven
# transcript breaks below are exactly the ones it was hand-tested against while
# it was written (wrong checksums, a doubled teardown, a fixture-only TID pair,
# a transcript whose markers arrive out of order, a required syscall answered
# ENOSYS); this file makes them teeth, so the harness cannot go soft on any of
# them without a red here. Three more arms cover the other axis — WHICH file
# G1.8 reads — because a selection rule cannot be broken by mutating a
# transcript: they vary only the evidence/ directory of a throwaway root.
#
# ─── The teeth, and what each one must NOT break ───────────────────────────
# Every tooth seeds ONE break in a COPY of the green transcript (the recording
# itself is never edited), requires the harness to exit 1 knowing WHICH clause,
# and requires the other six clauses to stay green — a guard that reddens
# everything proves nothing about the clause a tooth targets. So each arm is a
# pair: the named clause goes red, the rest hold.
#
#   sum          GTG-SUM replaced with a plausible-looking wrong value
#                 -> G1.5 red (the FNV-1a-64 is recomputed, not quoted)
#   crc32        the sidecar's own crc32 replaced
#                 -> G1.5 red (the two ends must agree on the same bytes)
#   group-exit   a second "[E7] group exit: group 105" line
#                 -> G1.7 red (two teardowns is the double-free G1.7 names)
#   tore         a second "[TORE] … frame(s) freed" inside the reap window
#                 -> G1.7 red (one address space was freed twice)
#   clone        the KERNEL's "[E7] clone:" line removed
#                 -> G1.2 red (the fixture's TIDs are its own claim, not the
#                    kernel's)
#   order        GTG-START moved after GTG-TIDS
#                 -> G1.1 red (a marker printed after the work proves nothing)
#   enosys       a REQUIRED number (56 clone) refused with ENOSYS, inserted
#                 -> G1.6 red (the census's required sets decide this)
#   dated-wins   both recording names present, the undated one broken
#                 -> G1.8 green and naming the dated file (reading the undated
#                    one would redden it: "has a [FAULT]")
#   not-a-recording
#                only `e7_gate_reboot-notes.log`, a name that is not a
#                recording and does carry a `[backup] Done:`
#                 -> NOT EXERCISED, not a green borrowed from a stray name
#   no-recording an empty evidence/
#                 -> NOT EXERCISED with its reason, never a pass
#
# The green transcript is a seed, not a recording: its values are the ones the
# sidecar's stager and the fixture produce (64 KiB of 0x5A -> FNV-1a-64
# a97a7a6074da2325, CRC-32 f489848e; `klog` prints its word as fixed-width
# uppercase hex). If the stager's input ever changes, the CONTROL arm reddens
# first and says so — that is the seed being stale, not the guard being wrong.
#
# Run:  bash tests/go_thread_gate_check_smoke.sh
# GUARD-KIND: host (bash only; no build, no QEMU, no toolchain).
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT" || exit 2

GUARD=tests/go_thread_gate_check.sh
[ -s "$GUARD" ] || { echo "ABORT: $GUARD is missing" >&2; exit 2; }

W="$(mktemp -d)"
cleanup() { rm -rf "$W"; }
trap cleanup EXIT
trap 'cleanup; exit 1' TERM INT

GREEN="$W/green.log"
cat > "$GREEN" <<'EOF'
[    0.120] boot: serial up
GTG-START
[E7] clone: TID 107 joins group 105 (leader 105)
GTG-TIDS main=105 worker=107
GTG-SHARED=1
GTG-FUTEX wait=0 wait_errno=0 wake=1 wake_errno=0
GTG-COPY=65536
GTG-SUM=a97a7a6074da2325
GTG-END
[GTG] copy bytes00010000 crc32=0x00000000f489848e
[E7] group exit: group 105 (leader 105) torn down once
[E7] linux: num=000000E7 child=e7.go.gate.0 exit_group status=0
[TORE] address space 0x0000000000a00000 destroyed: 10289 frame(s) freed
[E7] linux: num=000000E7 child=e7.go.gate.0 exit_group row closed
[    0.300] boot: prompt
EOF

fails=0
ok()  { echo "ok:   $1"; }
bad() { echo "FAIL: $1"; fails=$((fails + 1)); }

# ─── The control: the seed must be green, for every clause ──────────────────
run_guard() {   # <log> -> sets OUT and RC
    OUT="$(bash "$GUARD" --log "$1" 2>&1)"
    RC=$?
}
clauses="G1.1 G1.2 G1.3 G1.4 G1.5 G1.6 G1.7"
run_guard "$GREEN"
if [ "$RC" -ne 0 ]; then
    bad "control: the green transcript is not green (exit $RC) — the seed is stale against the harness, so no tooth below could prove anything"
    printf '%s\n' "$OUT" | grep -E '^(FAIL|note)' | sed 's/^/      /'
else
    missing=""
    for c in $clauses; do
        printf '%s\n' "$OUT" | grep -q "^ok:   $c\." || missing="$missing $c"
    done
    if [ -n "$missing" ]; then
        bad "control: the green transcript does not satisfy:$missing — the seed does not exercise those clauses, so a tooth that reddens them would go unnoticed"
    else
        ok "control: the green transcript passes G1.1–G1.7 (one ok per clause), so every arm below starts from green"
    fi
fi

# ─── The teeth ─────────────────────────────────────────────────────────────
# tooth <name> <clause-that-must-red> <phrase its FAIL must contain> <mutator>
tooth() {
    local name="$1" red="$2" phrase="$3" mut="$4"
    local log="$W/$name.log" other c misses=""
    "$mut" > "$log" 2>/dev/null
    if [ ! -s "$log" ]; then
        bad "$name: the mutation produced no transcript — the tooth proved nothing"
        return
    fi
    run_guard "$log"
    if [ "$RC" -ne 1 ]; then
        bad "$name: the harness exited $RC on a broken transcript (1 required) — a guard that does not fail is not a guard"
        printf '%s\n' "$OUT" | tail -5 | sed 's/^/      /'
        return
    fi
    if ! printf '%s\n' "$OUT" | grep -qF "FAIL: $red."; then
        bad "$name: the harness did not redden $red — it failed somewhere else: $(printf '%s\n' "$OUT" | grep -F 'FAIL:' | head -1)"
        return
    fi
    if ! printf '%s\n' "$OUT" | grep -F "FAIL: $red." | grep -qF "$phrase"; then
        bad "$name: $red reddened without '$phrase' — the clause fired for a reason other than the break: $(printf '%s\n' "$OUT" | grep -F "FAIL: $red." | head -1)"
        return
    fi
    for c in $clauses; do
        [ "$c" = "$red" ] && continue
        printf '%s\n' "$OUT" | grep -q "^ok:   $c\." || misses="$misses $c"
    done
    if [ -n "$misses" ]; then
        bad "$name: $red reddened as named, but the unrelated clause(s)$misses went red with it — the tooth cannot tell which agreement it broke"
        return
    fi
    ok "$name: $red reddens by name ('$phrase') and the other six clauses stay green"
}

mut_sum() {
    sed 's/^GTG-SUM=a97a7a6074da2325$/GTG-SUM=0000000000000001/' "$GREEN"
}
mut_crc() {
    sed 's/crc32=0x00000000f489848e/crc32=0x000000002a22fac0/' "$GREEN"
}
mut_group_exit() {
    cat "$GREEN"
    echo "[E7] group exit: group 105 (leader 105) torn down once"
}
mut_tore() {
    # A second teardown INSIDE the reap window (status .. row close), which is
    # where G1.7 counts: a duplicate anywhere else would still be caught, but
    # this is the one that means the group's frames were freed twice.
    awk '/exit_group status=0/ { print; print "[TORE] address space 0x0000000000a00000 destroyed: 40 frame(s) freed"; next }
         { print }' "$GREEN"
}
mut_clone() {
    grep -vF '[E7] clone: TID 107 joins group 105' "$GREEN"
}
mut_order() {
    awk '/^GTG-START$/ { held = $0; next }
         /^GTG-TIDS /  { print; print held; next }
         { print }' "$GREEN"
}
mut_enosys() {
    # INSERTED, not substituted: 56 is required-by-runtime in the census, so
    # G1.6 must redden while the reap lines G1.7 reads stay intact.
    awk '/exit_group status=0/ { print; print "[E7] linux: num=00000038 child=e7.go.gate.0 -> ENOSYS clone(flags=0x7d0f00)"; next }
         { print }' "$GREEN"
}

tooth sum        G1.5 'recomputed here'                            mut_sum
tooth crc32      G1.5 'not the recomputed'                         mut_crc
tooth group-exit G1.7 'found 2'                                    mut_group_exit
tooth tore       G1.7 'address-space teardown line(s)'             mut_tore
tooth clone      G1.2 'the kernel has no'                          mut_clone
tooth order      G1.1 'not before GTG-TIDS'                        mut_order
tooth enosys     G1.6 'a REQUIRED syscall was refused with ENOSYS' mut_enosys

# ─── The G1.8 selection teeth ──────────────────────────────────────────────
# G1.8's recording is chosen by NAME, not handed in: `e7_gate_reboot.log` or a
# date-suffixed `e7_gate_reboot_<YYYY-MM-DD>.log`, last sorted name winning.
# That rule is invisible to a transcript mutation, so each arm below runs the
# harness against a THROWAWAY ROOT — symlinks to this tree plus its own
# evidence/ directory — over the same green transcript, and varies only what
# evidence/ contains. Every arm asserts the whole run too: a selection that
# reddens an unrelated clause is not a selection that works.
make_tree() {   # <dir> — a root the harness will cd into, with an empty evidence/
    # Every top-level entry is symlinked except evidence/, which each arm
    # populates: pinning a hand-picked list here would silently drop a file a
    # source clause reads (S4 pins a Makefile knob, which is how this was
    # found) and turn the arm's failure into a prerequisite failure.
    # Every step is checked: a silently half-built tree would make the arm
    # below assert nothing, and a tooth that cannot run must never pass.
    local d="$1" e name
    mkdir -p "$d" || return 1
    for e in "$ROOT"/*; do
        name="${e##*/}"
        [ "$name" = evidence ] && continue
        ln -s "$e" "$d/$name" || return 1
    done
    mkdir -p "$d/evidence" || return 1
}
seed() {        # <path> <line> — write one evidence line, failing if it cannot
    printf '%s\n' "$2" > "$1"
}
run_tree() {    # <root> -> sets OUT and RC
    OUT="$(bash "$GUARD" "$1" --log "$GREEN" 2>&1)"
    RC=$?
}
g18_ok()  { printf '%s\n' "$OUT" | grep '^ok:   G1\.8\.' | head -1; }
no_other_red() {
    local first
    first="$(printf '%s\n' "$OUT" | grep -F 'FAIL:' | head -1)"
    [ -z "$first" ] && return 0
    bad "$1: another clause reddened as well ($first) — the arm cannot tell the selection apart from a broken transcript"
    return 1
}

# dated-wins: the undated capture carries a [FAULT], so a harness that reads it
# MUST redden G1.8. Green therefore proves the dated recording was the one read.
d1="$W/tree-dated"
if make_tree "$d1" \
   && seed "$d1/evidence/e7_gate_reboot.log" '[FAULT] the undated capture is the broken one' \
   && seed "$d1/evidence/e7_gate_reboot_2026-12-08.log" '[backup] Done: /tmp/e7-census/backups/hourly/x.img (1 bytes, 0 sparse holes, 0 kept)'; then
    run_tree "$d1"
    if [ "$RC" -ne 0 ]; then
        bad "dated-wins: the harness exited $RC with the undated capture broken — it read that one instead of the dated recording: $(printf '%s\n' "$OUT" | grep -F 'FAIL:' | head -1)"
    elif ! g18_ok | grep -qF 'evidence/e7_gate_reboot_2026-12-08.log'; then
        bad "dated-wins: G1.8 did not come from the dated recording: '$(g18_ok)'"
    elif no_other_red dated-wins; then
        ok "dated-wins: with both names present it reads e7_gate_reboot_2026-12-08.log (the undated capture's [FAULT] would have reddened G1.8), and the whole run stays green"
    fi
else
    bad "dated-wins: the throwaway root or its evidence could not be built (mkdir/ln/write failed) — the tooth proved nothing"
fi

# not-a-recording: a stray name that shares the prefix and carries a
# [backup] Done:. Accepting it would turn NOT EXERCISED into a false green.
d2="$W/tree-not-a-recording"
if make_tree "$d2" \
   && seed "$d2/evidence/e7_gate_reboot-notes.log" '[backup] Done: /tmp/e7-census/backups/hourly/x.img (1 bytes, 0 sparse holes, 0 kept)'; then
    run_tree "$d2"
    if [ "$RC" -ne 0 ]; then
        bad "not-a-recording: the harness exited $RC on a tree whose only candidate is not a recording: $(printf '%s\n' "$OUT" | grep -F 'FAIL:' | head -1)"
    elif [ -n "$(g18_ok)" ]; then
        bad "not-a-recording: e7_gate_reboot-notes.log was accepted as G1.8's recording — the selection matches the recording names, not any prefix"
    elif ! printf '%s\n' "$OUT" | grep -q 'G1.8 NOT EXERCISED'; then
        bad "not-a-recording: G1.8 neither asserted nor reported NOT EXERCISED — a clause that says nothing cannot be trusted"
    else
        ok "not-a-recording: e7_gate_reboot-notes.log is ignored and G1.8 reports NOT EXERCISED, so a stray name cannot buy a green"
    fi
else
    bad "not-a-recording: the throwaway root or its evidence could not be built (mkdir/ln/write failed) — the tooth proved nothing"
fi

# no-recording: an empty evidence/ must report the clause, not borrow this
# tree's --log transcript or any other boot.
d3="$W/tree-no-recording"
if make_tree "$d3"; then
    run_tree "$d3"
    if [ "$RC" -ne 0 ]; then
        bad "no-recording: the harness exited $RC with no recording present (0 required): $(printf '%s\n' "$OUT" | grep -F 'FAIL:' | head -1)"
    elif [ -n "$(g18_ok)" ]; then
        bad "no-recording: G1.8 went green with an empty evidence/ — the clause borrowed a recording that is not there"
    elif ! printf '%s\n' "$OUT" | grep -q 'G1.8 NOT EXERCISED'; then
        bad "no-recording: the clause was silently skipped instead of reported NOT EXERCISED"
    elif ! printf '%s\n' "$OUT" | grep -q '1 clause(s) not exercised'; then
        bad "no-recording: the summary does not count the unexercised clause: $(printf '%s\n' "$OUT" | tail -1)"
    else
        ok "no-recording: an empty evidence/ reports G1.8 NOT EXERCISED and counts it in the summary, never as a pass"
    fi
else
    bad "no-recording: the throwaway root could not be built (mkdir/ln failed) — the tooth proved nothing"
fi

echo ""
if [ "$fails" -ne 0 ]; then
    echo "go_thread_gate_check_smoke: $fails tooth(es) did not bite"
    exit 1
fi
echo "go_thread_gate_check_smoke: 10 teeth — seven transcript breaks (each reddens its named clause, the other six stay green) and three selection arms (the newest recording wins, a stray name is not one, an absent recording is NOT EXERCISED)."
exit 0
