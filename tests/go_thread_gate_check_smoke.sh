#!/usr/bin/env bash
# tests/go_thread_gate_check_smoke.sh — mutation teeth for
# tests/go_thread_gate_check.sh.
#
# ─── Why this exists ───────────────────────────────────────────────────────
# tests/go_thread_gate_check.sh is a guard, and a guard that has only ever
# been handed a green transcript is a guard nobody has watched fail. The seven
# breaks below are exactly the ones it was hand-tested against while it was
# written (wrong checksums, a doubled teardown, a fixture-only TID pair, a
# transcript whose markers arrive out of order, a required syscall answered
# ENOSYS); this file makes them teeth, so the harness cannot go soft on any of
# them without a red here.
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

echo ""
if [ "$fails" -ne 0 ]; then
    echo "go_thread_gate_check_smoke: $fails tooth(es) did not bite"
    exit 1
fi
echo "go_thread_gate_check_smoke: 7 teeth — each break reddens its named clause and leaves the other six green."
exit 0
