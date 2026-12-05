#!/usr/bin/env bash
# tests/e7_gate_check.sh — the E7 gate's check harness.
#
# ─── What one invocation owns ──────────────────────────────────────────────
# `--live` is the whole gate run: build the gate image (the DRILL build by
# default, see below), boot it cold, create the designated gate environment
# through the environment manager, let the designated first user
# (`backup/aerobackup`) run its real nine-entry command line until the kernel
# holds it at the copy continuation, CHECKPOINT, power the machine off, boot
# the SAME NVMe image again, replay the record through POST /api/env/restore,
# and assert the gate's facts across the two boots' serial transcripts:
#
#   * the restore reports payloads=1, payload_skips=0 (the contents came back,
#     they were not refused by name);
#   * the Linux tenant was ADOPTED at a captured context (`form=3`,
#     `stop=spent`) at the capture's own `fs_base`, and the copy RESUMED at
#     the captured source offset — its
#     FIRST post-restore read is `off=0x30000`, and there is no second
#     `Copying`, which would mean it restarted;
#   * exactly one `[backup] Done:` line, no `[FAULT]`, and the tenant's exit
#     tears the address space down (`frame(s) freed`);
#   * the stack was MEASURED: the work half's stop line and the resumed
#     tenant's exit line carry the same poisoned span, their own headroom and
#     deepest agree, and the headroom clears the gate's floor.
#
# ─── The drill is PART of the gate check, not a side script ────────────────
# The pour's wait used to bound ELAPSED time: a sidecar still serving the
# replay's own boot I/O when a fixed ~30 s deadline expired was reported as a
# posture that never came, and a healthy environment read as one whose
# contents were refused (run 12 of increment 21). The wait now bounds QUIET
# (EP_WAIT_TICKS restarted by any switch-in on the record's sidecar tasks or
# the `[env-id]` announcement, EP_WAIT_CEIL_TICKS as the absolute stop), and
# the only way to exercise that live is to make the flake to order: the
# `e7_slow_boot` sidecar feature runs a compute burst in the gate profile's
# own boot so the OLD bound lands on a sidecar that is RUNNING. That build is
# what this harness compiles by default (E7G_DRILL=1), and its assertions are
# gate clauses: the wait must outlive the fixed bound with a sidecar running,
# must never answer (`wait ended` absent), and the pour must still land. The
# feature is compiled out of every shipped image (E7G_DRILL=0 builds the plain
# gate image and the drill clauses become inapplicable).
#
# ─── The TEETH are part of it too (increment 22) ───────────────────────────
# A gate clause is only worth its failure side. `--teeth` captures ONE
# checkpoint, then replays it FIVE times against sparse copies of the same
# NVMe image: the control (no tooth, must be green) and the four breaks
# kernel/env_payload.h documents — `descriptor` (the payload's Linux task
# record dropped: no adoption, the child restarts), `no-fd` (the
# continuation's read forwarded as a descriptor the sidecar's table does not
# carry: EBADF, no offset line, no Done), `no-heap` (the reply's
# destination page unmapped before the forward: the read IS issued at the
# captured offset, the deliver refuses its bytes -EFAULT, and the tenant's own
# free of that 64 KiB buffer then faults INSIDE the withheld page — so B3
# stays green while B4/B5 redden, which is how the harness tells "the read
# never happened" from "the page was gone"), and `fs_base` (the adopted
# context's TLS base re-stamped one page off the capture's, into a page the
# record itself says is mapped writable — adoption happens and the
# continuation read is issued, then musl dereferences a pointer read from the
# wrong TCB and the tenant dies: B2 red by name, B4/B5 as the stale base's
# consequence; the complement of `descriptor`, where the tenant never adopts
# and B3 restarts from zero). Each tooth declares the clauses it
# MUST redden and the ones it MUST leave green; a mismatch in either
# direction is a failure, so the teeth cannot pass by breaking everything.
# The teeth image is a separate build (`E7_TOOTH=1`, a different ISO name) and
# every other build refuses a named tooth by name, so no shipped kernel can be
# asked to break an environment. A replay whose pour is REFUSED (the P1a
# posture window: a sidecar still running when the wait's ceiling expires)
# never applied its tooth, so that boot is retried on a fresh copy, visibly;
# a pour that refuses every attempt fails the run. `--live` gets ONE such
# retry: the live arm meets the same posture window, and a single refused boot
# on a loaded host must not read as a red clause — but the rule is the teeth's
# rule, so a live run whose every attempt is refused reddens instead of
# passing on an empty replay.
#
# ─── Modes ─────────────────────────────────────────────────────────────────
#   (no arguments)     the SOURCE clauses over this tree only (no build, no QEMU)
#   --live             the source clauses, then the build + the two-boot run
#   --teeth            the source clauses, then the teeth build + ONE capture
#                      + five replays (control + the four breaks)
#   --selfkill         the source clauses, then the self-kill build + ONE boot:
#                      the gate tenant asks for its own death at the stop while
#                      RUNNING, the deferred teardown scans its stack, and no
#                      checkpoint is taken
#   --replay DIR       validate a recorded run's artifacts only (no build, no
#                      QEMU) — the same assertions, over boot1.log, boot2.log
#                      and facts;
#                      a recording made with a tooth is validated under that
#                      tooth's expectation (it is self-describing)
#   positional ROOT    the source clauses over another tree (the hermetic seam)
#
# ─── Knobs (all optional; the defaults are the gate check) ─────────────────
#   E7G_DRILL=1        build the sidecar with `e7_slow_boot` and assert the
#                      drill clauses (0 = the plain gate image, drill clauses
#                      recorded as not-applicable). --teeth defaults it to 0:
#                      the breaks are the run's subject, not the wait's.
#   E7G_BUILD=1        0 reuses E7G_ISO as-is (the caller built it)
#   E7G_ISO            default sls_operating_system_e3_drill.iso for --live,
#                      sls_operating_system_e3_teeth.iso for --teeth and
#                      sls_operating_system_e3_selfkill.iso for --selfkill —
#                      dedicated names, so a run never replaces the plain gate
#                      image with a build carrying a test-only profile
#   E7G_BOOT_ENTRY     default 3 (the unified grub entry)
#   E7G_PORT           default tests/free_port.sh
#   E7G_ARTIFACTS      where boot1.log/boot2.log/facts/JSON land
#                      (default /tmp/e7-gate-$$, printed at the end)
#   E7G_WORKLOAD_S     the resumed workload's no-progress window in seconds
#                      (default 900); a new `read off=` line from the resumed
#                      copy restarts it, so a slower host is not failed for
#                      being slow. Sampled at millisecond resolution, accepted as
#                      a fraction (e.g. 0.2), and armed only once the copy has
#                      produced its first read — the progress signal is the copy
#                      itself, not total serial growth, because the kernel's own
#                      chatter keeps the log growing between reads (measured
#                      2026-12-04: 2328 of boot 2's 2494 lines were not reads)
#   E7G_WORKLOAD_CEIL_S  the resumed workload's absolute ceiling in seconds
#                      (default 1800); bounds a guest that keeps printing and
#                      never concludes
#   E7G_SPAWN_STALL_S  the DRILL's tenant-spawn no-progress window (default
#                      120); any growth in the serial log restarts it, so a
#                      slower host is not failed for being slow
#   E7G_SPAWN_CEIL_S   the DRILL's absolute tenant-spawn ceiling (default 900)
#   E7G_STOP_STALL_S   boot 1's copy-continuation no-progress window (default
#                      120); any growth in the serial log restarts it, so a
#                      slower guest is not failed for being slow
#   E7G_STOP_CEIL_S    boot 1's absolute copy-continuation ceiling (default
#                      1800)
#   E7G_FAULT_CEIL_S   boot 2's post-[FAULT] ceiling (default 60); a fault is
#                      where the tenant's exit BEGINS, so the wait keeps
#                      polling for its teardown ("frame(s) freed", the exit
#                      scan) and this bounds it when that teardown never comes
#   E7G_TEARDOWN_CEIL_S  boot 2's group wait after G2-DONE (default 20); the
#                      group arm's last line is the teardown print, which can
#                      land after the copy's marker, so the wait follows it
#                      rather than powering off on a fixed delay
#   QEMU_ACCEL         overrides the accelerator detection entirely (e.g.
#                      QEMU_ACCEL="-accel kvm"); default is -accel kvm when
#                      /dev/kvm is readable, else -accel tcg,thread=multi
#
# ─── What runs where, and what this does NOT claim ─────────────────────────
# The source clauses run in `verify` (tests/run_checks.sh; they need only
# bash). The live arms run in `kernel-guards` on every push, each in its own
# step with a timeout-minutes ceiling: --group via
# tests/thread_group_ckpt_check.sh --live (40 min) and --live and --teeth as
# themselves (40, 60 and 30 min) — they need make + QEMU, and the measured cost
# on this host is ~5, ~15 and ~40 minutes (the 512 KiB firstuser build is the
# slow part; the five replays are ~4). --selfkill's own figure is not
# separately measured; it is one boot plus its build, hence its 30. Their CI
# evidence was previously hand-run only, which is the rot the steps exist to
# end; clause G8 below fails if a live step loses its timeout or its artifacts
# dir, and G10 does the same for --selfkill's. --selfkill is the arm nothing
# else covers: its boot is the only place process_kill's deferred teardown — a
# stop that asks for the RUNNING tenant's own death — is reached, since every
# recorded replay's kill targets a parked task, so B7's exit scan rides the
# other path. The
# teeth cover all four breaks increment 22/23 name (descriptor, fd, heap page,
# TLS base); the restart tooth is not a separate arm — it is what `descriptor`
# produces as a consequence and is asserted as B3/B4. B7's exit scan rides BOTH teardown
# paths — process_kill for a normal kill/exit and process_exit for a task that
# dies on the fault path — so the `no-heap` recording carries an exit line too,
# and an adopted tenant that produces none reddens the clause by name.
#
# GUARD-KIND: host (the source clauses need only bash; the live/teeth arms add
# make + QEMU and are the only modes that build anything).
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LIVE=0
TEETH=0
SELF=0
GROUP=0
REPLAY=""
while [ $# -gt 0 ]; do
    case "$1" in
        --live)     LIVE=1; shift ;;
        --teeth)    TEETH=1; shift ;;
        --selfkill) SELF=1; shift ;;
        --group)    GROUP=1; shift ;;
        --replay)   REPLAY="${2:-}"; shift 2 ;;
        -*)         echo "ABORT: unknown argument '$1' (usage: $0 [ROOT] [--live|--teeth|--selfkill|--group] [--replay DIR])" >&2; exit 2 ;;
        *)          ROOT="$1"; shift ;;
    esac
done

cd "$ROOT" || exit 2

# The accelerator every boot runs under (the convention the other guards use).
# It is resolved BEFORE the CPU count, because the count below depends on it.
ACCEL="${QEMU_ACCEL:-}"
if [ -z "$ACCEL" ]; then
    if [ -e /dev/kvm ] && [ -r /dev/kvm ]; then
        ACCEL="-accel kvm"
    else
        ACCEL="-accel tcg,thread=multi"
    fi
fi

# TG-2d runs the two-thread arm on one CPU: the whole-group stop is then a
# property of the futex state, not of which core happened to schedule the
# sidecar. (A sidecar scheduled on an AP answers cap_current_pid()=0 by
# design, so a create from there is refused; the group gate does not test
# SMP placement.) Other arms keep the established two-core boot.
#
# A KVM guest gets one CPU too, for the same reason in reverse: measured
# 2026-11-30, with two vCPUs under -accel kvm the guest's cross-CPU wake path
# strands a runnable task (`[PROC][STRAND] woken-never-picked PID 100
# 'aerosls.init.0' ... state=1`) and the gate tenant's copy ran ~10x slower
# than the same image on one CPU — 34 KiB in the harness's whole 240 s stop
# window versus 148 KiB in 150 s. What the E7 clauses measure is adoption,
# the continuation and the stack, not which core ran the sidecar, so the KVM
# arm is booted with one CPU and says so; a caller who wants placement under
# KVM passes E7G_SMP explicitly.
if [ "$GROUP" -eq 1 ]; then
    SMP="${E7G_SMP:-1}"
elif [ -z "${E7G_SMP:-}" ] && [[ "$ACCEL" == *kvm* ]]; then
    SMP=1
else
    SMP="${E7G_SMP:-2}"
fi

fails=0
red_count=0
ok()  { echo "ok:   $1"; }
red() { echo "red:  $1"; red_count=$((red_count + 1)); }
bad() { echo "FAIL: $1"; fails=$((fails + 1)); }
has() { grep -qF -- "$2" "$ROOT/$1" 2>/dev/null; }
line_of() { grep -nF -- "$2" "$ROOT/$1" 2>/dev/null | head -1 | cut -d: -f1; }

# ─── A. Preconditions ───────────────────────────────────────────────────────
for f in Makefile kernel/env_payload.c kernel/env_payload.h kernel/process.c \
         kernel/syscall_dispatch.c user/sidecar/Cargo.toml user/sidecar/src/entry.rs \
         user/sidecar/src/e7_firstuser.rs kernel/env_service.c net/http.c; do
    if [ ! -f "$ROOT/$f" ]; then
        echo "ABORT: $f is missing — this is not the AeroSLS tree the gate lives in" >&2
        exit 2
    fi
done

# ─── G. The wiring the run depends on ──────────────────────────────────────
# Every clause is one fact whose absence would make the live run pass for the
# wrong reason, or fail a 15-minute boot for a reason a grep could name now.

# G1. The drill is a BUILD-TIME profile, compiled only into the drill build,
#     and it lives in the gate branch of the sidecar's boot — before the
#     tenant is spawned, or the bound would land after the boot it is meant to
#     catch.
drill_missing=""
has user/sidecar/Cargo.toml "e7_slow_boot = []" || drill_missing="$drill_missing feature"
has Makefile "--features aerosls-sidecar/e7_slow_boot" || drill_missing="$drill_missing makefile-knob"
has Makefile "E7_SLOW_BOOT" || drill_missing="$drill_missing knob-var"
has user/sidecar/src/entry.rs 'gate_boot_stretch(&RealKernel, caps.console_chan);' || drill_missing="$drill_missing call"
has user/sidecar/src/entry.rs '#[cfg(feature = "e7_slow_boot")]' || drill_missing="$drill_missing cfg"
if [ -n "$drill_missing" ]; then
    bad "G1. the drill build is not wired:$drill_missing — the gate check's drill arm would run a plain image and its 'outlived the fixed bound' clause would fail for the build's reason, not the wait's"
else
    call_line=$(line_of user/sidecar/src/entry.rs 'gate_boot_stretch(&RealKernel, caps.console_chan);')
    stage_line=$(line_of user/sidecar/src/entry.rs 'crate::e7_firstuser::stage_gate(&mut booted.proc.vfs, 0)')
    spawn_line=$(line_of user/sidecar/src/entry.rs 'crate::e7_firstuser::spawn_gate(')
    if [ -n "${stage_line:-}" ] && [ -n "${spawn_line:-}" ] && \
       [ "${call_line:-0}" -gt "$stage_line" ] && [ "${call_line:-0}" -lt "$spawn_line" ]; then
        ok "G1. the drill is a build-time feature (sidecar Cargo + Makefile knob) whose stretch runs in the gate profile between staging (line $stage_line) and the tenant spawn (line $spawn_line)"
    else
        bad "G1. the drill stretch (line ${call_line:-?}) does not sit between the staging (line ${stage_line:-?}) and the spawn (line ${spawn_line:-?}) — a stretch anywhere else does not make the replay's boot the thing the bound lands on"
    fi
fi

# G2. The wait's contract: TWO bounds, a stall window restarted by progress and
#     an absolute ceiling, and the progress signal is the switch-in ledger the
#     scheduler keeps (not a guess the wait makes).
if ! has kernel/env_payload.h "EP_WAIT_TICKS" || \
   ! has kernel/env_payload.h "EP_WAIT_CEIL_TICKS (EP_WAIT_TICKS * 6u)"; then
    bad "G2. the wait's two bounds are not declared in env_payload.h — the drill's 'outlived the fixed bound' assertion names EP_WAIT_TICKS, and a wait with one bound cannot extend"
elif ! has kernel/env_payload.c "pd->switches != last_switch[t]" || \
     ! has kernel/process.c "next->switches++"; then
    bad "G2. the wait does not sample the switch-in ledger, or no switch path bumps it — 'still being scheduled' would be an inference, not a fact"
else
    ok "G2. the wait is bounded by EP_WAIT_TICKS (stall, restarted by progress) and EP_WAIT_CEIL_TICKS (absolute), and its progress signal is ProcessDescriptor.switches, bumped at proc_build_resume_frame"
fi

# G3. The diagnostic the drill reads: the line that separates an EXTENDING
#     wait from an EXPIRED one, printed once and only while the window is
#     still open, and it must name the posture — running vs parked is the
#     whole difference between the failure this fixes and a pass for the
#     wrong reason.
if ! has kernel/env_payload.c "outlived the fixed bound" || \
   ! has kernel/env_payload.c "running=%u/%u"; then
    bad "G3. the wait's outlived-the-bound line (with the running posture) is missing — the drill's assertions and the transcript have nothing to read"
elif ! has kernel/env_payload.c "kernel_tick_counter < stall_deadline"; then
    bad "G3. the outlived line is not gated on the window still being open — a stalled wait would print 'extended' beside its own 'stalled' verdict"
else
    ok "G3. the wait reports crossing the old fixed bound once, only while the window is still open (progress restarted it), and names how many of the record's sidecars are RUNNING at that instant"
fi

# G4. The gate tenant itself: a 9-entry designated command line (argv[0]
#     included), the 512 KiB staged image with its 256 KiB marker, and the
#     continuation the checkpoint is taken at.
if ! has user/sidecar/src/e7_firstuser.rs "GATE_ARGV: [&str; 9]" || \
   ! has user/sidecar/src/e7_firstuser.rs "GATE_IMAGE_BYTES: u64 = 512 * 1024" || \
   ! has user/sidecar/src/e7_firstuser.rs "GATE_MARKER_OFFSET: u64 = 256 * 1024"; then
    bad "G4. the gate tenant is not the designated one (9-entry argv, 512 KiB staged image, marker at 256 KiB) — the run would measure a different command line"
elif ! has kernel/process.h "PROC_GATE_SRC_OFF 196608" || \
     ! has kernel/env_payload.c "PROC_GATE_SRC_OFF"; then
    bad "G4. the copy continuation (PROC_GATE_SRC_OFF 196608) is not the stop the pour spends — the resume offset this harness asserts would be unrelated to the capture"
else
    ok "G4. the gate tenant is the designated 9-entry command line over the 512 KiB staged image, and the checkpoint's stop is the copy continuation at 196608"
fi

# G5. What the run reads and what orders the pour: the wait sits before the
#     repause, the pour after it (a yield between them is the straight-line
#     rule's whole point), and the report carries both counters by name.
if ! has kernel/env_service.c "(void)env_payload_wait_parked(&w);" || \
   ! has kernel/env_service.c "env_payload_restore(done[d].p, done[d].idx,"; then
    bad "G5. the restore pass does not wait-then-pour — the run's payloads/payload_skips counters would describe a different order"
elif [ -z "$(line_of kernel/env_service.c '(void)env_payload_wait_parked(&w);')" ] || \
     [ -z "$(line_of kernel/env_service.c 'out->n_repaused  = env_ckpt_restore_repause();')" ]; then
    bad "G5. the pre-pour wait or the repause is not where this clause expects it — the ordering assertion cannot be evaluated"
elif [ "$(line_of kernel/env_service.c '(void)env_payload_wait_parked(&w);')" -ge \
       "$(line_of kernel/env_service.c 'out->n_repaused  = env_ckpt_restore_repause();')" ]; then
    bad "G5. the pre-pour wait is not before the repause — yielding after the snapshot's pause state is back risks resuming Ring-3 into memory the pour overwrites"
elif ! has net/http.c 'jb_uint(&j,"payloads", rep.n_payloads);' || \
     ! has net/http.c 'jb_uint(&j,"payload_skips", rep.n_payload_skips);'; then
    bad "G5. the restore report does not carry payloads/payload_skips — this harness's central assertion has no route"
else
    ok "G5. the restore pass waits before the repause and pours after it, and the route reports payloads and payload_skips by name"
fi

# G6. The teeth: a build-time profile, selected per restore, compiled out of
#     every other build — and the four arms land on paths the shipped code
#     already has (a name with no process, a fd the table does not carry, an
#     unmapped destination, a TLS base moved only to a page the record says is
#     mapped writable), never on a fault of their own.
teeth_missing=""
has kernel/env_payload.h "#define E7G_TOOTH 0" || teeth_missing="$teeth_missing default-off"
has kernel/env_payload.h 'ENV_PAYLOAD_TOOTH_DESCRIPTOR 1' || teeth_missing="$teeth_missing descriptor-code"
has kernel/env_payload.h 'ENV_PAYLOAD_TOOTH_NO_FD      2' || teeth_missing="$teeth_missing no-fd-code"
has kernel/env_payload.h 'ENV_PAYLOAD_TOOTH_NO_HEAP    3' || teeth_missing="$teeth_missing no-heap-code"
has kernel/env_payload.h 'ENV_PAYLOAD_TOOTH_FS_BASE    4' || teeth_missing="$teeth_missing fs-base-code"
has Makefile 'E7_TOOTH ?=' || teeth_missing="$teeth_missing makefile-knob"
has Makefile 'AB_DEFS += -DE7G_TOOTH=1' || teeth_missing="$teeth_missing makefile-define"
has kernel/env_payload.c '[E7-GATE] tooth descriptor:' || teeth_missing="$teeth_missing descriptor-arm"
has kernel/env_payload.c 'ep_skip[pi] = 1;' || teeth_missing="$teeth_missing descriptor-pages"
has kernel/env_payload.c 'pd->tooth = (uint8_t)((ep_tooth == ENV_PAYLOAD_TOOTH_NO_FD' || teeth_missing="$teeth_missing descriptor-stamp"
has kernel/syscall_dispatch.c '[E7-GATE] tooth no-fd:' || teeth_missing="$teeth_missing no-fd-arm"
has kernel/syscall_dispatch.c 'largs[0] = ENV_PAYLOAD_TOOTH_DEAD_FD;' || teeth_missing="$teeth_missing no-fd-substitute"
has kernel/syscall_dispatch.c '[E7-GATE] tooth no-heap:' || teeth_missing="$teeth_missing no-heap-arm"
has kernel/syscall_dispatch.c 'user_unmap_page(cur->cr3, pv);' || teeth_missing="$teeth_missing no-heap-unmap"
has kernel/env_payload.c '[E7-GATE] tooth fs_base:' || teeth_missing="$teeth_missing fs-base-arm"
has kernel/env_payload.c 'ep_page_recorded_writable(block, np' || teeth_missing="$teeth_missing fs-base-choice"
has kernel/env_payload.c 'pd->fs_base        = adopted_fs;' || teeth_missing="$teeth_missing fs-base-install"
has net/http.c 'env_payload_build_has_teeth()' || teeth_missing="$teeth_missing route-gate"
has net/http.c 'this image was not built with the gate teeth' || teeth_missing="$teeth_missing route-refusal"
has net/http.c 'jb_str(&j,"tooth", env_payload_tooth_name(tooth));' || teeth_missing="$teeth_missing route-report"
has kernel/env_service.c 'env_payload_set_tooth(es_restore_tooth);' || teeth_missing="$teeth_missing pass-selection"
if [ -n "$teeth_missing" ]; then
    bad "G6. the gate teeth are not wired:$teeth_missing — --teeth would either run the control four times or break an environment outside a teeth build"
else
    shipped=$(grep -c 'E7G_TOOTH' kernel/env_payload.c kernel/syscall_dispatch.c 2>/dev/null | awk -F: '{s+=$2} END {print s+0}')
    if ! has kernel/env_payload.h "#ifndef E7G_TOOTH"; then
        bad "G6. E7G_TOOTH has no default — a build that never passes the define would not compile the arms out deterministically"
    else
        ok "G6. the teeth are a build-time profile (E7_TOOTH -> AB_DEFS, default off) selected per restore and refused by name elsewhere; all four arms land on paths the shipped kernel already has (dropped record, EBADF lookup, unmapped destination, a TLS base chosen from the record's own writable pages), guarded by $shipped E7G_TOOTH conditions"
    fi
fi

# G7. Both of the drill's own waits: the tenant spawn's and the resumed
#     workload's. Each restarts a no-progress stall on serial growth, is
#     bounded by an absolute ceiling, and the PLAIN spawn path keeps its fixed
#     120 s loop. The live run is the behavioural proof; this cheap clause
#     keeps a later edit from deleting the branches the run just exercised.
#     The helpers read exact whole lines or the live-arm section, never this
#     clause's own grep strings, so the check cannot satisfy itself.
has_exact() { grep -qxF -- "$1" "$ROOT/$2" 2>/dev/null; }
has_live() {
    local text
    text=$(sed -n '/^# ─── The live arms/,$p' "$ROOT/tests/e7_gate_check.sh" 2>/dev/null) || return 1
    [[ "$text" == *"$1"* ]]
}
spawn_missing=""
has_exact 'SPAWN_STALL_S="${E7G_SPAWN_STALL_S:-120}"' tests/e7_gate_check.sh || spawn_missing="$spawn_missing stall-default"
has_exact 'SPAWN_CEIL_S="${E7G_SPAWN_CEIL_S:-900}"' tests/e7_gate_check.sh || spawn_missing="$spawn_missing ceiling-default"
has_exact 'case "$SPAWN_STALL_S" in' tests/e7_gate_check.sh || spawn_missing="$spawn_missing stall-validation"
has_exact 'case "$SPAWN_CEIL_S" in' tests/e7_gate_check.sh || spawn_missing="$spawn_missing ceiling-validation"
has_live '    if [ "$DRILL" = "1" ]; then' || spawn_missing="$spawn_missing drill-branch"
has_live '            bytes=$(wc -c < "$L1" 2>/dev/null || echo 0)' || spawn_missing="$spawn_missing progress-byte"
has_live '                last_progress_s=$now' || spawn_missing="$spawn_missing progress-reset"
has_live '            [ "$((now - last_progress_s))" -lt "$SPAWN_STALL_S" ] || \' || spawn_missing="$spawn_missing stall-bound"
has_live '            [ "$((now - start_s))" -lt "$SPAWN_CEIL_S" ] || \' || spawn_missing="$spawn_missing ceiling-bound"
has_live '                echo "note: drill tenant-spawn wait extended past 120s — guest still progressing ($bytes log bytes); stall=${SPAWN_STALL_S}s ceiling=${SPAWN_CEIL_S}s"' || spawn_missing="$spawn_missing extension-note"
has_live '        for i in $(seq 1 240); do' || spawn_missing="$spawn_missing plain-total"
# The resumed workload's wait has the stop's shape too: a fixed total is the
# defect this keeps from coming back — on a loaded host it reddened B4/B6/B7
# for the bound while the copy was still moving.
has_exact 'WORKLOAD_STALL_S="${E7G_WORKLOAD_S:-900}"' tests/e7_gate_check.sh || spawn_missing="$spawn_missing workload-stall-default"
has_exact 'WORKLOAD_CEIL_S="${E7G_WORKLOAD_CEIL_S:-1800}"' tests/e7_gate_check.sh || spawn_missing="$spawn_missing workload-ceiling-default"
has_exact 'case "$WORKLOAD_STALL_S" in' tests/e7_gate_check.sh || spawn_missing="$spawn_missing workload-stall-validation"
has_exact 'case "$WORKLOAD_CEIL_S" in' tests/e7_gate_check.sh || spawn_missing="$spawn_missing workload-ceiling-validation"
has_exact "WORKLOAD_STALL_MS=\$(awk -v v=\"\$WORKLOAD_STALL_S\" 'BEGIN { printf \"%d\", v * 1000 }')" tests/e7_gate_check.sh || spawn_missing="$spawn_missing workload-stall-ms"
has_exact "WORKLOAD_CEIL_MS=\$(awk -v v=\"\$WORKLOAD_CEIL_S\" 'BEGIN { printf \"%d\", v * 1000 }')" tests/e7_gate_check.sh || spawn_missing="$spawn_missing workload-ceiling-ms"
has_live '        w_now=$(now_ms)' || spawn_missing="$spawn_missing workload-subsecond-clock"
has_live '        w_reads_now=$(grep -ac "read off=" "$log" 2>/dev/null); [ -n "$w_reads_now" ] || w_reads_now=0' || spawn_missing="$spawn_missing workload-progress-read"
has_live '        if [ "$w_reads_now" -gt "$w_reads" ]; then' || spawn_missing="$spawn_missing workload-progress-test"
has_live '            w_last=$w_now' || spawn_missing="$spawn_missing workload-progress-reset"
has_live '        if [ "$w_reads" -gt 0 ] &&' || spawn_missing="$spawn_missing workload-stall-armed"
has_live '           [ $((w_now - w_last)) -ge "$WORKLOAD_STALL_MS" ]; then' || spawn_missing="$spawn_missing workload-stall-bound"
has_live '        if [ $((w_now - w_start)) -ge "$WORKLOAD_CEIL_MS" ]; then' || spawn_missing="$spawn_missing workload-ceiling-bound"
has_live '        echo "note: ${WORKLOAD_STALL_S}s with no resumed read (${w_reads} read(s), ${w_bytes} log bytes) — powering off mid-workload; B4/B6/B7 judge that recording"' || spawn_missing="$spawn_missing workload-bound-note"
if [ -n "$spawn_missing" ]; then
    bad "G7. a drill wait is not wired:$spawn_missing — the live drill would fall back to a fixed window or lose the plain gate's prompt failure"
else
    ok "G7. the drill's waits are progress-bounded — the tenant spawn (serial growth restarts the 120 s stall; 900 s ceiling) and the resumed workload (a 900 s stall under an 1800 s ceiling, armed on the copy's first read-offset line and restarted by each new one, with the bound that ended it named; both knobs take a fraction of a second and the wait samples milliseconds, so the stall is the copy's own progress and not the kernel's chatter) — the knobs are validated, and the plain gate keeps its 240 x 0.5 s fixed loop"
fi

# G8. Both live arms are evidence only if CI takes it. `--live` and `--teeth`
# need make + QEMU, so `verify` cannot run them and `kernel-guards` is the job
# that can; until these steps existed the recordings in evidence/ were the
# whole account, and a regression in the replay create, the pour or a tooth's
# arm failed only where somebody remembered to type the command. Each arm must
# be its own step, carry `E7G_ARTIFACTS` under the runner's temp dir (so a red
# clause is readable after the job) and carry `timeout-minutes` (the arms
# bound their own waits, but a boot that never reaches its markers must not
# hold the single runner). The clause reads the STEP BLOCK the `run:` line
# belongs to — a timeout anywhere else in the job does not satisfy it.
ci_arm_block() {   # ci_arm_block <live|teeth> -> the step block that runs it, or empty
    # The command is matched as a WHOLE LINE: a substring match would accept
    # `--teeths`, which is a step that runs nothing, as the teeth arm.
    awk -v want="        run: bash tests/e7_gate_check.sh --$1" '
        /^      - / { if (hit) { printf "%s", buf; printed = 1; exit } ; buf = "" }
        { buf = buf $0 "\n"; if ($0 == want) hit = 1 }
        END { if (hit && !printed) printf "%s", buf }
    ' "$ROOT/.github/workflows/ci.yml" 2>/dev/null
}
ci_missing=""
for arm in live teeth; do
    blk=$(ci_arm_block "$arm")
    if [ -z "$blk" ]; then
        ci_missing="$ci_missing --$arm(not-run)"
        continue
    fi
    printf '%s\n' "$blk" | grep -qE '^        timeout-minutes: [0-9]+$' || \
        ci_missing="$ci_missing --$arm(no-timeout)"
    printf '%s\n' "$blk" | grep -qF 'E7G_ARTIFACTS: ${{ runner.temp }}/' || \
        ci_missing="$ci_missing --$arm(no-artifacts-dir)"
done
if [ -n "$ci_missing" ]; then
    bad "G8. the live arms are not wired into CI:$ci_missing — an arm that runs only when somebody types it is a recording, not a gate, and this job is where it can run"
else
    live_to=$(ci_arm_block live | sed -n 's/^        timeout-minutes: //p' | head -1)
    teeth_to=$(ci_arm_block teeth | sed -n 's/^        timeout-minutes: //p' | head -1)
    ok "G8. kernel-guards runs both live arms in their own steps with artifacts under the runner's temp dir and a ceiling (--live ${live_to} min, --teeth ${teeth_to} min) — the recordings are produced by CI, not by hand"
fi

# G9. The live arm's retry is BOUNDED, and exhausting it REDDENS. A refused
# pour applies nothing, so a boot that comes back payloads=0 on a busy host is
# a posture that was never observed — retrying it once is honest, but a retry
# that could repeat until something pours, that asserted a recording holding
# no payload, or that kept nothing of the refused attempt, would turn "the
# pour never landed" into a pass. The clause reads the --live block itself:
# the arm must go through live_replays and must not call gate_replay on its
# own, which is what keeps a future edit from bypassing the retry (or the
# check on it).
live_block() {   # live_block -> the `if [ "$LIVE" -eq 1 ]` block, or empty
    awk '/^if \[ "\$LIVE" -eq 1 \]; then$/ { inside = 1 }
         inside { print }
         inside && $0 == "fi" { exit }' "$ROOT/tests/e7_gate_check.sh" 2>/dev/null
}
# The retry's own body, not the whole file: a pin that grepped the file would
# match the clause's OWN text ("has ... 'for try in 1 2;'"), which is how the
# first version of this clause reported green on a 1-2-3 loop.
live_retry_fn() {   # live_retry_fn -> the live_replays() body, or empty
    awk '/^live_replays\(\) \{/ { inside = 1 }
         inside { print }
         inside && $0 == "}" { exit }' "$ROOT/tests/e7_gate_check.sh" 2>/dev/null
}
retry_missing=""
live_blk=$(live_block)
live_fn=$(live_retry_fn)
[ -n "$live_blk" ] || retry_missing="$retry_missing live-block-not-found"
[ -n "$live_fn" ] || retry_missing="$retry_missing live-retry-not-found"
printf '%s\n' "$live_blk" | grep -qF 'live_replays "$CAP_IMG" "$ART"' || \
    retry_missing="$retry_missing live-not-via-retry"
printf '%s\n' "$live_blk" | grep -qF 'gate_replay' && \
    retry_missing="$retry_missing live-calls-gate_replay-itself"
printf '%s\n' "$live_fn" | grep -qF 'for try in 1 2; do' || \
    retry_missing="$retry_missing attempts-not-bounded-to-one-retry"
printf '%s\n' "$live_fn" | grep -qF 'cp --sparse=always "$src" "$ard/two.img"' || \
    retry_missing="$retry_missing retry-not-on-a-fresh-copy"
printf '%s\n' "$live_fn" | grep -qF 'kept="$ard/refused/two.r$try"' || \
    retry_missing="$retry_missing refused-attempt-not-kept"
printf '%s\n' "$live_fn" | grep -qF 'the live replay was refused on both attempts' || \
    retry_missing="$retry_missing exhaustion-does-not-redden"
if [ -n "$retry_missing" ]; then
    bad "G9. the live retry is not bounded-and-reddening:$retry_missing — a refused pour measures nothing, so a retry that repeats, that keeps no reason, or whose exhaustion still asserts the recording would pass on an empty replay"
else
    ok "G9. the live arm retries a refused pour ONCE (two attempts) on a fresh copy of the capture, keeps each refused attempt's transcript and named reason under refused/, and fails the run when both attempts are refused — the retry buys a posture, not a pass"
fi

# G10. `--selfkill` is the gate's third live arm and the only one whose
# coverage nothing else duplicates: process_kill's deferred branch — a stop
# that asks for the RUNNING tenant's own death — is reached by no recorded
# replay, because every replay's kill targets a parked task. That makes this
# step the only place S1–S5 can redden, so its wiring is pinned the way the
# live arms' is: own step, `E7G_ARTIFACTS` under the runner's temp dir, a
# `timeout-minutes` ceiling. The build knob is pinned too, and read from the
# SCRIPT rather than the step — the arm is only the arm if the image it boots
# was built with E7_SELFKILL=1; a plain image carries no request line, so the
# step would red S1 for the wrong reason or pass on a boot that never asked.
selfkill_build() {   # selfkill_build -> the build branch --selfkill takes, or empty
    awk '/^    elif \[ "\$SELF" -eq 1 \]; then$/ { inside = 1 }
         inside { print }
         inside && /did not build/ { exit }' "$ROOT/tests/e7_gate_check.sh" 2>/dev/null
}
sk_missing=""
sk_blk=$(ci_arm_block selfkill)
sk_build=$(selfkill_build)
if [ -z "$sk_blk" ]; then
    sk_missing=" --selfkill(not-run)"
else
    # The block must START as a step: without its name line the extractor would
    # swallow the preceding step (the teeth arm), whose timeout and artifacts
    # dir would then satisfy this clause for a step that has neither.
    printf '%s\n' "$sk_blk" | grep -qE '^      - name: ' || \
        sk_missing="$sk_missing --selfkill(no-step-header)"
    printf '%s\n' "$sk_blk" | grep -qE '^        timeout-minutes: [0-9]+$' || \
        sk_missing="$sk_missing --selfkill(no-timeout)"
    # Exactly one ceiling: a block carrying two belongs to two steps, which is
    # what a self-kill step that lost its `- name:` line leaves behind (its
    # env and run lines bleed into the teeth block above). A single step can
    # hold only one.
    sk_tmo=$(printf '%s\n' "$sk_blk" | grep -cE '^        timeout-minutes: [0-9]+$')
    [ "$sk_tmo" -eq 1 ] || \
        sk_missing="$sk_missing --selfkill(block-holds-$sk_tmo-ceilings)"
    # The arm's OWN directory, not any e7-* one: a shared or borrowed dir would
    # hide a self-kill red behind a neighbouring arm's artifacts.
    printf '%s\n' "$sk_blk" | grep -qF 'E7G_ARTIFACTS: ${{ runner.temp }}/e7-gate-selfkill' || \
        sk_missing="$sk_missing --selfkill(no-artifacts-dir)"
fi
# Read the branch's MAKE line, not the branch: the echo above it also names
# E7_SELFKILL=1, so a substring match over the whole branch would stay green
# with the knob stripped from the command that actually builds the image — the
# same self-match that made the first G9 report green.
sk_make=$(printf '%s\n' "$sk_build" | grep -E '^ +make ')
if [ -z "$sk_build" ]; then
    sk_missing="$sk_missing selfkill-build-branch-not-found"
elif [ -z "$sk_make" ]; then
    sk_missing="$sk_missing selfkill-builds-no-image"
else
    printf '%s\n' "$sk_make" | grep -qE 'make x86-iso-e3' || \
        sk_missing="$sk_missing selfkill-builds-no-image"
    printf '%s\n' "$sk_make" | grep -qF 'E7_SELFKILL=1' || \
        sk_missing="$sk_missing selfkill-make-without-knob"
fi
if [ -n "$sk_missing" ]; then
    bad "G10. the self-kill arm is not wired into CI:$sk_missing — the deferred teardown is the one E7 path no replay reaches, so a step that is missing, unbounded, or booting an image without E7_SELFKILL=1 leaves it proven only by hand"
else
    sk_to=$(printf '%s\n' "$sk_blk" | sed -n 's/^        timeout-minutes: //p' | head -1)
    ok "G10. kernel-guards runs the self-kill arm in its own step (--selfkill, E7_SELFKILL=1 build, one boot) with its artifacts under the runner's temp dir and a ${sk_to}-minute ceiling — the deferred teardown is observed by CI, not by hand"
fi

# G11. The console mirror is TENANT-ONLY. A plain environment's drain is
#     where its unread console output is mirrored to serial, and the gate
#     says nothing about whether a console already reaches the kernel
#     transcript: a system POSIX (caps.identity == None) does, so mirroring
#     that drain would print every byte twice. The clause reads the two drain
#     branches themselves, never this file, so it cannot satisfy itself. It
#     pins the identity guard, that the one mirror sits inside it before the
#     channel send (serial order = attach order), and that the gate branch
#     carries no mirror at all (the gate tenant's is in linux.rs).
drain_plain() {   # drain_plain -> the `if !gate` console-drain branch, or empty
    awk '/^            if !gate \{$/ { inside = 1 }
         inside { print }
         inside && /^            \} else if !gate_identity_sent \{$/ { exit }' \
        "$ROOT/user/sidecar/src/entry.rs" 2>/dev/null
}
drain_gate() {    # drain_gate -> the `else if !gate_identity_sent` branch, or empty
    awk '/^            \} else if !gate_identity_sent \{$/ { inside = 1 }
         inside { print }
         inside && $0 == "            }" { exit }' \
        "$ROOT/user/sidecar/src/entry.rs" 2>/dev/null
}
mirror_missing=""
plain_drain=$(drain_plain)
gate_drain=$(drain_gate)
[ -n "$plain_drain" ] || mirror_missing="$mirror_missing plain-drain-not-found"
[ -n "$gate_drain" ] || mirror_missing="$mirror_missing gate-branch-not-found"
printf '%s\n' "$plain_drain" | grep -qF 'let mirror_tenant = caps.identity.is_some();' || \
    mirror_missing="$mirror_missing guard-not-identity"
printf '%s\n' "$plain_drain" | grep -qF 'if mirror_tenant {' || \
    mirror_missing="$mirror_missing mirror-not-guarded"
mirror_writes=$(printf '%s\n' "$plain_drain" | grep -cF 'serial_write_raw(chunk);')
[ "$mirror_writes" -eq 1 ] || \
    mirror_missing="$mirror_missing plain-branch-writes-$mirror_writes"
# Order inside the plain branch: the identity guard, then the one mirror,
# then the send that feeds the attach reader.
if [ -n "$plain_drain" ]; then
    guard_at=$(printf '%s\n' "$plain_drain" | grep -nF 'if mirror_tenant {' | head -1 | cut -d: -f1)
    mirror_at=$(printf '%s\n' "$plain_drain" | grep -nF 'serial_write_raw(chunk);' | head -1 | cut -d: -f1)
    send_at=$(printf '%s\n' "$plain_drain" | grep -nF 'RealKernel.send(cw, 0, 0, chunk, &[], TIMEOUT_NONE);' | head -1 | cut -d: -f1)
    if [ -z "${guard_at:-}" ] || [ -z "${mirror_at:-}" ] || [ -z "${send_at:-}" ] || \
       [ "$guard_at" -ge "$mirror_at" ] || [ "$mirror_at" -ge "$send_at" ]; then
        mirror_missing="$mirror_missing mirror-not-guarded-before-send"
    fi
fi
# The gate branch still sends exactly its captured identity line and mirrors
# nothing — its tenant's bytes are mirrored once, in linux.rs's write arm.
printf '%s\n' "$gate_drain" | grep -qF 'serial_write_raw' && \
    mirror_missing="$mirror_missing gate-branch-mirrors"
printf '%s\n' "$gate_drain" | grep -qF 'gate_identity_len > 0' || \
    mirror_missing="$mirror_missing gate-send-not-identity-only"
if [ -n "$mirror_missing" ]; then
    bad "G11. the console mirror is not tenant-only:$mirror_missing — a mirror keyed on !gate alone double-prints a system POSIX sidecar whose console is already the kernel transcript, and one moved outside the identity guard or after the send breaks either the tenant-only rule or serial/attach order"
else
    ok "G11. the plain drain mirrors only when caps.identity is Some (a system POSIX's console already reaches the transcript, so it is not mirrored twice), the mirror is inside that guard and before the channel send, and the gate branch is untouched — it sends its captured identity line and no mirrored bytes"
fi

# ─── The recorded-run validator (--replay, and the live arm's own last step) ─
# One set of assertions over artifacts, so a live run, a replayed run and a
# tooth run cannot drift: each arm writes the files, then calls this exact
# code. A probe returns 0 (green) or 1 (red) and leaves its sentence in CM;
# whether that state is a PASS depends on the tooth the recording names.
fact() { sed -n "s/^$2=//p" "$1/facts" 2>/dev/null | tail -1; }
CM=""

p_b1() {   # the payload landed
    local d="$1" payloads skips
    payloads=$(fact "$d" payloads); skips=$(fact "$d" payload_skips)
    if [ "$payloads" = "1" ] && [ "$skips" = "0" ]; then
        CM="the replay landed the payload (payloads=1, payload_skips=0) — the contents came back, they were not withheld or refused by name"
        return 0
    fi
    CM="the replay did not land the payload (payloads=${payloads:-?}, payload_skips=${skips:-?}) — the environment came back as an empty replay, which is exactly the failure the gate exists to detect"
    return 1
}

p_b2() {   # the Linux tenant was adopted at a captured context, TLS base included
    local d="$1" b1="$d/boot1.log" b2="$d/boot2.log"
    local ad cap_fs ad_fs
    ad=$(grep -aF "[ENV_PAYLOAD] linux task 'e7.gate.user.0' adopted at" "$b2" 2>/dev/null | tail -1)
    cap_fs=$(grep -aF "capture: task" "$b1" 2>/dev/null | grep -aF "'e7.gate.user.0'" | \
                 tail -1 | sed -n 's/.*fs_base=0x\([0-9a-fA-F]*\).*/\1/p')
    ad_fs=$(printf '%s\n' "$ad" | sed -n 's/.*fs_base=0x\([0-9a-fA-F]*\).*/\1/p')
    if [ -n "$ad" ] && printf '%s\n' "$ad" | grep -q "form=3 .*stop=spent"; then
        if [ -z "$cap_fs" ] || [ -z "$ad_fs" ]; then
            CM="the tenant was adopted but the TLS base cannot be compared: the capture names fs_base='${cap_fs:-none}', the adoption '${ad_fs:-none}' — a recording from before the capture line carried it cannot show which base came back"
            return 1
        fi
        if [ "$ad_fs" = "$cap_fs" ]; then
            CM="the Linux tenant was adopted from the captured context (form=3, stop=spent) at the capture's fs_base=0x$cap_fs — the TLS base came back with it, and the copy was not restarted"
            return 0
        fi
        CM="the tenant was adopted (form=3, stop=spent) but at fs_base=0x$ad_fs, not the capture's 0x$cap_fs — the context carried one TLS base and installed another"
        return 1
    fi
    CM="no adopted-context line for the tenant (form=3, stop=spent) — the replay either lost the task or left its stop armed"
    return 1
}

p_b3() {   # the FIRST post-restore read is the captured continuation
    local d="$1" b2="$d/boot2.log" first
    first=$(grep -aoE '\[E7-GATE\] read off=[0-9A-Fa-f]+' "$b2" 2>/dev/null \
                | head -1 | sed 's/.*off=//' | tr 'a-f' 'A-F')
    if [ "$first" = "00030000" ] || [ "$first" = "30000" ]; then
        CM="the resumed copy's FIRST read is at the captured source offset (off=0x30000) — the task continued from the stop, it did not re-enter the copy"
        return 0
    fi
    if [ -z "$first" ]; then
        CM="no read reached the file class after the restore — the resumed task never issued the continuation (the forward was refused before it, or the task never ran)"
    else
        CM="the first read after the restore is at off=0x$first, not the captured 0x30000 — the copy resumed at the beginning of the file, not at the stop"
    fi
    return 1
}

p_b4() {   # exactly the resumed workload, once
    local d="$1" b2="$d/boot2.log" copying done
    copying=$(grep -acF "[backup] Copying" "$b2")
    done=$(grep -acF "[backup] Done:" "$b2")
    if [ "$copying" -eq 0 ] && [ "$done" -ge 1 ]; then
        CM="exactly the resumed workload completed: no second [backup] Copying, at least one [backup] Done:"
        return 0
    fi
    CM="the workload did not resume cleanly (Copying=${copying}, Done=${done}) — a second Copying is a restart, and no Done is an unfinished gate"
    return 1
}

p_b5() {   # no fault
    local d="$1" faults
    faults=$(grep -acF "[FAULT]" "$d/boot2.log")
    if [ "$faults" -eq 0 ]; then
        CM="no [FAULT] in the replay boot"
        return 0
    fi
    CM="$faults [FAULT] line(s) in the replay boot — the resumed tenant (or its sidecars) faulted"
    return 1
}

p_b6() {   # the tenant's frames came back
    local d="$1"
    if grep -aq "frame(s) freed" "$d/boot2.log"; then
        CM="the tenant's exit tore its address space down (frame(s) freed) — the resumed descriptors and heap were returned, not leaked"
        return 0
    fi
    CM="no address-space teardown after the tenant's exit — the resumed environment leaked its frames"
    return 1
}

# ─── Q2: the stack's high-water measurement, checked instead of quoted ─────
# The gate profile poisons the span below the entry %rsp at create, and the
# kernel reports it twice: at the stop (boot 1's work half) and at the resumed
# tenant's teardown (boot 2), on whichever teardown path the tenant leaves by.
# The two paths are exclusive, so the clause also counts the exit lines and
# refuses a doubled one. A line is only evidence if its numbers agree, so the
# clause re-derives them: the budget is the gate's 64 KiB, the poisoned
# span is inside it, headroom + deepest is that span, the lowest touched
# address sits exactly `headroom` past a page-aligned base, and the headroom
# clears a floor. The floor is half the region: the measured run leaves 57,424
# bytes (87.6%), and a workload that eats into the last 32 KiB is the
# regression this clause exists to catch, not run-to-run noise. A budget
# change is a deliberate edit to HWM_ALLOC and the design's number, not a
# silent drift a log line can absorb.
HWM_ALLOC=65536
HWM_MIN_HEADROOM=32768

hwm_field() {   # <line> <name> -> its decimal value, empty when absent
    printf '%s\n' "$1" | grep -oE "$2=[0-9]+" | head -1 | cut -d= -f2
}

hwm_parse() {   # <line> <where> -> 0 with HWM_* set, 1 and CM otherwise
    local line="$1" where="$2"
    HWM_ALLOC_V=$(hwm_field "$line" alloc)
    HWM_SPAN_V=$(hwm_field "$line" poison-span)
    HWM_HR_V=$(hwm_field "$line" headroom)
    HWM_DEEP_V=$(hwm_field "$line" deepest)
    HWM_LOW_V=$(printf '%s\n' "$line" | grep -oE 'lowest=0x[0-9a-fA-F]+' | head -1 | cut -d= -f2)
    if [ -z "${HWM_ALLOC_V:-}" ] || [ -z "${HWM_SPAN_V:-}" ] || \
       [ -z "${HWM_HR_V:-}" ] || [ -z "${HWM_DEEP_V:-}" ] || [ -z "${HWM_LOW_V:-}" ]; then
        CM="the $where hwm line is not the shape the gate writes (alloc, poison-span, headroom, deepest, lowest=0x...): '$line'"
        return 1
    fi
    if [ "$HWM_ALLOC_V" -ne "$HWM_ALLOC" ]; then
        CM="the $where scan covers $HWM_ALLOC_V bytes, not the gate's $HWM_ALLOC — the budget moved without this clause, or the report measured another region"
        return 1
    fi
    if [ "$HWM_SPAN_V" -le 0 ] || [ "$HWM_SPAN_V" -ge "$HWM_ALLOC_V" ]; then
        CM="the $where poisoned span is $HWM_SPAN_V of $HWM_ALLOC_V bytes — the create arm either armed nothing or poisoned the whole region, image included"
        return 1
    fi
    if [ "$HWM_DEEP_V" -le 0 ]; then
        CM="the $where scan found every poisoned byte untouched (deepest=0) — the workload never used the stack below the entry %rsp, or the scan reads a region the poison never reached"
        return 1
    fi
    if [ $((HWM_HR_V + HWM_DEEP_V)) -ne "$HWM_SPAN_V" ]; then
        CM="the $where numbers disagree with themselves: headroom $HWM_HR_V + deepest $HWM_DEEP_V is $((HWM_HR_V + HWM_DEEP_V)), not the poisoned span $HWM_SPAN_V"
        return 1
    fi
    if [ $((HWM_LOW_V % 4096)) -ne $((HWM_HR_V % 4096)) ]; then
        CM="the $where lowest address $HWM_LOW_V is not $HWM_HR_V bytes past a page-aligned base (offsets $((HWM_LOW_V % 4096)) vs $((HWM_HR_V % 4096))) — the line's two numbers describe different spans"
        return 1
    fi
    if [ "$HWM_HR_V" -lt "$HWM_MIN_HEADROOM" ]; then
        CM="the $where headroom is $HWM_HR_V bytes, under the $HWM_MIN_HEADROOM-byte floor — the workload has eaten into the second half of its 64 KiB budget"
        return 1
    fi
    return 0
}

p_b7() {   # the stack was measured at both boots, and its headroom holds
    local d="$1" b1="$d/boot1.log" b2="$d/boot2.log"
    local stop exitl adopted=0 stop_span stop_hr stop_deep
    if [ ! -f "$b1" ]; then
        CM="the recording has no boot1.log — the stop measurement cannot be checked, and the work half is where the stack's first number is taken"
        return 1
    fi
    stop=$(grep -aF "[E7-GATE] stack hwm (stop):" "$b1" 2>/dev/null | tail -1)
    if [ -z "$stop" ]; then
        CM="the work half carries no stack hwm line — the gate profile's create arm (the 0xA5 poison) or its stop report is gone, so the run no longer measures the stack it budgets"
        return 1
    fi
    hwm_parse "$stop" stop || return 1
    stop_span="$HWM_SPAN_V"; stop_hr="$HWM_HR_V"; stop_deep="$HWM_DEEP_V"

    grep -aqF "[ENV_PAYLOAD] linux task 'e7.gate.user.0' adopted at" "$b2" && adopted=1
    exitl=$(grep -aF "[E7-GATE] stack hwm (exit):" "$b2" 2>/dev/null | tail -1)
    exit_count=$(grep -acF "[E7-GATE] stack hwm (exit):" "$b2" 2>/dev/null)
    if [ "${exit_count:-0}" -gt 1 ]; then
        CM="the teardown reported the stack $exit_count times — process_kill and process_exit must not both fire for one task, or the scan is running twice on one exit"
        return 1
    fi

    if [ -z "$exitl" ]; then
        if [ "$adopted" -eq 1 ]; then
            CM="boot 1 measured the stack (deepest $stop_deep, headroom $stop_hr) but the resumed tenant's teardown has no exit scan — the report rides process_kill and process_exit, so an adopted tenant produces one on either path, fault included"
            return 1
        fi
        CM="boot 1 measured the stack (deepest $stop_deep, headroom $stop_hr of $HWM_ALLOC); this recording never adopted the tenant, so there is no resumed stack to scan at exit"
        return 0
    fi

    hwm_parse "$exitl" exit || return 1
    if [ "$adopted" -ne 1 ]; then
        CM="boot 1 measured the stack (deepest $stop_deep, headroom $stop_hr of $HWM_ALLOC); this recording never adopted the tenant, so its exit scan ($HWM_DEEP_V bytes) is not the resumed copy's and is not compared to the stop"
        return 0
    fi
    if [ "$HWM_SPAN_V" -ne "$stop_span" ]; then
        CM="the two boots disagree on the poisoned span (stop $stop_span, exit $HWM_SPAN_V) — the checkpoint did not carry the create's arming, so the second scan is not the same stack"
        return 1
    fi
    if [ "$HWM_DEEP_V" -lt "$stop_deep" ]; then
        CM="the resumed scan is shallower ($HWM_DEEP_V) than the stop ($stop_deep) — the checkpoint lost the touched pages' poison, so boot 2 is measuring a different stack"
        return 1
    fi
    CM="the stack is measured at both boots: deepest $HWM_DEEP_V bytes below the entry %rsp ($stop_deep at the stop, the resumed tail went $((HWM_DEEP_V - stop_deep)) deeper), $HWM_HR_V of $HWM_ALLOC bytes untouched — $((HWM_HR_V * 100 / HWM_ALLOC)).$((HWM_HR_V * 1000 / HWM_ALLOC % 10))% above the $HWM_MIN_HEADROOM-byte floor"
    return 0
}

p_d1() {   # the drill: the wait outlived the fixed bound with a sidecar running
    local d="$1" b2="$d/boot2.log"
    if ! grep -aqF "[E7-GATE] stretch-done" "$b2"; then
        CM="the drill build's boot stretch never finished in the replay — this image was not built with E7_SLOW_BOOT=1, so the drill clauses would be measuring a plain gate run"
        return 1
    fi
    if ! grep -aqF "outlived the fixed bound" "$b2"; then
        CM="the wait never passed the old fixed bound — the stretch did not outlast EP_WAIT_TICKS, so no extension was exercised"
        return 1
    fi
    if ! grep -aqE "outlived the fixed bound.*running=[12]/2" "$b2"; then
        CM="the wait crossed the bound with no sidecar RUNNING — this run exercised a parked posture, not the one the old deadline refused: $(grep -aF 'outlived the fixed bound' "$b2" | tail -1)"
        return 1
    fi
    CM="the wait outlived the old fixed bound with a sidecar RUNNING ($(grep -aoE 'running=[12]/2' "$b2" | head -1)) — the exact posture a fixed elapsed bound reported as a posture that never came"
    return 0
}

p_d2() {   # the wait never answered
    local d="$1"
    if grep -aqF "wait ended" "$d/boot2.log"; then
        CM="the wait answered anyway: $(grep -aF 'wait ended' "$d/boot2.log" | tail -1) — the stall window must not end on an environment it has seen being scheduled"
        return 1
    fi
    CM="the wait never answered (no 'wait ended' line) and the pour still landed — the extension is the hardening, not a wider timeout that still refuses"
    return 0
}

# The clauses each tooth MUST redden. Everything else must stay green: a tooth
# that reddens outside its set proves nothing about the clause it names, and
# one that leaves its set green proves the clause cannot see the break.
expected_red() {
    case "$1" in
        ""|none)    echo "" ;;
        descriptor) echo "B2 B3 B4" ;;
        no-fd)      echo "B3 B4" ;;
        no-heap)    echo "B4 B5" ;;
        fs_base)    echo "B2 B4 B5" ;;

        *)          echo "?" ;;
    esac
}

# The named evidence: the transcript must carry the break's own line, and for
# the two forward teeth the tenant's own error must be the errno the break
# produces — not merely "it failed".
tooth_evidence() {   # <dir> <tooth> -> 0 and CM, or 1 and CM
    local d="$1" t="$2" b2="$1/boot2.log"
    case "$t" in
        descriptor)
            if ! grep -aqF "[E7-GATE] tooth descriptor:" "$b2"; then
                CM="the dropped-record line ('[E7-GATE] tooth descriptor: ... DROPPED') is missing — the recording cannot say which break produced these reds"
                return 1
            fi
            CM="the kernel's own line names the break ('[E7-GATE] tooth descriptor: ... is DROPPED'), and the reds above are its consequences"
            return 0 ;;
        no-fd)
            if ! grep -aqF "[E7-GATE] tooth no-fd:" "$b2"; then
                CM="the substituted-fd line ('[E7-GATE] tooth no-fd: ...') is missing — the recording cannot say which break produced these reds"
                return 1
            fi
            # The tenant's error is printed through a console descriptor, and
            # the kernel traces every write, so the SENTENCE is fragmented
            # across lines (`Bad file descriptor`, ` (os error `, `9`, `)`).
            # The errno's NAME is a single write and is what is stable; that
            # it is EBADF and not another errno is the whole assertion.
            if ! grep -aqF "Bad file descriptor" "$b2"; then
                CM="the tenant did not answer EBADF — a break that lands anywhere else is not the fd break this tooth claims"
                return 1
            fi
            CM="the forward names the substituted descriptor and the tenant's own error names EBADF ('Bad file descriptor')"
            return 0 ;;
        no-heap)
            if ! grep -aqF "[E7-GATE] tooth no-heap:" "$b2"; then
                CM="the unmapped-destination line ('[E7-GATE] tooth no-heap: ...') is missing — the recording cannot say which break produced these reds"
                return 1
            fi
            # The deliver refuses the bytes (-EFAULT), and the tenant's own
            # unwinding then reads the hole: its 64 KiB Vec's chunk header sits
            # at the page's last bytes, so `free` faults AT THE WITHHELD PAGE.
            # That address, not a generic crash, is what this clause checks —
            # a fault anywhere else would not be this break.
            local page addr
            page=$(grep -aoE 'tooth no-heap: .*page 0x[0-9a-fA-F]+' "$b2" | head -1 | sed 's/.*0x//')
            addr=$(grep -aoE 'Ring-3 #PF .*addr=0x[0-9a-fA-F]+' "$b2" | head -1 | sed 's/.*0x//')
            if [ -z "$page" ] || [ -z "$addr" ]; then
                CM="the break is not visible where it must land: tooth page='${page:-?}' fault addr='${addr:-?}' — a fault anywhere but the withheld page is not the heap-page break"
                return 1
            fi
            if [ $((0x$addr & ~0xFFF)) -ne $((0x$page)) ]; then
                CM="the [FAULT] is at 0x$addr, outside the withheld page 0x$page — the red is not this tooth's"
                return 1
            fi
            CM="the forward names the withheld page 0x$page and the tenant's free of its 64 KiB buffer faults inside it (addr=0x$addr) — the deliver refused the bytes, the hole is the tenant's own"
            return 0 ;;
        fs_base)
            local line restored capture adopted
            line=$(grep -aF "[E7-GATE] tooth fs_base:" "$b2" | head -1)
            if [ -z "$line" ]; then
                CM="the re-stamped-TLS-base line ('[E7-GATE] tooth fs_base: ...') is missing — the recording cannot say which break produced the B2 red"
                return 1
            fi
            if printf '%s\n' "$line" | grep -q "NOT armed"; then
                CM="the tooth refused to arm ($line) — a B2 red from a walk that never happened would prove nothing"
                return 1
            fi
            restored=$(printf '%s\n' "$line" | sed -n 's/.*restored=0x\([0-9a-fA-F]*\).*/\1/p')
            capture=$(printf '%s\n' "$line" | sed -n 's/.*capture=0x\([0-9a-fA-F]*\).*/\1/p')
            adopted=$(grep -aF "[ENV_PAYLOAD] linux task 'e7.gate.user.0' adopted at" "$b2" | tail -1 | \
                          sed -n 's/.*fs_base=0x\([0-9a-fA-F]*\).*/\1/p')
            if [ -z "$restored" ] || [ -z "$capture" ] || [ -z "$adopted" ]; then
                CM="the tooth line or the adoption does not carry both bases (capture='${capture:-?}', restored='${restored:-?}', adopted='${adopted:-?}') — the red is not attributable"
                return 1
            fi
            if [ "$restored" = "$capture" ]; then
                CM="the tooth line names the same base twice (0x$capture) — the arm printed a re-stamp it did not make"
                return 1
            fi
            if [ "$adopted" != "$restored" ]; then
                CM="the adoption reports fs_base=0x$adopted, the tooth stamped 0x$restored — the value B2 reddens on is not the one installed"
                return 1
            fi
            CM="the record's fs_base=0x$capture was re-stamped 0x$restored and that is what the adoption installed — the TLS base is one page off the capture's, and the B2 red is the tooth's own"
            return 0 ;;
        *)
            CM="the recording names an unknown tooth ('$t') — it cannot be validated against an expectation"
            return 1 ;;
    esac
}

# One clause: run its probe, compare its state with the tooth's expectation,
# and print `ok`, `red` (a tooth's expected red, counted as a pass) or FAIL.
report_clause() {   # <dir> <clause> <probe> <red-set>
    local d="$1" cl="$2" probe="$3" want="$4" state want_red=0
    "p_$probe" "$d"; state=$?
    case " $want " in *" $cl "*) want_red=1 ;; esac
    if [ "$state" -eq 0 ]; then
        if [ "$want_red" -eq 1 ]; then
            bad "$cl. GREEN where this tooth must redden it — the clause does not measure what it claims: $CM"
        else
            ok "$cl. $CM"
        fi
    else
        if [ "$want_red" -eq 1 ]; then
            red "$cl. $CM"
        else
            bad "$cl. $CM"
        fi
    fi
}

assert_artifacts() {
    local d="$1"
    local b2="$d/boot2.log"
    if [ ! -f "$b2" ] || [ ! -f "$d/facts" ]; then
        bad "the recording is incomplete: $b2 or $d/facts is missing"
        return
    fi
    local tooth drill want
    tooth=$(fact "$d" tooth); [ -n "$tooth" ] || tooth="none"
    drill=$(fact "$d" drill)
    want=$(expected_red "$tooth")
    if [ "$want" = "?" ]; then
        bad "the recording names tooth '$tooth', which this harness has no expectation for — refusing to judge it"
        return
    fi
    if [ "$tooth" != "none" ]; then
        echo "--- tooth '$tooth': this recording is EXPECTED to redden [$want] and to leave every other clause green"
    fi

    report_clause "$d" B1 b1 "$want"
    report_clause "$d" B2 b2 "$want"
    report_clause "$d" B3 b3 "$want"
    report_clause "$d" B4 b4 "$want"
    report_clause "$d" B5 b5 "$want"
    report_clause "$d" B6 b6 "$want"
    report_clause "$d" B7 b7 "$want"

    if [ "$drill" = "1" ]; then
        report_clause "$d" D1 d1 "$want"
        report_clause "$d" D2 d2 "$want"
    else
        ok "D1. the drill clauses are not applicable: the recording says drill=0 (the plain gate image)"
    fi

    if [ "$tooth" != "none" ]; then
        if tooth_evidence "$d" "$tooth"; then
            ok "T. $CM"
        else
            bad "T. $CM"
        fi
    fi
}

if [ -n "$REPLAY" ]; then
    if [ ! -d "$REPLAY" ]; then
        echo "ABORT: --replay dir '$REPLAY' is not a directory" >&2
        exit 2
    fi
    assert_artifacts "$REPLAY"
    if [ "$fails" -ne 0 ]; then
        echo "e7_gate_check: $fails clause(s) failed on the recorded run in $REPLAY"
        exit 1
    fi
    if [ "$red_count" -gt 0 ]; then
        echo "e7_gate_check: the recorded run in $REPLAY is a tooth run — $red_count clause(s) reddened exactly where its tooth says they must, and it cannot be read as a passing gate"
        exit 0
    fi
    echo "e7_gate_check: the recorded run in $REPLAY passes the gate's clauses"
    exit 0
fi

if [ "$LIVE" -eq 0 ] && [ "$TEETH" -eq 0 ] && [ "$SELF" -eq 0 ] && [ "$GROUP" -eq 0 ]; then
    if [ "$fails" -ne 0 ]; then
        echo "e7_gate_check: $fails clause(s) failed"
        exit 1
    fi
    echo "e7_gate_check: the gate's source wiring holds (use --live for the run, --teeth for the breaks, --selfkill for the deferred teardown)"
    exit 0
fi

# ─── The live arms ─────────────────────────────────────────────────────────
if [ "$GROUP" -eq 1 ]; then
    DRILL=0
    ISO="${E7G_ISO:-sls_operating_system_e3_group.iso}"
elif [ "$LIVE" -eq 1 ]; then
    DRILL="${E7G_DRILL:-1}"
    ISO="${E7G_ISO:-sls_operating_system_e3_drill.iso}"
elif [ "$SELF" -eq 1 ]; then
    DRILL=0
    ISO="${E7G_ISO:-sls_operating_system_e3_selfkill.iso}"
else
    DRILL="${E7G_DRILL:-0}"
    ISO="${E7G_ISO:-sls_operating_system_e3_teeth.iso}"
fi
# The teeth are a BUILD, not a request: a named tooth on a non-teeth kernel is
# refused by the route, so the run must build the arms in.
TOOTH_BUILD="${E7G_TOOTH:-$TEETH}"
BUILD="${E7G_BUILD:-1}"
ENTRY="${E7G_BOOT_ENTRY:-3}"
WORKLOAD_STALL_S="${E7G_WORKLOAD_S:-900}"
WORKLOAD_CEIL_S="${E7G_WORKLOAD_CEIL_S:-1800}"
SPAWN_STALL_S="${E7G_SPAWN_STALL_S:-120}"
SPAWN_CEIL_S="${E7G_SPAWN_CEIL_S:-900}"
STOP_STALL_S="${E7G_STOP_STALL_S:-120}"
STOP_CEIL_S="${E7G_STOP_CEIL_S:-1800}"
FAULT_CEIL_S="${E7G_FAULT_CEIL_S:-60}"
TEARDOWN_CEIL_S="${E7G_TEARDOWN_CEIL_S:-20}"
ART="${E7G_ARTIFACTS:-/tmp/e7-gate-$$}"
TOKEN=deadbeef01234567cafebabe76543210
IMG="$ART/nvme.img"
L1="$ART/boot1.log"
L2="$ART/boot2.log"
WD="$ART/work"

mkdir -p "$ART" "$WD" || { echo "ABORT: cannot create $ART" >&2; exit 2; }

QPID=""
CATPID=""
cleanup() {
    [ -n "${QPID:-}" ] && kill "$QPID" 2>/dev/null
    [ -n "${CATPID:-}" ] && kill "$CATPID" 2>/dev/null
    return 0
}
trap cleanup EXIT
fail() { echo "FAIL: $*"; cleanup; exit 1; }
# Sub-second clock for the resumed workload's wait. `date +%s` truncated its
# samples to whole seconds, so a 1 s stall could never expire against a guest
# that prints a `read off=` line faster than once a second: measured 2026-12-04,
# the same 1 s stall passed 19/19 at idle and only tripped once host contention
# stretched the read cadence past a second. The knob kept whole seconds, so the
# bound's own path needed load generators to reach. Milliseconds fix that; %N
# is not portable, hence the fallback.
now_ms() {
    local ns
    ns=$(date +%s%N 2>/dev/null)
    case "$ns" in
        ''|*[!0-9]*) printf '%s\n' "$(( $(date +%s) * 1000 ))" ;;
        *) printf '%s\n' "$(( ns / 1000000 ))" ;;
    esac
}

if [ "$DRILL" != "0" ] && [ "$DRILL" != "1" ]; then
    fail "E7G_DRILL must be 0 or 1 (got '$DRILL')"
fi
if [ "$TOOTH_BUILD" != "0" ] && [ "$TOOTH_BUILD" != "1" ]; then
    fail "E7G_TOOTH must be 0 or 1 (got '$TOOTH_BUILD')"
fi
case "$WORKLOAD_STALL_S" in
    ''|*[!0-9.]*|*.*.*|.*|*.) fail "E7G_WORKLOAD_S must be a positive number of seconds (got '$WORKLOAD_STALL_S')" ;;
esac
WORKLOAD_STALL_MS=$(awk -v v="$WORKLOAD_STALL_S" 'BEGIN { printf "%d", v * 1000 }')
[ "$WORKLOAD_STALL_MS" -gt 0 ] || \
    fail "E7G_WORKLOAD_S must be greater than zero (got '$WORKLOAD_STALL_S')"
case "$WORKLOAD_CEIL_S" in
    ''|*[!0-9.]*|*.*.*|.*|*.) fail "E7G_WORKLOAD_CEIL_S must be a positive number of seconds (got '$WORKLOAD_CEIL_S')" ;;
esac
WORKLOAD_CEIL_MS=$(awk -v v="$WORKLOAD_CEIL_S" 'BEGIN { printf "%d", v * 1000 }')
[ "$WORKLOAD_CEIL_MS" -gt 0 ] || \
    fail "E7G_WORKLOAD_CEIL_S must be greater than zero (got '$WORKLOAD_CEIL_S')"
[ "$WORKLOAD_CEIL_MS" -ge "$WORKLOAD_STALL_MS" ] || \
    fail "E7G_WORKLOAD_CEIL_S ($WORKLOAD_CEIL_S) must be at least E7G_WORKLOAD_S ($WORKLOAD_STALL_S)"
case "$SPAWN_STALL_S" in
    ''|*[!0-9]*|0) fail "E7G_SPAWN_STALL_S must be a positive integer (got '$SPAWN_STALL_S')" ;;
esac
case "$SPAWN_CEIL_S" in
    ''|*[!0-9]*|0) fail "E7G_SPAWN_CEIL_S must be a positive integer (got '$SPAWN_CEIL_S')" ;;
esac
[ "$SPAWN_CEIL_S" -ge "$SPAWN_STALL_S" ] || \
    fail "E7G_SPAWN_CEIL_S ($SPAWN_CEIL_S) must be at least E7G_SPAWN_STALL_S ($SPAWN_STALL_S)"
case "$FAULT_CEIL_S" in
    ''|*[!0-9]*|0) fail "E7G_FAULT_CEIL_S must be a positive integer (got '$FAULT_CEIL_S')" ;;
esac
case "$TEARDOWN_CEIL_S" in
    ''|*[!0-9]*|0) fail "E7G_TEARDOWN_CEIL_S must be a positive integer (got '$TEARDOWN_CEIL_S')" ;;
esac
# The Makefile's knob is EMPTY-or-1: 0 is refused by name (it cannot be told
# apart from an unset value in the config stamp). The control build therefore
# passes the empty string; only the teeth build passes 1.
TOOTH_MAKE=""
[ "$TOOTH_BUILD" = "1" ] && TOOTH_MAKE=1
if [ "$BUILD" = "1" ]; then
    if [ "$GROUP" -eq 1 ]; then
        echo "=== build: x86-iso-e3 E3_INIT_FEATURES=e3_envs,e7_gate E7_GROUP_CKPT=1 X86_E3_ISO=$ISO ==="
        make x86-iso-e3 E3_INIT_FEATURES=e3_envs,e7_gate E7_GROUP_CKPT=1 \
            E7_SLOW_BOOT=0 E7_TOOTH= X86_E3_ISO="$ISO" || \
            fail "the group checkpoint image did not build"
    elif [ "$SELF" -eq 1 ]; then
        echo "=== build: x86-iso-e3 E3_INIT_FEATURES=e3_envs,e7_gate E7_SELFKILL=1 X86_E3_ISO=$ISO ==="
        make x86-iso-e3 E3_INIT_FEATURES=e3_envs,e7_gate E7_SELFKILL=1 \
            X86_E3_ISO="$ISO" || fail "the self-kill image did not build"
    else
        echo "=== build: x86-iso-e3 E3_INIT_FEATURES=e3_envs,e7_gate E7_SLOW_BOOT=$DRILL E7_TOOTH=${TOOTH_MAKE:-<empty>} X86_E3_ISO=$ISO ==="
        make x86-iso-e3 E3_INIT_FEATURES=e3_envs,e7_gate E7_SLOW_BOOT="$DRILL" \
            E7_TOOTH="$TOOTH_MAKE" X86_E3_ISO="$ISO" || fail "the gate image did not build"
    fi
fi
[ -f "$ROOT/$ISO" ] || fail "no image at $ISO (E7G_BUILD=0 needs a prebuilt one)"

echo "=== accel: $ACCEL (smp=$SMP) ==="

boot() {   # boot <log> <tag> -> sets QPID, PORT
    local log="$1" tag="$2"
    local ser="$ART/ser_${tag}"
    PORT="${E7G_PORT:-}"
    [ -n "$PORT" ] || PORT=$(bash tests/free_port.sh) || exit 2
    rm -f "$ser.in" "$ser.out"
    mkfifo "$ser.in" "$ser.out" || fail "could not make the serial pipes"
    cat "$ser.out" > "$log" &
    CATPID=$!
    qemu-system-x86_64 -cdrom "$ROOT/$ISO" \
        -drive id=disk,file="$IMG",if=none,format=raw \
        -device nvme,drive=disk,serial=slsdev0 \
        -netdev user,id=net0,hostfwd=tcp:127.0.0.1:$PORT-:3000 \
        -device e1000,netdev=net0,mac=52:54:00:12:34:07 \
        -display none -m 1G -smp "$SMP" -boot d -monitor none \
        $ACCEL \
        -serial pipe:"$ser" 2>"$ART/${tag}_qerr.txt" &
    QPID=$!
    bash tests/grub_select_kernel_only.sh "$ser.in" "$log" "$QPID" "$ENTRY" || \
        fail "grub entry $ENTRY did not boot ($tag)"
    local ready=1 i
    for i in $(seq 1 480); do
        if grep -aq "unified=1" "$log" 2>/dev/null && \
           grep -aq "Listening on port 3000" "$log" 2>/dev/null && \
           [ "$(grep -acF '[INIT] heartbeat' "$log")" -ge 5 ]; then
            ready=0; break
        fi
        kill -0 "$QPID" 2>/dev/null || fail "QEMU exited before the control plane was up ($tag)"
        sleep 0.5
    done
    [ "$ready" -eq 0 ] || fail "the unified boot did not reach its markers ($tag)"
    echo "up($tag): control plane on $PORT"
}

api() {
    local out="$1"; shift
    local code
    code=$(curl -s --max-time 600 -w '%{http_code}' \
        -H "Authorization: Bearer $TOKEN" \
        -H "Content-Type: application/json" -o "$out" "$@" 2>/dev/null)
    echo "  [api] $* -> HTTP $code (body: $(cat "$out" 2>/dev/null))" >&2
    [ "$code" = "200" ]
}
jval() {
    python3 - "$1" "$2" <<'PY' 2>/dev/null
import json, sys
try:
    d = json.load(open(sys.argv[1]))
except Exception:
    sys.exit(0)
v = d.get(sys.argv[2], "")
print("" if v is None else v)
PY
}
power_off() {
    kill "$QPID" 2>/dev/null; wait "$QPID" 2>/dev/null
    kill "$CATPID" 2>/dev/null
    QPID=""; CATPID=""
}

# Boot 1: create the designated environment, run the workload to the copy
# continuation, checkpoint, power off. Sets PID. Shared by --live and --teeth
# so the two arms capture the SAME thing (one capture, five replays, is what
# makes the teeth a comparison rather than five unrelated runs).
gate_capture() {
    echo "=== boot 1: create, workload to the stop, checkpoint ==="
    boot "$L1" one
    BASE="http://127.0.0.1:$PORT"

    api "$WD/pcreate.json" -X POST -d '{"name":"e7gate"}' "$BASE/api/partitions" || fail "POST /api/partitions"
    PID=$(jval "$WD/pcreate.json" partition_id)
    [ -n "$PID" ] && [ "$PID" != "0" ] || fail "no partition id"
    echo "partition=$PID"

    api "$WD/create.json" -X POST -d '{"index":1}' "$BASE/api/partition/$PID/env" || fail "POST env"
    echo "create: $(cat "$WD/create.json")"

    local spawned=0 held=0 i
    if [ "$DRILL" = "1" ]; then
        # The drill's boot stretch is a pure compute burst, not a hang: a
        # fixed 120 s total failed a slower host while the sidecar was still
        # RUNNING. Extend the drill's spawn wait while the serial log grows;
        # a no-progress stall and an absolute ceiling still bound it. The
        # plain gate keeps the old fixed 120 s total, so a plain boot that
        # never spawns still fails promptly.
        local start_s last_progress_s last_bytes now bytes extended=0
        start_s=$(date +%s)
        last_progress_s=$start_s
        last_bytes=0
        while :; do
            grep -aqF "[E7] firstuser: spawned" "$L1" && { spawned=1; break; }
            kill -0 "$QPID" 2>/dev/null || fail "QEMU exited before the tenant spawned"
            now=$(date +%s)
            bytes=$(wc -c < "$L1" 2>/dev/null || echo 0)
            if [ "$bytes" -gt "$last_bytes" ]; then
                last_bytes=$bytes
                last_progress_s=$now
            fi
            if [ "$extended" -eq 0 ] && [ "$now" -ge "$((start_s + 120))" ]; then
                echo "note: drill tenant-spawn wait extended past 120s — guest still progressing ($bytes log bytes); stall=${SPAWN_STALL_S}s ceiling=${SPAWN_CEIL_S}s"
                extended=1
            fi
            [ "$((now - last_progress_s))" -lt "$SPAWN_STALL_S" ] || \
                fail "the gate tenant never spawned (no guest progress for ${SPAWN_STALL_S}s; $bytes log bytes; ceiling ${SPAWN_CEIL_S}s)"
            [ "$((now - start_s))" -lt "$SPAWN_CEIL_S" ] || \
                fail "the gate tenant never spawned (${SPAWN_CEIL_S}s ceiling; last progress $((now - last_progress_s))s ago)"
            sleep 0.5
        done
    else
        for i in $(seq 1 240); do
            grep -aqF "[E7] firstuser: spawned" "$L1" && { spawned=1; break; }
            kill -0 "$QPID" 2>/dev/null || fail "QEMU exited before the tenant spawned"
            sleep 0.5
        done
    fi
    [ "$spawned" -eq 1 ] || fail "the gate tenant never spawned"

    if [ "$GROUP" -eq 1 ]; then
        # TG-2d's deterministic point: the kernel prints this line only after
        # every member of the gate group is parked on the same futex word, so
        # the capture that follows sees a coherent FORM_FUTEX barrier.
        for i in $(seq 1 480); do
            grep -aqF "[E7-GATE] group barrier:" "$L1" && { held=1; break; }
            kill -0 "$QPID" 2>/dev/null || fail "QEMU exited before the group barrier formed"
            sleep 0.5
        done
        [ "$held" -eq 1 ] || fail "the two-thread tenant never reached its futex barrier"
        grep -aF "[E7-GATE] group barrier:" "$L1" | tail -1
        echo "--- worker/main markers before capture:"
        grep -aE "G2-(START|TIDS|SHARED-WRITE|BARRIER|WORKER-READY)" "$L1" | tail -8
    else
    # The checkpoint is armed at the tenant's OWN continuation (the fourth
    # 64 KiB read, src_off=196608), which the kernel holds before forwarding;
    # waiting for that line is what makes the captured posture deterministic
    # instead of a race with the copy.
    # The stop is the tenant's own fourth 64 KiB read over a 512 KiB image, and
    # how long it takes is the guest's throughput, not a fact about the gate.
    # So this wait has the pour's wait shape: a STALL window restarted by any
    # serial growth (the tenant prints every read offset) with an absolute
    # ceiling. A fixed 240 s failed a healthy -accel kvm guest at off=0x8800
    # (measured 2026-11-30) while it was still copying.
    local stop_start stop_last stop_bytes stop_now stop_bytes_now
    stop_start=$(date +%s); stop_last=$stop_start; stop_bytes=0
    while :; do
        grep -aqF "[E7-GATE] held at the copy continuation" "$L1" && { held=1; break; }
        kill -0 "$QPID" 2>/dev/null || fail "QEMU exited before the tenant reached its stop"
        stop_now=$(date +%s)
        stop_bytes_now=$(wc -c < "$L1" 2>/dev/null || echo 0)
        if [ "$stop_bytes_now" -gt "$stop_bytes" ]; then
            stop_bytes=$stop_bytes_now
            stop_last=$stop_now
        fi
        [ "$((stop_now - stop_last))" -lt "$STOP_STALL_S" ] || \
            fail "the tenant never reached the copy continuation (no guest progress for ${STOP_STALL_S}s; $stop_bytes_now log bytes; ceiling ${STOP_CEIL_S}s)"
        [ "$((stop_now - stop_start))" -lt "$STOP_CEIL_S" ] || \
            fail "the tenant never reached the copy continuation (${STOP_CEIL_S}s ceiling; last progress $((stop_now - stop_last))s ago)"
        sleep 0.5
    done
    [ "$held" -eq 1 ] || fail "the tenant never reached the copy continuation"
    grep -aF "[E7-GATE] held" "$L1" | tail -1
    echo "--- reads before the stop:"
    grep -aF "[E7-GATE] read off=" "$L1" | tail -5
    fi

    api "$WD/checkpoint.json" -X POST "$BASE/api/checkpoint" || fail "POST /api/checkpoint"
    echo "checkpoint: $(cat "$WD/checkpoint.json")"
    grep -aqF "captured partition=$PID index=1" "$L1" || fail "the capture line never appeared"
    grep -aF "[ENV_PAYLOAD] capture:" "$L1" | tail -4

    echo "=== power off (the checkpoint is on the NVMe image) ==="
    power_off
}

# Boot 2: adopt + replay, with the restore body given (P1a's `payload` knob
# and, in a teeth build, `tooth`). Waits for the workload's own conclusion —
# the tenant's exit tears its address space down, or a fault — because a
# tooth's failure is only over when the task is reaped, and the replayed
# console bytes can echo an old `Done:` before the run has done anything.
gate_replay() {   # gate_replay <log> <tag> <body> <artifact-dir>
    local log="$1" tag="$2" body="$3" ard="$4" refused_lines
    # The serial log IS the recording's boot2.log, and boot() opens it for
    # writing before anything else — so its directory has to exist first.
    mkdir -p "$ard" "$(dirname "$log")" || fail "cannot create $ard"
    echo "=== boot 2 ($tag): adopt + replay${body:+ body=$body} ==="
    boot "$log" "$tag"
    BASE="http://127.0.0.1:$PORT"

    echo "--- adopted records:"
    grep -aE "ENV_CKPT|adopt" "$log" | head -10

    api "$ard/restore.json" -X POST -d "$body" "$BASE/api/env/restore" || \
        fail "POST /api/env/restore did not answer (tail: $(tail -c 400 "$log"))"
    echo "restore: $(cat "$ard/restore.json")"
    case "$(cat "$ard/restore.json")" in
        *'"ok":"true"'*) : ;;
        *) fail "the restore route refused the request: $(cat "$ard/restore.json")" ;;
    esac

    # A restore that poured nothing has no resumed workload to wait for: the
    # caller retries on a fresh copy, and sitting out E7G_WORKLOAD_S first
    # would bury that retry under fifteen minutes of a boot with no tenant in
    # it. The report is the authority: payloads=0 means no bytes were applied,
    # whatever a background heal may try later.
    if [ "$(jval "$ard/restore.json" payloads)" = "0" ]; then
        # A recording even when nothing poured: facts are what the retry note
        # and a --replay read, and an attempt with no facts is indistinguishable
        # from a broken directory. `drill` belongs here for the same reason its
        # absence was invisible: assert_artifacts() decides whether D1/D2 apply
        # by reading it, so an omitted key made a refused pour on the DRILL
        # build report "the recording says drill=0 (the plain gate image)" —
        # the drill clauses were skipped and the build was misnamed, when the
        # refusal is exactly the run whose drill evidence D1/D2 must judge.
        {
            echo "drill=$DRILL"
            echo "payloads=0"
            echo "payload_skips=$(jval "$ard/restore.json" payload_skips)"
            echo "tooth=$(jval "$ard/restore.json" tooth)"
            echo "partition=$PID"
        } > "$ard/facts"
        # The kernel names the reason in the transcript: a withheld pour in
        # env_service.c's "[ENV_PAYLOAD] contents not restored ...", a refused
        # record in "[ENV_RESTORE] last refusal: ...". Echo both into the run's
        # log now, so the reason survives in the evidence even if the kept
        # attempt directory is later moved or pruned.
        refused_lines=$({ grep -aF "[ENV_PAYLOAD] contents not restored" "$log" | tail -2
                          grep -aF "[ENV_RESTORE] last refusal:" "$log" | tail -1; } 2>/dev/null)
        if [ -n "$refused_lines" ]; then
            echo "--- the attempt's refusal lines:"
            printf '%s\n' "$refused_lines"
        fi
        echo "note: the restore poured nothing (payloads=0) — nothing to wait for; powering off"
        sleep 2
        power_off
        return 0
    fi

    local i=0 fault_iter=-1 fault_cut=0 done_iter=-1
    local w_start w_last w_bytes w_now w_bytes_now w_reads w_reads_now bound_cut=""
    # The resumed workload's wait has the stop's shape: a no-progress stall
    # restarted by any serial growth (the tenant prints every read offset),
    # with an absolute ceiling. A fixed total failed a healthy guest at
    # `read off=0x6EC00` on a loaded host (measured 2026-12-04) while it was
    # still copying, and B4/B6/B7 then reddened on the bound rather than on
    # the copy. The group arm keeps its own teardown ceiling below.
    # Sampled in milliseconds, not `date +%s`: the knob accepts a fraction of a
    # second, so the stall has to be resolved below one.
    w_start=$(now_ms); w_last=$w_start; w_bytes=0; w_reads=0
    # The group boot's last line is not G2-DONE: the leader's exit_group still
    # has to reach the group teardown, which prints "[E7] group exit:" a yield
    # or two later. Breaking on G2-DONE alone and powering off after a fixed
    # 2 s cut one recording mid-word ("...headroom=122304 deep") with the
    # teardown line never flushed, so G2.7 reddened on a finished boot. Wait
    # for the teardown itself, bounded (TEARDOWN_CEIL_S) so a boot that never
    # tears down still ends and still reddens.
    while :; do
        i=$((i + 1))
        if [ "$GROUP" -eq 1 ]; then
            if grep -aqF "G2-DONE" "$log"; then
                [ "$done_iter" -lt 0 ] && done_iter=$i
                grep -aqF "[E7] group exit:" "$log" && break
                [ $((i - done_iter)) -ge $((TEARDOWN_CEIL_S * 2)) ] && break
            fi
        else
            grep -aq "frame(s) freed" "$log" && break
        fi
        kill -0 "$QPID" 2>/dev/null || fail "QEMU exited before the workload concluded ($tag)"
        # A [FAULT] line is where the tenant's own exit BEGINS, not where it
        # ends: the handler still dumps the user stack and only then runs the
        # teardown B6 and B7 read ("frame(s) freed", the exit scan). This loop
        # used to break on the first [FAULT] line and power off a fixed 2 s
        # later — measured 2026-12-01: under -accel kvm both faulting teeth
        # (no-heap, fs_base) were cut off inside the stack dump with no
        # teardown, so B6/B7 reddened on a recording that had not finished,
        # while TCG completed it inside that same window. The fault now only
        # stops the wait from being open-ended: keep polling for the teardown,
        # bounded by FAULT_CEIL_S counted from the fault line itself (progress
        # cannot be the bound here — a guest that keeps printing its heartbeats
        # after a reaping fault would never silence the wait).
        if [ "$fault_iter" -lt 0 ] && grep -aqF "[FAULT]" "$log"; then
            fault_iter=$i
        fi
        if [ "$fault_iter" -ge 0 ] &&
           [ $((i - fault_iter)) -ge $((FAULT_CEIL_S * 2)) ]; then
            fault_cut=1
            break
        fi
        # Forward progress is the resumed copy's own `read off=` line, not total
        # serial growth: the kernel keeps printing between reads (measured
        # 2026-12-04 on boot 2, 2328 of 2494 lines were not reads), so growth
        # restarted the window faster than any sub-second stall could expire and
        # the bound needed host contention to be reached at all. The stall is
        # armed once the copy has produced its first read, so it cannot cut the
        # boot before B3 has a first offset to judge; the ceiling stays absolute,
        # so a guest that never starts still ends.
        w_now=$(now_ms)
        w_bytes_now=$(wc -c < "$log" 2>/dev/null || echo 0)
        # `grep -c` already prints 0 on no match while exiting 1, so `|| echo 0`
        # appended a SECOND line and the comparison then read "0\n0" (measured
        # 2026-12-04 in the teeth arm: 156 'integer expression expected'). The
        # test still evaluated false, but the wait must not depend on that.
        w_reads_now=$(grep -ac "read off=" "$log" 2>/dev/null); [ -n "$w_reads_now" ] || w_reads_now=0
        if [ "$w_reads_now" -gt "$w_reads" ]; then
            w_reads=$w_reads_now
            w_bytes=$w_bytes_now
            w_last=$w_now
        fi
        if [ "$w_reads" -gt 0 ] &&
           [ $((w_now - w_last)) -ge "$WORKLOAD_STALL_MS" ]; then
            bound_cut=stall
            break
        fi
        if [ $((w_now - w_start)) -ge "$WORKLOAD_CEIL_MS" ]; then
            bound_cut=ceiling
            break
        fi
        # A fraction-of-a-second stall is only observable if the poll is finer
        # than the window itself; 0.5 s would have hidden every sub-second one.
        sleep 0.1
    done
    # Say so when the ceiling, not the teardown, ended the wait: otherwise a
    # recording cut off mid-exit reads exactly like one whose teardown never
    # ran, and B6/B7 blame the boot instead of this bound.
    if [ "$fault_cut" -eq 1 ]; then
        echo "note: ${FAULT_CEIL_S}s after the [FAULT] line and still inside its teardown (no \"frame(s) freed\") — powering off"
    fi
    if [ "$bound_cut" = "stall" ]; then
        echo "note: ${WORKLOAD_STALL_S}s with no resumed read (${w_reads} read(s), ${w_bytes} log bytes) — powering off mid-workload; B4/B6/B7 judge that recording"
    elif [ "$bound_cut" = "ceiling" ]; then
        echo "note: ${WORKLOAD_CEIL_S}s absolute ceiling and the workload had not concluded — powering off; B4/B6/B7 judge that recording"
    fi
    if [ "$GROUP" -eq 1 ] && [ "$done_iter" -ge 0 ] && \
       ! grep -aqF "[E7] group exit:" "$log"; then
        echo "note: ${TEARDOWN_CEIL_S}s after G2-DONE and no \"[E7] group exit:\" line — powering off; G2.7 judges that recording"
    fi
    sleep 2
    power_off

    echo "--- restore lines:"
    grep -aF "[ENV_RESTORE]" "$log" | tail -6
    echo "--- payload lines:"
    grep -aF "[ENV_PAYLOAD]" "$log" | tail -6
    echo "--- tenant lines (boot 2):"
    if [ "$GROUP" -eq 1 ]; then
        grep -aE "G2-|\[E7\] linux|\[E7\] group exit|\[FAULT\]" "$log" | tail -20
    else
        grep -aE "\[backup\]|\[E7\] linux|\[FAULT\]" "$log" | tail -12
    fi
    echo "--- copies (boot 2): $(grep -acF '[backup] Copying' "$log")  done (boot 2): $(grep -acF '[backup] Done:' "$log")  faults (boot 2): $(grep -acF '[FAULT]' "$log")"

    {
        echo "drill=$DRILL"
        echo "iso=$ISO"
        echo "payloads=$(jval "$ard/restore.json" payloads)"
        echo "payload_skips=$(jval "$ard/restore.json" payload_skips)"
        echo "tooth=$(jval "$ard/restore.json" tooth)"
        echo "partition=$PID"
        echo "group=$GROUP"
    } > "$ard/facts"
    [ -f "$ard/boot2.log" ] || fail "boot 2's serial log was not recorded"
}

# A pour that was REFUSED applied nothing: the replay stands, the contents are
# not claimed, and nothing in the boot can be measured. The kernel names the
# reason in the transcript — a withheld pour in env_service.c's
# "[ENV_PAYLOAD] contents not restored ...", a refused record in
# "[ENV_RESTORE] last refusal: ..." — and this reduces it to one line, so a
# retry can say WHY it is retrying instead of just retrying.
pour_refusal() {   # pour_refusal <boot log> -> the named reason on one line, or empty
    local log="$1" line
    line=$(grep -aF "[ENV_PAYLOAD] contents not restored" "$log" 2>/dev/null | tail -1)
    if [ -z "$line" ]; then
        line=$(grep -aF "[ENV_RESTORE] last refusal:" "$log" 2>/dev/null | tail -1)
    fi
    [ -n "$line" ] || return 0
    printf '%s\n' "$line" | sed \
        -e 's/^.*contents not restored for (partition [0-9][0-9]*, index [0-9][0-9]*): //' \
        -e 's/^.*last refusal: //' \
        -e 's/ -- the replay stands.*$//' \
        -e 's/\.$//'
}

# ─── The live arm's one retry ───────────────────────────────────────────────
# The gate's posture window can expire with the record's sidecars still
# unparked on a host that is busy with something else — the teeth met this
# window first, and a live arm that came back payloads=0 measured nothing at
# all. So `--live` gets ONE retry on a FRESH COPY of the captured image, and
# the refused attempt is kept and named exactly as the teeth keep theirs.
# ONE, not "until it pours": the retry buys a second posture, never a pass.
# `fail` on exhaustion is what makes that true — the arm reddens on a pour it
# never got, rather than asserting a recording that holds no payload.
live_replays() {   # live_replays <captured image> <artifact dir> -> 0 when a pour landed
    local src="$1" ard="$2" try payloads skips reason kept kept_rel
    for try in 1 2; do
        cp --sparse=always "$src" "$ard/two.img" || \
            fail "could not copy the checkpointed image for the replay"
        IMG="$ard/two.img"
        gate_replay "$ard/boot2.log" two '{}' "$ard"
        payloads=$(fact "$ard" payloads)
        [ "$payloads" = "1" ] && return 0
        skips=$(fact "$ard" payload_skips)
        reason=$(pour_refusal "$ard/boot2.log")
        # Keep the refused attempt before the next one overwrites the very
        # files that say why: the reason must outlive the retry.
        kept="$ard/refused/two.r$try"
        kept_rel="${kept#$ART/}"
        mkdir -p "$kept" || fail "cannot keep the refused replay attempt"
        for f in boot2.log facts restore.json; do
            [ -f "$ard/$f" ] && { cp "$ard/$f" "$kept/$f" || fail "cannot keep the refused attempt's $f" ; }
        done
        printf '%s\n' "${reason:-no refusal line in the transcript}" > "$kept/reason"
        if [ "$try" -lt 2 ]; then
            echo "note: live replay attempt $try got no pour (payloads=${payloads:-?}, payload_skips=${skips:-?}) — ${reason:-no refusal line in the transcript}; kept in $kept_rel; retrying once on a fresh copy"
        else
            echo "note: live replay attempt $try got no pour (payloads=${payloads:-?}, payload_skips=${skips:-?}) — ${reason:-no refusal line in the transcript}; kept in $kept_rel"
        fi
    done
    fail "the live replay was refused on both attempts — an empty replay measured nothing, so this is a red, not a retry (reasons kept under $ART/refused/, artifacts in $ART)"
}

assert_group() {   # TG-2d: the two-thread barrier replay
    local d="$1" b1="$1/boot1.log" b2="$1/boot2.log"
    local gl gid threads cap0 cap1 ad0 ad1 rsp0 rsp1 rel tmo sum n
    local nsib reglines regs nheld unpaired hl spid
    if [ ! -f "$b1" ] || [ ! -f "$b2" ]; then
        bad "G2.0. the group recording needs boot1.log and boot2.log in $d"
        return
    fi

    gl=$(grep -aF "[E7-GATE] group barrier:" "$b1" | tail -1)
    gid=$(printf '%s\n' "$gl" | sed -n 's/.*group=\([0-9][0-9]*\).*/\1/p')
    threads=$(printf '%s\n' "$gl" | sed -n 's/.*threads=\([0-9][0-9]*\).*/\1/p')
    if [ -n "$gid" ] && [ "$threads" = "2" ]; then
        ok "G2.1a. the kernel saw the whole group at one barrier before the checkpoint (group=$gid threads=2)"
    else
        bad "G2.1a. no 'group barrier' line with two threads — the capture was not taken at a coherent group stop (line: ${gl:-none})"
    fi

    cap0=$(grep -aF "capture: task" "$b1" | grep -aF "group=$gid thread=0" | \
           grep -aF "kind=2" | grep -aF "form=4" | tail -1)
    cap1=$(grep -aF "capture: task" "$b1" | grep -aF "group=$gid thread=1" | \
           grep -aF "kind=2" | grep -aF "form=4" | tail -1)
    if [ -n "$cap0" ] && [ -n "$cap1" ]; then
        ok "G2.1b. both group threads were captured as FORM_FUTEX with their recorded indexes (thread 0 and 1)"
    else
        bad "G2.1b. the capture does not carry two kind=2/form=4 tasks for group ${gid:-?} — one thread is missing or was recorded as runnable"
    fi

    if grep -aqF "restore group $gid: created 1 held sibling(s) on one root" "$b2" && \
       grep -aqF "HELD sibling for restore group=$gid thread=1" "$b2"; then
        ok "G2.2. the replay create built the recorded sibling under the leader's group and one root before the pour"
    else
        bad "G2.2. the replay create did not build the held sibling at thread 1 under group $gid — the payload would have no second descriptor to adopt"
    fi

    # P1-A: the restore mints a pair per ADOPTED sibling, not one for the
    # group. G2.8's no-re-clone check cannot see the difference — a restored
    # group that kept only the group pair has the same transcript minus this
    # announcement — so pin the registration itself: one pair per recorded
    # sibling, announced on the child's own tid. Match on the tid the HELD
    # line names: the pair is keyed on tid, and the kernel does not promise
    # that a sibling's tid equals its descriptor PID.
    nsib=$(sed -n "s/.*restore group ${gid}: created \([0-9][0-9]*\) held sibling(s).*/\1/p" "$b2" | tail -1)
    reglines=$(grep -aF '[E7] linux: num=4C545031' "$b2")
    regs=$(grep -acF '[E7] linux: num=4C545031' "$b2")
    nheld=0
    unpaired=""
    while IFS= read -r hl; do
        [ -n "$hl" ] || continue
        nheld=$((nheld + 1))
        stid=$(printf '%s\n' "$hl" | sed -n 's/.* tid=\([0-9][0-9]*\) .*/\1/p')
        if [ -z "$stid" ]; then
            unpaired="${unpaired}${unpaired:+ }(no tid on HELD line)"
            continue
        fi
        case "$reglines" in
            *"tid=${stid} pair registered"*) ;;
            *) unpaired="${unpaired}${unpaired:+ }tid=${stid}" ;;
        esac
    done < <(grep -aF "HELD sibling for restore group=$gid thread=" "$b2")
    if [ -n "$nsib" ] && [ "$nheld" = "$nsib" ] && [ "$regs" = "$nsib" ] && [ -z "$unpaired" ]; then
        ok "G2.2b. the restore minted its own pair for each adopted sibling ($nsib registration(s) on tag 4C545031), not the group pair"
    else
        bad "G2.2b. the restored siblings did not each get a per-thread pair (siblings=${nsib:-?}, HELD lines=$nheld, registrations=$regs${unpaired:+, unpaired: $unpaired}) — they came back on the group pair and would be mute on their first forward"
    fi

    ad0=$(grep -aF "linux task 'e7.gate.user.0' adopted at" "$b2" | \
          grep -aF "group=$gid thread=0" | grep -aF "form=4" | tail -1)
    ad1=$(grep -aF "linux task 'e7.gate.user.0' adopted at" "$b2" | \
          grep -aF "group=$gid thread=1" | grep -aF "form=4" | tail -1)
    rsp0=$(printf '%s\n' "$ad0" | sed -n 's/.* rsp=\(0x[0-9a-fA-F]*\).*/\1/p')
    rsp1=$(printf '%s\n' "$ad1" | sed -n 's/.* rsp=\(0x[0-9a-fA-F]*\).*/\1/p')
    if [ -n "$ad0" ] && [ -n "$ad1" ] && [ -n "$rsp0" ] && [ -n "$rsp1" ] && [ "$rsp0" != "$rsp1" ]; then
        ok "G2.3. both captured contexts were installed (leader rsp=$rsp0, sibling rsp=$rsp1), each on its own stack"
    else
        bad "G2.3. the replay did not adopt two distinct FORM_FUTEX contexts (leader='${ad0:-none}', sibling='${ad1:-none}')"
    fi

    rel=$(grep -aF "restored group $gid released 2 held threads together" "$b2" | tail -1)
    tmo=$(grep -anF "G2-WORKER-TIMEOUT r=-110" "$b2" | head -1 | cut -d: -f1)
    rel_l=$(grep -anF "restored group $gid released 2 held threads together" "$b2" | head -1 | cut -d: -f1)
    if [ -n "$rel" ] && [ -n "$tmo" ] && [ -n "$rel_l" ] && [ "$tmo" -gt "$rel_l" ]; then
        ok "G2.4. the barrier was restored as a wait: the group was released as one, and the worker's re-armed timeout woke it later (line $tmo after release line $rel_l)"
    else
        bad "G2.4. no group release followed by a worker timeout — the barrier was not re-enqueued, or a thread ran before the barrier"
    fi

    # Presence, not a line count: the serial trace can append a truncated
    # echo of the same write to the marker's line, which is still one write.
    if grep -aqF 'G2-SHARED=1' "$b2" && \
       grep -aqF "G2-WORKER-WAKE w=1" "$b2" && \
       grep -aqF "G2-MAIN-WAKE r=0" "$b2"; then
        ok "G2.5. the pre-barrier write is visible to the sibling after restore, and the restored worker's wake reached main (w=1, main r=0)"
    else
        bad "G2.5. the sibling did not observe the leader's pre-barrier write, or the restored wake pair is incomplete"
    fi

    # The kernel's write trace appends a TRUNCATED copy of the same line, so
    # take the first full 64-bit value, not the last match on the line.
    sum=$(grep -aoE 'G2-SUM=0x[0-9a-fA-F]{16}' "$b2" | head -1 | cut -d= -f2)
    if grep -aqF "G2-COPY=65536" "$b2" && [ "$sum" = "0xa97a7a6074da2325" ] && \
       grep -aqF "G2-DONE" "$b2"; then
        ok "G2.6. the resumed copy completed with the staged 64 KiB and its expected FNV-1a checksum ($sum)"
    else
        bad "G2.6. the resumed copy did not finish with copy=65536/sum=0xa97a7a6074da2325 (got '${sum:-none}')"
    fi

    n=$(grep -acF "[E7] group exit: group $gid" "$b2")
    if [ "$n" -eq 1 ] && grep -aqF "torn down once" "$b2"; then
        ok "G2.7. the group tore down exactly once after the copy"
    else
        bad "G2.7. expected exactly one group teardown, found $n — two roots/cap tables or a missing teardown"
    fi

    if grep -aqF '"ok":"true"' "$d/restore.json" && \
       [ "$(fact "$d" payloads)" = "1" ] && \
       [ "$(fact "$d" payload_skips)" = "0" ] && \
       ! grep -aqF "[FAULT]" "$b2" && \
       [ "$(grep -acF '[E7] clone:' "$b2")" -eq 0 ]; then
        ok "G2.8. the restore poured (payloads=1, skips=0), no fault and no second clone/start — the resumed group did not restart"
    else
        bad "G2.8. the group replay did not pour cleanly, faulted, or cloned again (payloads=$(fact "$d" payloads), skips=$(fact "$d" payload_skips))"
    fi
}

# ─── The self-kill arm: the deferred branch, observed live ─────────────────
# process_kill() defers a RUNNING target, and the scheduler tears it down on
# its next pass. Nothing else in the gate reaches that branch — every recorded
# kill targets a parked task — so this mode builds the one image whose gate
# stop asks for the running tenant's own death, then asserts the request, the
# deferral, the teardown and the scan in one boot. No checkpoint is involved:
# the tenant is killed at the copy continuation, so the workload cannot finish.
assert_selfkill() {
    local d="$1"
    local b="$d/boot1.log"
    local stop exitl n tl el stop_span stop_deep sk_pid defer_line
    if [ ! -f "$b" ]; then
        bad "S1. the self-kill boot has no log at $b"
        return
    fi
    # process_kill() has TWO deferral messages, and the gate tenant reaches the
    # first one: it is a Linux thread-group leader, so kernel/process.c's group
    # branch prints "group N kill deferred (member P running)" and returns
    # before the non-group branch's "PID P kill deferred (running)". Both state
    # the same thing — the task the stop asked to kill was RUNNING and was
    # deferred — so both are accepted, and the pid they name must be the pid
    # the request named: a deferral of some other task proves nothing.
    sk_pid=$(grep -aoE 'self-kill: process_kill\(pid=[0-9]+\)' "$b" | head -1 | grep -oE '[0-9]+')
    defer_line=""
    if [ -n "$sk_pid" ]; then
        defer_line=$(grep -aoE "\[PROC\] (PID $sk_pid kill deferred \(running\)|group [0-9]+ kill deferred \(member $sk_pid running\))" "$b" | head -1)
    fi
    if grep -aqF "[E7-GATE] self-kill:" "$b" && [ -n "$defer_line" ]; then
        ok "S1. the kill was requested while the tenant was RUNNING and process_kill() deferred it ($(grep -aoF "[E7-GATE] self-kill: process_kill(pid=$sk_pid)" "$b" | head -1); ${defer_line})"
    elif [ -z "$sk_pid" ]; then
        bad "S1. no self-kill request line naming a pid — the stop arm did not fire"
    else
        bad "S1. the kill of pid $sk_pid was not deferred as RUNNING — no 'PID $sk_pid kill deferred (running)' and no 'group N kill deferred (member $sk_pid running)': process_kill() did not see the task RUNNING"
    fi
    if grep -aqE "\[PROC\] PID [0-9]+ '[^']*' deferred teardown \(killed while running\)" "$b"; then
        ok "S2. the scheduler's deferred branch tore the tenant down ($(grep -aoE "\[PROC\] PID [0-9]+ '[^']*' deferred teardown" "$b" | head -1))"
    else
        bad "S2. no deferred-teardown line — the scheduler never swept the task it had deferred"
    fi
    n=$(grep -acF "[E7-GATE] stack hwm (exit):" "$b")
    exitl=$(grep -aF "[E7-GATE] stack hwm (exit):" "$b" | tail -1)
    tl=$(grep -anE "deferred teardown \(killed while running\)" "$b" | head -1 | cut -d: -f1)
    if [ "$n" -eq 1 ] && [ -n "$exitl" ] && [ -n "$tl" ]; then
        el=$(grep -anF "[E7-GATE] stack hwm (exit):" "$b" | head -1 | cut -d: -f1)
        if [ "$el" -gt "$tl" ]; then
            ok "S3. exactly one stack scan, and it follows the deferred-teardown line (line $el after $tl) — the scan happens at the teardown, not at the request"
        else
            bad "S3. the exit scan (line $el) does not follow the deferred teardown (line $tl) — the scan is not being taken at the teardown"
        fi
    else
        bad "S3. expected exactly one exit scan after a deferred teardown; found $n exit line(s), teardown line '${tl:-none}'"
    fi
    stop=$(grep -aF "[E7-GATE] stack hwm (stop):" "$b" | tail -1)
    if [ -z "$stop" ]; then
        bad "S4. the stop measurement is missing — the arm killed the task before its stack was recorded"
        return
    fi
    hwm_parse "$stop" stop || { bad "S4. $CM"; return; }
    stop_span="$HWM_SPAN_V"; stop_deep="$HWM_DEEP_V"
    hwm_parse "$exitl" exit || { bad "S4. $CM"; return; }
    if [ "$HWM_SPAN_V" -ne "$stop_span" ]; then
        bad "S4. the deferred scan sees span $HWM_SPAN_V, the stop $stop_span — the same stack was not scanned"
    elif [ "$HWM_DEEP_V" -lt "$stop_deep" ]; then
        bad "S4. the deferred scan is shallower ($HWM_DEEP_V) than the stop ($stop_deep) — it is not the same stack's deepest point"
    else
        ok "S4. the deferred scan re-measures the same stack: deepest $HWM_DEEP_V below the entry %rsp ($stop_deep at the stop), $HWM_HR_V of $HWM_ALLOC untouched — $((HWM_HR_V * 100 / HWM_ALLOC)).$((HWM_HR_V * 1000 / HWM_ALLOC % 10))% above the floor"
    fi
    if [ "$(grep -acF '[backup] Done:' "$b")" -eq 0 ]; then
        ok "S5. the tenant was taken down mid-copy (no [backup] Done:) — the kill landed on the running workload, not after it finished"
    else
        bad "S5. the workload printed [backup] Done: before the deferred teardown — the kill did not land on the running copy"
    fi
}

if [ "$SELF" -eq 1 ]; then
    echo "=== self-kill: create, run to the stop, kill while RUNNING ==="
    rm -f "$IMG"
    truncate -s 10G "$IMG" || fail "could not make the NVMe image"
    boot "$L1" selfkill
    BASE="http://127.0.0.1:$PORT"

    api "$WD/pcreate.json" -X POST -d '{"name":"e7self"}' "$BASE/api/partitions" || fail "POST /api/partitions"
    PID=$(jval "$WD/pcreate.json" partition_id)
    [ -n "$PID" ] && [ "$PID" != "0" ] || fail "no partition id"
    echo "partition=$PID"
    api "$WD/create.json" -X POST -d '{"index":1}' "$BASE/api/partition/$PID/env" || fail "POST env"
    echo "create: $(cat "$WD/create.json")"

    # The request lands when the TENANT's own read reaches the copy continuation
    # -- a fact about the guest's throughput, not about the self-kill case -- so
    # this wait has the stop wait's shape: a stall window restarted by any
    # serial growth, with an absolute ceiling. The fixed 240 s this used to be
    # (480 x 0.5 s) failed a healthy boot on a loaded host (measured 2026-12-01,
    # -accel kvm: the tenant was still inside its signal frames' syscalls when
    # the loop's count ran out, it powered the VM off anyway, and S1-S4 reddened
    # for a stop that had not happened yet, with no line saying so). The
    # clauses are untouched; only how long the arm waits for its own subject is.
    sk_start=$(date +%s); sk_last=$sk_start; sk_bytes=0; sk_now=0; sk_bytes_now=0
    while :; do
        grep -aqF "deferred teardown (killed while running)" "$L1" && break
        kill -0 "$QPID" 2>/dev/null || fail "QEMU exited before the deferred teardown"
        sk_now=$(date +%s)
        sk_bytes_now=$(wc -c < "$L1" 2>/dev/null || echo 0)
        if [ "$sk_bytes_now" -gt "$sk_bytes" ]; then
            sk_bytes=$sk_bytes_now
            sk_last=$sk_now
        fi
        [ "$((sk_now - sk_last))" -lt "$STOP_STALL_S" ] || \
            fail "the tenant never reached the stop the self-kill is requested at (no guest progress for ${STOP_STALL_S}s; $sk_bytes_now log bytes; ceiling ${STOP_CEIL_S}s)"
        [ "$((sk_now - sk_start))" -lt "$STOP_CEIL_S" ] || \
            fail "the tenant never reached the stop the self-kill is requested at (${STOP_CEIL_S}s ceiling; last progress $((sk_now - sk_last))s ago)"
        sleep 0.5
    done
    sleep 1
    power_off

    echo "=== self-kill clauses ==="
    assert_selfkill "$ART"
    if [ "$fails" -ne 0 ]; then
        echo "e7_gate_check: $fails clause(s) failed; artifacts in $ART"
        exit 1
    fi
    echo "e7_gate_check: the self-kill case is observed — deferred while RUNNING, torn down and scanned by the scheduler; artifacts in $ART"
    exit 0
fi

if [ "$GROUP" -eq 1 ]; then
    rm -f "$IMG"
    truncate -s 10G "$IMG" || fail "could not make the NVMe image"
    gate_capture
    L2="$ART/boot2.log"
    gate_replay "$L2" group-two '{}' "$ART"

    echo "=== TG-2d group clauses (the recording is reusable with --replay $ART) ==="
    assert_group "$ART"

    if [ "$fails" -ne 0 ]; then
        echo "e7_gate_check: $fails group clause(s) failed; artifacts in $ART"
        exit 1
    fi
    echo "e7_gate_check: the two-thread group replay passes — artifacts in $ART"
    exit 0
fi

if [ "$LIVE" -eq 1 ]; then
    rm -f "$IMG"
    truncate -s 10G "$IMG" || fail "could not make the NVMe image"
    gate_capture
    # The capture, before any replay writes to the image it holds: the retry
    # needs the post-checkpoint bytes as the capture left them, not as the
    # refused boot left them.
    CAP_IMG="$IMG"
    live_replays "$CAP_IMG" "$ART"

    echo "=== gate clauses (the recording is reusable with --replay $ART) ==="
    assert_artifacts "$ART"

    if [ "$fails" -ne 0 ]; then
        echo "e7_gate_check: $fails clause(s) failed; artifacts in $ART"
        exit 1
    fi
    echo "e7_gate_check: the gate run passes — artifacts in $ART"
    exit 0
fi

# ─── The teeth arm ─────────────────────────────────────────────────────────
# One capture, then five replays over SPARSE COPIES of the post-checkpoint
# image: the control must be fully green (the arms do not fire unselected) and
# each tooth must redden exactly its declared set, with its own line in the
# transcript. The copy is `--sparse=always` so the 10 GiB image costs its
# allocated extents, not ten gigabytes multiplied by six.
rm -f "$IMG"
truncate -s 10G "$IMG" || fail "could not make the NVMe image"
gate_capture

echo "=== the teeth: one capture, five replays ==="
TC="$ART/teeth"
mkdir -p "$TC" || fail "cannot create $TC"
# The capture is the SOURCE for every copy: a replay must not be asked to
# carry the next tooth's checkpoint, and the record surviving a replay is a
# property of the record layer, not something this loop may lean on.
SRC_IMG="$IMG"
retries=0

# A replay whose pour was REFUSED never applied its tooth: all four breaks
# live in the pour or in the forward path after it. Such a boot is not a
# tooth's red, so this arm retries it ON A FRESH COPY — bounded, and printed
# with the reason the transcript names (pour_refusal, shared with --live).
# Attribution is part of the retry: the attempt's own transcript is kept under
# $TC/refused/ before the next attempt's directory replaces it, so the
# counters are never the only account of why a replay came back empty. A pour
# that refuses EVERY attempt fails the run instead of being retried away.
replay_for_tooth() {   # <name> <tag-base> <body> -> 0 when the pour landed
    local name="$1" tag="$2" body="$3" try payloads skips reason kept kept_rel
    for try in 1 2 3; do
        [ "$try" -gt 1 ] && retries=$((retries + 1))
        cp --sparse=always "$SRC_IMG" "$TC/$name.img" || \
            fail "could not copy the checkpointed image for $name"
        IMG="$TC/$name.img"
        rm -rf "$TC/$name"
        gate_replay "$TC/$name/boot2.log" "${tag}r$try" "$body" "$TC/$name"
        # The capture log belongs to every replay's recording: B7's stop
        # measurement is taken in boot 1, and a tooth directory carrying only
        # boot 2 could not be replayed on its own.
        cp "$ART/boot1.log" "$TC/$name/boot1.log" || \
            fail "could not attach the capture log to $name"
        payloads=$(fact "$TC/$name" payloads)
        skips=$(fact "$TC/$name" payload_skips)
        if [ "$payloads" = "1" ]; then return 0; fi
        reason=$(pour_refusal "$TC/$name/boot2.log")
        # Keep the refused attempt's evidence before the loop's next
        # `rm -rf "$TC/$name"` — boot2.log is where the reason is written, and
        # the facts and the route's report are what a --replay reader needs to
        # see that this attempt was refused rather than absent.
        kept="$TC/refused/$name.r$try"
        kept_rel="${kept#$ART/}"
        mkdir -p "$kept" || fail "cannot keep the refused $name attempt"
        for f in boot2.log facts restore.json; do
            if [ -f "$TC/$name/$f" ]; then
                cp "$TC/$name/$f" "$kept/$f" || fail "cannot keep $name's $f"
            fi
        done
        printf '%s\n' "${reason:-no refusal line in the transcript}" > "$kept/reason"
        echo "note: $name attempt $try got no pour (payloads=${payloads:-?}, payload_skips=${skips:-?}) — ${reason:-no refusal line in the transcript}; kept in $kept_rel; retrying on a fresh copy"
    done
    return 1
}

i=0
for tooth in control descriptor no-fd no-heap fs_base; do
    i=$((i + 1))
    case "$tooth" in
        control)   body='{}' ;;
        *)         body="{\"tooth\":\"$tooth\"}" ;;
    esac
    replay_for_tooth "$tooth" "t$i" "$body" || \
        fail "$tooth: no attempt got the payload poured — the run cannot measure this tooth (artifacts in $ART)"
done
IMG="$SRC_IMG"

echo "=== teeth clauses (each recording is reusable with --replay) ==="
for tooth in control descriptor no-fd no-heap fs_base; do
    echo "--- $tooth"
    assert_artifacts "$TC/$tooth"
done

if [ "$fails" -ne 0 ]; then
    echo "e7_gate_check: $fails clause(s) failed; artifacts in $ART"
    exit 1
fi
if [ "$retries" -gt 0 ]; then
    echo "e7_gate_check: $retries replay(s) were retried for a refused restore — each attempt's named reason is printed above and its transcript kept under $TC/refused/ — not a tooth's red; the recordings kept are the ones that poured"
fi
echo "e7_gate_check: the teeth redden by name — $red_count clause(s) red across descriptor/no-fd/no-heap/fs_base, each exactly where its tooth says, the control green; artifacts in $ART"
exit 0
