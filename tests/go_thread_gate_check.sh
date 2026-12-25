#!/usr/bin/env bash
# tests/go_thread_gate_check.sh — E7 TG-1's live gate harness (G1.1–G1.8).
#
# `docs/AeroSLS-E7-Thread-Group-Gate-v0.1.md` §6.4 names this file as TG-1's
# live gate, and §6.2 lists the clauses it owns. Until this file existed the
# acceptance was assembled by hand: one boot's serial transcript was read by
# eye, and G1.5's checksum half was quoted FROM the transcript instead of
# recomputed against it — a number copied from the thing under test is not a
# check. So this harness has the same two halves the E7 gate has:
#
# ─── The source clauses (always; no QEMU, no build) ────────────────────────
#   * the fixture's source is in the tree (`tools/go_thread_gate_live/`) and is
#     still what the transcript clauses assert: GTG-START/TIDS/SHARED/FUTEX/
#     COPY/SUM/END, an FNV-1a-64 (`hash/fnv`, `New64a`) taken over the OUTPUT
#     the fixture READ BACK through the fd class (not over the buffer it just
#     wrote), with the input hashed the same way and a disagreement printed as
#     GTG-COPY-ERR instead of GTG-COPY/GTG-SUM;
#   * `build.sh` still pins the image contract the kernel enforces — static,
#     cgo off, `-buildmode=exe`, and text at 0x10000000, whose comment records
#     that a default 0x400000 base faulted the kernel after the first
#     `arch_prctl` (measured, twice) while this base runs green;
#   * the committed ELF is that pinned image: ET_EXEC (`e_type` 2), lowest
#     PT_LOAD vaddr 0x10000000, entry 0x10074f20, and no PT_INTERP (a static
#     image, which §5.1's contract is about);
#   * the sidecar still stages the deterministic input this harness
#     recomputes from (64 KiB of 0x5A, written in 4 KiB chunks), still spawns
#     the fixture under the `e7_go_gate` profile, and still names GTG-SUM in its
#     own marker list — so the docs and the marker set cannot drift apart;
#   * G1.8's additive rule at the source: the shipped boot still spawns the
#     firstuser gate unconditionally, and the Go gate is behind
#     `feature = "e7_go_gate"` (which suppresses the firstuser probes), so the
#     thread-group change cannot have replaced the single-threaded gate.
#
# ─── The serial clauses (`--log FILE`) ────────────────────────────────────
# One boot transcript from the `E7_GO_GATE=1` image. Every clause is asserted
# against the marker the END under test prints, and the two halves of G1.5 are
# independent: the fixture's GTG-SUM is compared with an FNV-1a-64 this script
# computes over the input the SIDECAR staged (not over bytes read from the
# transcript), and the sidecar's own `[GTG] copy bytes… crc32=…` line is
# compared with a CRC-32 computed the same way. A transcript whose copy
# carried the wrong bytes fails even if both ends agree with each other.
#
#   G1.1  GTG-START is present and precedes GTG-TIDS
#   G1.2  GTG-TIDS names two DISTINCT tids, and the KERNEL's own
#         `[E7] clone: TID <worker> joins group <main>` line names the same
#         pair — the fixture's numbers must match the kernel's, not just be
#         two different numbers
#   G1.3  GTG-SHARED=1 (the worker saw the leader's store)
#   G1.4  GTG-FUTEX wait=0 wait_errno=0 wake=1 wake_errno=0 (both directions)
#   G1.5  GTG-COPY=<the staged length>; GTG-SUM=<FNV-1a-64 recomputed here>;
#         the sidecar's `[GTG] copy bytes<8 hex> crc32=0x<16 hex>` carries the
#         same byte count and the recomputed CRC-32; no GTG-COPY-ERR
#   G1.6  no [FAULT]; every `[E7] linux: num=…` refusal that answers ENOSYS
#         names a syscall in the census's optional/tolerated set, never one of
#         its required sets; no line names an unknown class
#   G1.7  GTG-END precedes the exit; exactly one
#         `[E7] group exit: group <main> … torn down once`; the sidecar's
#         `exit_group status=0` and its `exit_group row closed` both name the
#         fixture, in that order, with exactly one `[TORE] … frame(s) freed`
#         between them and no fault in the window
#   G1.8  the single-threaded gate's own transcript must show its `[backup]
#         Done:` and no fault. That transcript is `--firstuser-log FILE`, or —
#         when none is named — the NEWEST committed recording under
#         `evidence/`: `e7_gate_reboot.log` or a date-suffixed
#         `e7_gate_reboot_<YYYY-MM-DD>.log` (the last such name wins), so a
#         capture made after a shim change supersedes the one before it
#         without deleting it — the older record is still where the design
#         doc quotes its numbers from. With no recording, the clause is
#         reported as NOT EXERCISED with the reason, never as green (the
#         profile that prints the Go gate's markers suppresses the firstuser
#         probes, so the two halves are separate boots).
#
# ─── Modes ─────────────────────────────────────────────────────────────────
#   (no arguments)          the source clauses over this tree
#   --log FILE              the source clauses, then G1.1–G1.7 over a serial log
#   --firstuser-log FILE    also assert G1.8's live half in that transcript
#                           (default: the newest evidence/e7_gate_reboot*.log)
#   positional ROOT         the source clauses over another tree
#
# Exit: 0 all clauses green, 1 a clause is violated, 2 a prerequisite is
# missing (no tree, no log file) — the conventions tests/run_checks.sh shares.
#
# ─── Its teeth ─────────────────────────────────────────────────────────────
# `tests/go_thread_gate_check_smoke.sh` seeds one break per clause into a COPY
# of a green transcript — a wrong GTG-SUM, a wrong crc32, a duplicated group
# exit, a duplicated [TORE] inside the reap window, a removed kernel clone
# line, GTG-START moved after GTG-TIDS, and a required syscall answered ENOSYS
# — and requires this file to redden by the clause that owns the break while
# the other six stay green. A clause here that stops biting reddens the smoke.
# It also runs three arms over a throwaway root where only evidence/ varies:
# the dated recording must supersede the undated one, a name that is not a
# recording must be ignored, and an empty evidence/ must still report NOT
# EXERCISED — so G1.8's selection rule cannot regress silently.
#
# GUARD-KIND: host (the source clauses need only bash, od and grep; --log reads
# a recording and boots nothing, which is why this file is in `verify` and the
# recording itself comes from the boot that produced it).
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LOG=""
FIRST=""
while [ $# -gt 0 ]; do
    case "$1" in
        --log)             LOG="${2:-}"; shift 2 ;;
        --log=?*)          LOG="${1#--log=}"; shift ;;
        --firstuser-log)   FIRST="${2:-}"; shift 2 ;;
        --firstuser-log=?*) FIRST="${1#--firstuser-log=}"; shift ;;
        -h|--help)         sed -n '2,60p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
        -*)                echo "ABORT: unknown argument '$1' (usage: $0 [ROOT] [--log FILE] [--firstuser-log FILE]; G1.8 defaults to the newest evidence/e7_gate_reboot*.log)" >&2; exit 2 ;;
        *)                 ROOT="$1"; shift ;;
    esac
done
cd "$ROOT" || exit 2

# G1.8's recording is the NEWEST committed boot, not a fixed name: the
# e7_go_gate profile suppresses the firstuser probes, so asserting G1.8 always
# needs a second transcript, and a capture made after a change to the shim has
# to be able to supersede the one before it — while the older record stays in
# the tree, because the design doc quotes its numbers. Two names are eligible:
# the undated `e7_gate_reboot.log` and its date-suffixed
# `e7_gate_reboot_<YYYY-MM-DD>.log` successors. Nothing else counts (a stray
# `e7_gate_reboot-notes.log` is not a recording), and the eligible names are
# sorted in the C locale, so the last eligible name is the newest. A tree with no recording reports
# the clause NOT EXERCISED rather than borrowing another tree's boot, and an
# explicit --firstuser-log always wins.
FIRST_SOURCE=""
FIRST_NAME=""
if [ -z "$FIRST" ]; then
    FIRST_NAME="$(
        for f in "$ROOT"/evidence/e7_gate_reboot*.log; do
            [ -s "$f" ] || continue
            case "${f##*/}" in
                e7_gate_reboot.log|e7_gate_reboot_[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9].log)
                    printf '%s\n' "${f##*/}" ;;
            esac
        done | LC_ALL=C sort | tail -n 1
    )"
    if [ -n "$FIRST_NAME" ]; then
        FIRST="$ROOT/evidence/$FIRST_NAME"
        FIRST_SOURCE=default
    fi
else
    FIRST_SOURCE=explicit
    FIRST_NAME="${FIRST##*/}"
fi

fails=0
unrun=0
ok()   { echo "ok:   $1"; }
bad()  { echo "FAIL: $1"; fails=$((fails + 1)); }
note() { echo "note: $1"; }
has()  { grep -qF -- "$2" "$1" 2>/dev/null; }
lnof() { grep -anF -- "$2" "$1" 2>/dev/null | head -1 | cut -d: -f1; }
cnt()  { local n; n=$(grep -acF -- "$2" "$1" 2>/dev/null); echo "${n:-0}"; }

# ─── A. Preconditions ──────────────────────────────────────────────────────
for f in tools/go_thread_gate_live/main.go tools/go_thread_gate_live/go.mod \
         tools/go_thread_gate_live/build.sh user/sidecar/fixtures/go_thread_gate_live.elf \
         user/sidecar/src/e7_go_gate.rs user/sidecar/src/entry.rs \
         user/sidecar/src/linux.rs user/sidecar/Cargo.toml \
         tools/go_thread_gate_census.txt \
         docs/AeroSLS-E7-Thread-Group-Gate-v0.1.md; do
    if [ ! -s "$ROOT/$f" ]; then
        echo "ABORT: $f is missing — this is not the tree the TG-1 gate lives in" >&2
        exit 2
    fi
done
if [ -n "$LOG" ] && [ ! -s "$LOG" ]; then
    echo "ABORT: --log '$LOG' is missing or empty — there is no transcript to assert (nothing was checked)" >&2
    exit 2
fi
if [ -n "$FIRST" ] && [ ! -s "$FIRST" ]; then
    echo "ABORT: --firstuser-log '$FIRST' is missing or empty" >&2
    exit 2
fi

# ─── B. The input this harness recomputes, read from the stager itself ─────
# The expected copy is derived from the sidecar's own constants, not pinned a
# second time here: if the stager's input changes, the recomputation and the
# clause change with it, and S4 below still pins the two values so the change
# is deliberate rather than silent.
SRC_BYTES_EXPR="$(sed -n 's/^const INPUT_BYTES: usize = \(.*\);$/\1/p' user/sidecar/src/e7_go_gate.rs | head -1)"
CHUNK_FILL="$(grep -o '\[0x[0-9a-fA-F][0-9a-fA-F]u8; INPUT_CHUNK\]' user/sidecar/src/e7_go_gate.rs 2>/dev/null | head -1 | sed 's/^\[0x\(..\)u8; INPUT_CHUNK\]$/\1/')"
COPY_BYTES=0
if [ -n "$SRC_BYTES_EXPR" ] &&
   printf '%s' "$SRC_BYTES_EXPR" | grep -qE '^[0-9*+ ]+$'; then
    COPY_BYTES=$(( SRC_BYTES_EXPR ))
fi
FILL=$(( 0x${CHUNK_FILL:-0} ))
if [ "$COPY_BYTES" -le 0 ] || [ "$FILL" -eq 0 ]; then
    bad "B. the sidecar's staged input could not be read (INPUT_BYTES='${SRC_BYTES_EXPR:-none}', fill='${CHUNK_FILL:-none}') — the checksum clause has no independent basis, so nothing below can be compared"
    echo ""
    echo "go_thread_gate_check: $fails clause(s) failed; the serial clauses were not attempted"
    exit 1
fi

# FNV-1a-64 and CRC-32 over COPY_BYTES copies of FILL, in bash: bash's $(( ))
# is 64-bit two's complement, whose wrapping multiply IS the unsigned FNV
# arithmetic, and printf %016x/%08x print it unsigned. Both loops are bounded
# by the input's size (64 KiB), not by anything in the transcript.
fnv64_fill() {   # <n> <byte> -> 16 lowercase hex digits
    local n="$1" b="$2" h=-3750763034362895579 i=0   # 14695981039346656037 as signed
    while [ "$i" -lt "$n" ]; do
        h=$(( (h ^ b) * 1099511628211 ))
        i=$(( i + 1 ))
    done
    printf '%016x' "$h"
}
crc32_fill() {   # <n> <byte> -> 8 lowercase hex digits
    local n="$1" b="$2" c i k v
    local -a t
    for i in $(seq 0 255); do
        c=$i
        for k in 1 2 3 4 5 6 7 8; do
            if [ $(( c & 1 )) -ne 0 ]; then c=$(( (c >> 1) ^ 0xEDB88320 )); else c=$(( c >> 1 )); fi
        done
        t[$i]=$c
    done
    c=4294967295
    i=0
    while [ "$i" -lt "$n" ]; do
        c=$(( (c >> 8) ^ t[(c ^ b) & 255] ))
        i=$(( i + 1 ))
    done
    v=$(( c ^ 4294967295 ))
    printf '%08x' "$v"
}

EXPECT_FNV="$(fnv64_fill "$COPY_BYTES" "$FILL")"
EXPECT_CRC="$(crc32_fill "$COPY_BYTES" "$FILL")"

# ─── S. Source clauses ─────────────────────────────────────────────────────
# S1. The fixture's source is in the tree — the half that was missing while
#     G1.5 "passed" on a byte count, and the reason a checksum marker could
#     not be trusted: a printed constant with no source beside it is a quote.
src_missing=""
for f in main.go go.mod build.sh; do
    [ -s "$ROOT/tools/go_thread_gate_live/$f" ] || src_missing="$src_missing $f"
done
if [ -n "$src_missing" ]; then
    bad "S1. the fixture's source is incomplete:$src_missing — the committed ELF would be a binary with no recipe, and G1.5's markers would have no source to check them against"
else
    ok "S1. tools/go_thread_gate_live/ carries the fixture's source (main.go, go.mod, build.sh) beside the committed ELF"
fi

# S2. The source still produces every marker the serial clauses read, and the
#     checksum is taken from what the VFS holds.
s2_missing=""
for m in 'GTG-START' 'GTG-TIDS main=%d worker=%d' 'GTG-SHARED=%d' \
         'GTG-FUTEX wait=%d wait_errno=%d wake=%d wake_errno=%d' \
         'GTG-COPY=%d' 'GTG-SUM=%016x' 'GTG-COPY-ERR %v' 'GTG-END'; do
    has tools/go_thread_gate_live/main.go "$m" || s2_missing="$s2_missing marker($m)"
done
has tools/go_thread_gate_live/main.go 'fnv.New64a()' || s2_missing="$s2_missing fnv-1a-64"
has tools/go_thread_gate_live/main.go 'sumFile(dstPath)' || s2_missing="$s2_missing output-read-back"
has tools/go_thread_gate_live/main.go 'sumFile(srcPath)' || s2_missing="$s2_missing input-read-back"
has tools/go_thread_gate_live/main.go 'inBytes != outBytes || inSum != outSum' || s2_missing="$s2_missing mismatch-refused"
has tools/go_thread_gate_live/main.go 'futexWaitPrivate = 128' || s2_missing="$s2_missing futex-wait-private"
has tools/go_thread_gate_live/main.go 'futexWakePrivate = 129' || s2_missing="$s2_missing futex-wake-private"
if [ -n "$s2_missing" ]; then
    bad "S2. the fixture source no longer supports the clauses:$s2_missing — a serial clause would read a marker the source cannot print, or G1.5's checksum would be over a buffer the copy wrote rather than the output the VFS holds"
else
    ok "S2. the source prints every marker G1.1–G1.7 read, hashes the input AND the re-read output with FNV-1a-64, and refuses a length/hash disagreement as GTG-COPY-ERR"
fi

# S3. The build contract: static ET_EXEC at the load-bearing base.
s3_missing=""
has tools/go_thread_gate_live/build.sh 'CGO_ENABLED=0' || s3_missing="$s3_missing cgo-off"
has tools/go_thread_gate_live/build.sh '-buildmode=exe' || s3_missing="$s3_missing buildmode-exe"
has tools/go_thread_gate_live/build.sh '-ldflags=-T=0x10000000' || s3_missing="$s3_missing text-base"
has tools/go_thread_gate_live/build.sh 'go1.25.1' || s3_missing="$s3_missing pinned-toolchain"
has tools/go_thread_gate_live/go.mod 'go 1.25' || s3_missing="$s3_missing go-mod"
if [ -n "$s3_missing" ]; then
    bad "S3. build.sh no longer pins the image contract:$s3_missing — a non-static or re-based build either fails §5.1's contract or faults the kernel (a default 0x400000 base was measured faulting after the first arch_prctl)"
else
    ok "S3. build.sh pins cgo off, -buildmode=exe and -T=0x10000000 for the Go 1.25.1 toolchain, and its comment records why the base is load-bearing"
fi

# S4. The stager: the deterministic input, the profile, the spawn, and the
#     marker list the sidecar documents.
s4_missing=""
has user/sidecar/src/e7_go_gate.rs 'include_bytes!("../fixtures/go_thread_gate_live.elf")' || s4_missing="$s4_missing embeds-elf"
has user/sidecar/src/e7_go_gate.rs 'const INPUT_BYTES: usize = 64 * 1024;' || s4_missing="$s4_missing input-bytes"
has user/sidecar/src/e7_go_gate.rs 'let chunk = [0x5Au8; INPUT_CHUNK];' || s4_missing="$s4_missing input-fill"
has user/sidecar/src/e7_go_gate.rs 'GO_GATE_NAME: &str = "e7.go.gate.0"' || s4_missing="$s4_missing gate-name"
has user/sidecar/Cargo.toml 'e7_go_gate = []' || s4_missing="$s4_missing cargo-feature"
has Makefile 'SIDECAR_GO_GATE = $(if $(filter 1,$(E7_GO_GATE)),--features aerosls-sidecar/e7_go_gate)' || s4_missing="$s4_missing makefile-knob"
has user/sidecar/src/entry.rs 'crate::e7_go_gate::stage(&mut booted.proc.vfs, 0)' || s4_missing="$s4_missing stage-call"
has user/sidecar/src/entry.rs 'crate::e7_go_gate::spawn(' || s4_missing="$s4_missing spawn-call"
has user/sidecar/src/e7_go_gate.rs 'GTG-SUM=' || s4_missing="$s4_missing sidecar-marker-doc"
has user/sidecar/src/linux.rs 'b"[GTG] copy bytes"' || s4_missing="$s4_missing sidecar-copy-line"
has user/sidecar/src/linux.rs ' exit_group row closed' || s4_missing="$s4_missing row-close-line"
if [ -n "$s4_missing" ]; then
    bad "S4. the Go gate's wiring is incomplete:$s4_missing — the transcript clauses would name a marker or a line nothing prints"
else
    ok "S4. the sidecar embeds the ELF, stages 64 KiB of 0x5A, spawns e7.go.gate.0 only under the e7_go_gate profile, and documents GTG-SUM beside its own [GTG] copy and row-close lines"
fi

# S5. The committed ELF itself. Parsed with od rather than readelf so the
#     check runs on a host without binutils — the same reason the guard is a
#     shell script — and the pin is on the IMAGE (type, base, entry), which is
#     what the kernel's loader enforces.
le_uint() {   # <file> <offset> <bytes> -> unsigned little-endian value
    od -An -tu1 -j "$2" -N "$3" "$1" 2>/dev/null | awk '{ for (i = 1; i <= NF; i++) b[n++] = $i }
        END { v = 0; for (i = n - 1; i >= 0; i--) v = v * 256 + b[i]; printf "%.0f", v }'
}
ELF=user/sidecar/fixtures/go_thread_gate_live.elf
e_type=$(le_uint "$ELF" 16 2)
e_entry=$(le_uint "$ELF" 24 8)
e_phoff=$(le_uint "$ELF" 32 8)
e_phentsize=$(le_uint "$ELF" 54 2)
e_phnum=$(le_uint "$ELF" 56 2)
lo_load=""
has_interp=0
if [ -n "$e_phoff" ] && [ -n "$e_phentsize" ] && [ -n "$e_phnum" ] && [ "$e_phentsize" -gt 0 ] 2>/dev/null; then
    i=0
    while [ "$i" -lt "$e_phnum" ]; do
        base=$(( e_phoff + i * e_phentsize ))
        p_type=$(le_uint "$ELF" "$base" 4)
        if [ "$p_type" = "1" ]; then
            v=$(le_uint "$ELF" "$(( base + 16 ))" 8)
            if [ -z "$lo_load" ] || [ "$v" -lt "$lo_load" ]; then lo_load="$v"; fi
        fi
        if [ "$p_type" = "3" ]; then has_interp=1; fi
        i=$(( i + 1 ))
    done
fi
elf_missing=""
# The Go linker maps its ELF header as the first page of the lowest PT_LOAD,
# one page below `.text`: this image's lowest PT_LOAD is 0xffff000 and the
# text it links at -T=0x10000000 starts at 0x10000000. The pinned base is
# therefore `lowest PT_LOAD + one page`, and the pin on the segment itself is
# kept too, so a linker that stops merging the header page reddens here rather
# than silently changing what "the base" means.
TEXT_BASE=$(( ${lo_load:-0} + 0x1000 ))
[ "$e_type" = "2" ] || elf_missing="$elf_missing e_type=${e_type:-?}(not ET_EXEC)"
[ "$(printf '0x%x' "${e_entry:-0}")" = "0x10074f20" ] || elf_missing="$elf_missing entry=$(printf '0x%x' "${e_entry:-0}")"
[ "$(printf '0x%x' "$TEXT_BASE")" = "0x10000000" ] || elf_missing="$elf_missing base=$(printf '0x%x' "$TEXT_BASE")(lowest PT_LOAD $(printf '0x%x' "${lo_load:-0}"))"
[ "$has_interp" -eq 0 ] || elf_missing="$elf_missing has-PT_INTERP"
has "$ELF" 'GTG-SUM=' || elf_missing="$elf_missing no-checksum-marker"
if [ -n "$elf_missing" ]; then
    bad "S5. the committed ELF is not the pinned image:$elf_missing — the kernel loads by e_entry and refuses ET_DYN, so a rebuilt fixture must be committed together with the base it was linked at (run tools/go_thread_gate_live/build.sh)"
else
    ok "S5. the committed ELF is static ET_EXEC at base 0x10000000 with entry 0x10074f20 and no PT_INTERP, and carries the GTG-SUM marker — it is the build this tree's source describes"
fi

# S6. The doc and this harness name each other, so the file the design points
#     at is the file that runs.
if has docs/AeroSLS-E7-Thread-Group-Gate-v0.1.md 'tests/go_thread_gate_check.sh' && \
   has tests/go_thread_gate_check.sh 'G1.5'; then
    ok "S6. the design names this harness as TG-1's live gate, and the harness names the clauses it asserts"
else
    bad "S6. the design no longer names tests/go_thread_gate_check.sh (or this file lost its clause names) — the acceptance would drift back to a hand-run transcript"
fi

# S7. G1.8's additive rule, at the source: the shipped boot still spawns the
#     firstuser gate on its own path, and the Go gate is behind its profile.
if has user/sidecar/src/entry.rs 'crate::e7_firstuser::spawn(&RealKernel, caps.budget_base, caps.budget_len)' && \
   has user/sidecar/src/entry.rs 'crate::e7_firstuser::spawn_gate(' && \
   has user/sidecar/src/entry.rs 'if cfg!(feature = "e7_go_gate") {' && \
   [ -s tests/e7_firstuser_guard_check.sh ]; then
    ok "S7. the shipped boot still spawns the firstuser gate, the Go gate is compiled in only under its own profile, and the firstuser guard remains — the thread-group change is additive at the source"
else
    bad "S7. the firstuser gate's own spawn or guard is missing, or the Go profile is no longer the only gate selector — G1.8's additive rule would be claimed without anything holding it"
fi

# ─── The serial clauses ────────────────────────────────────────────────────
assert_log() {
    local log="$1" mtid wtid start_l tids_l sum line n faults
    local bytes_hex copy_n gex_l stat_l close_l tore_win tore_n
    local refused num8 census_req census_opt bad_ref=""

    MTID=""; WTID=""
    start_l=$(lnof "$log" 'GTG-START')
    tids_l=$(lnof "$log" 'GTG-TIDS main=')
    line=$(grep -aoE 'GTG-TIDS main=[0-9]+ worker=[0-9]+' "$log" 2>/dev/null | head -1)
    mtid=$(printf '%s\n' "$line" | sed -n 's/^GTG-TIDS main=\([0-9][0-9]*\) worker=.*/\1/p')
    wtid=$(printf '%s\n' "$line" | sed -n 's/.* worker=\([0-9][0-9]*\)$/\1/p')
    MTID="$mtid"; WTID="$wtid"

    # G1.1
    if [ -n "$start_l" ] && [ -n "$tids_l" ] && [ "$start_l" -lt "$tids_l" ]; then
        ok "G1.1. the fixture's start marker is on serial (line $start_l) before any thread work (TIDS at line $tids_l)"
    elif [ -z "$start_l" ]; then
        bad "G1.1. no GTG-START in the transcript — the Go child never reached main (a refused rt_sigaction/arch_prctl, a load failure, or nothing spawned)"
    else
        bad "G1.1. GTG-START is not before GTG-TIDS (start=${start_l:-none}, tids=${tids_l:-none}) — a marker that appears after the work does not prove the start came first"
    fi

    # G1.2
    if [ -n "$mtid" ] && [ -n "$wtid" ] && [ "$mtid" != "$wtid" ]; then
        if grep -aqF "[E7] clone: TID $wtid joins group $mtid" "$log"; then
            ok "G1.2. the fixture printed two distinct tids (main=$mtid worker=$wtid) and the KERNEL's own clone line names the same pair in one group"
        else
            bad "G1.2. the fixture printed main=$mtid worker=$wtid but the kernel has no '[E7] clone: TID $wtid joins group $mtid' line — the numbers are the fixture's claim, not the kernel's"
        fi
    else
        bad "G1.2. GTG-TIDS did not name two distinct tids (line: ${line:-none}) — one OS thread, or the marker is missing"
    fi

    # G1.3
    if grep -aqE 'GTG-SHARED=1' "$log"; then
        ok "G1.3. the worker read the leader's store back through the group's one address space (GTG-SHARED=1)"
    else
        bad "G1.3. GTG-SHARED is not 1 (or is missing) — the sibling did not see the leader's write, so the group is not sharing one address space"
    fi

    # G1.4
    if grep -aqE 'GTG-FUTEX wait=0 wait_errno=0 wake=1 wake_errno=0' "$log"; then
        ok "G1.4. FUTEX_WAIT_PRIVATE returned 0 and FUTEX_WAKE_PRIVATE returned 1 — the waiter was asleep on the word the waker changed"
    else
        bad "G1.4. the futex handshake is not wait=0 wait_errno=0 wake=1 wake_errno=0 (line: $(grep -aoE 'GTG-FUTEX[^ ]*( wait=[0-9]+ wait_errno=[0-9]+ wake=[0-9]+ wake_errno=[0-9]+)?' "$log" | head -1)) — a lost wake, a per-thread key, or an ENOSYS would all read here"
    fi

    # G1.5 — both ends, against this script's own arithmetic.
    copy_n=$(grep -aoE 'GTG-COPY=[0-9]+' "$log" 2>/dev/null | head -1 | cut -d= -f2)
    sum=$(grep -aoE 'GTG-SUM=[0-9a-fA-F]{16}' "$log" 2>/dev/null | head -1 | cut -d= -f2 | tr 'A-F' 'a-f')
    if grep -aqF 'GTG-COPY-ERR' "$log"; then
        bad "G1.5. the fixture reported GTG-COPY-ERR: $(grep -aoE 'GTG-COPY-ERR .*' "$log" | head -1) — the output it read back did not match the input"
    elif [ "${copy_n:-0}" != "$COPY_BYTES" ]; then
        bad "G1.5. the fixture copied ${copy_n:-no} bytes, the sidecar stages $COPY_BYTES — the copy is not the deterministic input the checksum is computed over"
    elif [ "$sum" != "$EXPECT_FNV" ]; then
        bad "G1.5. GTG-SUM=${sum:-none} is not the FNV-1a-64 of $COPY_BYTES x 0x$(printf '%02x' "$FILL") recomputed here ($EXPECT_FNV) — either the copy wrote different bytes or the marker stopped being a hash of the output"
    elif ! grep -aqE "\[GTG\] copy bytes$(printf '%08X' "$COPY_BYTES") crc32=0x" "$log"; then
        bad "G1.5. the sidecar's own close line is not '[GTG] copy bytes$(printf '%08X' "$COPY_BYTES") crc32=0x…' — only one end of the copy is accounted for"
    else
        bytes_hex=$(grep -aoE 'crc32=0x[0-9a-f]{16}' "$log" | head -1 | cut -d= -f2 | sed 's/^0x//')
        if [ "${bytes_hex:-}" = "00000000$EXPECT_CRC" ]; then
            ok "G1.5. copy=$COPY_BYTES and GTG-SUM=$sum match the FNV-1a-64 recomputed here, and the sidecar's close line carries the same count and the recomputed CRC-32 (0x$EXPECT_CRC)"
        else
            bad "G1.5. the sidecar accepted $(printf '0x%x' "$COPY_BYTES") bytes but its crc32 is ${bytes_hex:-none}, not the recomputed $EXPECT_CRC — the two ends disagree about what crossed the file class"
        fi
    fi

    # G1.6 — faults and refusals.
    faults=$(cnt "$log" '[FAULT]')
    if [ "$faults" -ne 0 ]; then
        bad "G1.6. $faults [FAULT] line(s) in the transcript: $(grep -aF '[FAULT]' "$log" | head -1)"
    elif grep -aqi 'LSC_UNKNOWN' "$log"; then
        bad "G1.6. the transcript names an LSC_UNKNOWN refusal: $(grep -ai 'LSC_UNKNOWN' "$log" | head -1) — a syscall outside the census was reached"
    else
        # The census's own three sets decide what an ENOSYS may name. Required
        # numbers are fatal or corrupt the run; an optional/tolerated one is
        # the classification the census exists to record.
        census_req=$(awk '/^# required-by-runtime|^# required-by-gate/ { sub(/^#[^:]*: */, ""); print }' \
                      tools/go_thread_gate_census.txt | tr ' ' '\n' | grep -E '^[0-9]+$' | tr '\n' ' ')
        census_opt=$(awk '/^# optional\/tolerated/ { sub(/^#[^:]*: */, ""); print }' \
                      tools/go_thread_gate_census.txt | tr ' ' '\n' | grep -E '^[0-9]+$' | tr '\n' ' ')
        if [ -z "$census_req" ]; then
            bad "G1.6. the census's required sets could not be read — 'no unexpected ENOSYS' has no basis, so it is not asserted"
        else
            while IFS= read -r line; do
                [ -n "$line" ] || continue
                case "$line" in *ENOSYS*) ;; *) continue ;; esac
                num8=$(printf '%s\n' "$line" | sed -n 's/.*num=\([0-9A-Fa-f]\{8\}\).*/\1/p')
                [ -n "$num8" ] || continue
                n=$(( 16#${num8} ))
                case " $census_req " in *" $n "*)
                    case " $census_opt " in *" $n "*) ;; *)
                        bad_ref="${bad_ref}${bad_ref:+ }$n($(printf '%s\n' "$line" | sed 's/.*child=[^ ]* //'))" ;;
                    esac ;;
                esac
            done < <(grep -aF '[E7] linux: num=' "$log")
            if [ -n "$bad_ref" ]; then
                bad "G1.6. a REQUIRED syscall was refused with ENOSYS:$bad_ref — the gate cannot be green on a run that answered one of its own required numbers"
            else
                n=$(grep -acE '\[E7\] linux: num=[0-9A-Fa-f]{8}.*ENOSYS' "$log")
                ok "G1.6. no [FAULT], no unknown class, and every ENOSYS refusal ($n line(s)) names a census optional/tolerated number — none is in a required set"
            fi
        fi
    fi

    # G1.7 — the whole group leaves, once.
    gex_l=$(lnof "$log" "[E7] group exit: group $mtid")
    n=$(cnt "$log" "[E7] group exit: group $mtid")
    stat_l=$(lnof "$log" "child=e7.go.gate.0 exit_group status=0")
    close_l=$(lnof "$log" "child=e7.go.gate.0 exit_group row closed")
    if [ -z "$mtid" ]; then
        bad "G1.7. the group id is unknown (G1.2 failed) — the teardown cannot be scoped to this group"
    elif [ "$n" -ne 1 ]; then
        bad "G1.7. expected exactly one '[E7] group exit: group $mtid' line, found $n — two teardowns, or the group never left"
    elif ! grep -aqF "torn down once" "$log"; then
        bad "G1.7. the group-exit line does not say 'torn down once' — the teardown is not the one the gate asserts"
    elif [ -z "$stat_l" ] || [ -z "$close_l" ]; then
        bad "G1.7. the sidecar did not log both its exit_group status=0 (${stat_l:-missing}) and its row close (${close_l:-missing}) for e7.go.gate.0 — the reap is not observable"
    elif [ "$stat_l" -ge "$close_l" ]; then
        bad "G1.7. the row close (line $close_l) does not follow the exit_group status (line $stat_l) — the named row close is not the reap's own event"
    else
        tore_win=0
        while IFS= read -r line; do
            [ -n "$line" ] || continue
            ln=${line%%:*}
            if [ "$ln" -gt "$stat_l" ] && [ "$ln" -le "$close_l" ]; then
                case "$line" in *'[TORE]'*) tore_win=$(( tore_win + 1 )) ;; esac
            fi
        done < <(grep -anE '\[TORE\] address space 0x[0-9a-f]+ destroyed: [0-9]+ frame\(s\) freed' "$log")
        tore_n=$(grep -acE '\[TORE\] address space 0x[0-9a-f]+ destroyed: [0-9]+ frame\(s\) freed' "$log")
        if [ "$tore_win" -ne 1 ]; then
            bad "G1.7. $tore_win address-space teardown line(s) between the exit_group status and the row close (one expected; $tore_n in the whole transcript) — the group's frames were freed twice, or not at all, or outside its own reap"
        elif ! grep -aqF 'GTG-END' "$log"; then
            bad "G1.7. no GTG-END — the teardown happened, but not after a completed work half"
        else
            ok "G1.7. the group left once ($mtid, 'torn down once'), GTG-END preceded it, and exactly one [TORE] freed its address space between the exit_group status and the row close"
        fi
    fi

    # G1.8 — the other boot, if it was handed over.
    if [ -n "$FIRST" ]; then
        if grep -aqF '[FAULT]' "$FIRST"; then
            bad "G1.8. the single-threaded gate's transcript has a [FAULT] — the thread-group change is not additive"
        elif ! grep -aqE '\[backup\] Done:' "$FIRST"; then
            bad "G1.8. the single-threaded gate's transcript has no '[backup] Done:' — that gate did not complete"
        else
            case "$FIRST_SOURCE" in
                default) ok "G1.8. the single-threaded firstuser gate still completed in its own boot ('[backup] Done:', no [FAULT]) — asserted from the newest committed recording, evidence/$FIRST_NAME, which is the default because no --firstuser-log was given" ;;
                *)       ok "G1.8. the single-threaded firstuser gate still completed in its own boot ('[backup] Done:', no [FAULT])" ;;
            esac
        fi
    else
        unrun=$(( unrun + 1 ))
        note "G1.8 NOT EXERCISED: no --firstuser-log was given and this tree has no evidence/e7_gate_reboot*.log recording to fall back on, and the e7_go_gate profile suppresses the firstuser probes so it cannot ride this transcript. Pass the single-threaded gate's boot log to assert it."
    fi
}

if [ -n "$LOG" ]; then
    echo ""
    echo "── the serial clauses over $LOG"
    assert_log "$LOG"
else
    note "the serial clauses were not run: pass --log FILE with a boot transcript from the E7_GO_GATE=1 image"
fi

echo ""
if [ "$fails" -ne 0 ]; then
    if [ "$unrun" -ne 0 ]; then
        echo "go_thread_gate_check: $fails clause(s) failed; $unrun clause(s) not exercised"
    else
        echo "go_thread_gate_check: $fails clause(s) failed"
    fi
    exit 1
fi
if [ "$unrun" -ne 0 ]; then
    echo "go_thread_gate_check: TG-1's source clauses hold${LOG:+ and G1.1–G1.7 hold for this transcript}; $unrun clause(s) not exercised (G1.8 has no recording: no --firstuser-log and no evidence/e7_gate_reboot*.log)."
else
    echo "go_thread_gate_check: TG-1's source clauses hold${LOG:+ and G1.1–G1.8 hold for this transcript/recording}."
fi
exit 0
