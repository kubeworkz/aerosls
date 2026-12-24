#!/usr/bin/env bash
# tests/single_vcpu_service_drain_check.sh — the single-vCPU service drain
# guard for Phase 5 boots.
#
# ─── The bug this exists to prevent from returning ─────────────────────────
# On a single-vCPU Phase 5 boot there is no AP running
# microkernel_service_poll(). While Ring-3 tasks stayed runnable, the kernel
# services were never polled, so the 16-deep console channel (PID 100 to the
# pid-0 kernel console service) filled and pinned 16 of the 32 message-payload
# slots. The other queued channels used the rest, NetClient::socket() failed
# with CAP_ENOSPC, and the network sidecar never woke: nettest stopped at
# "[nettest] FAIL: listener socket()".
#
# The fix has three parts that must stay together:
#   1. do_syscall() drives smp_uniprocessor_tick() when no AP is online, so
#      process-context service work runs even while Ring-3 tasks are runnable;
#   2. the call is bracketed by proc_kernel_service_enter()/leave(), and
#      process_find_current() returns kernel context while that depth is
#      nonzero, so kernel services sending on pid 0 cannot hand off from the
#      Ring-3 syscall caller;
#   3. smp_uniprocessor_tick() runs microkernel_service_poll(),
#      console_service_deferred_tick(), and cap_irq_drain_pending(), and the
#      deferred console tick calls console_service_tick() to drain the queue.
#
# Runs under tests/run_checks.sh (the tests/*_check.sh glob) and therefore in
# CI's guard step and deploy.sh's guard gate. Source-only: needs only the
# tree, so it never skips. Its teeth are proved by
# tests/single_vcpu_service_drain_check_smoke.sh.
#
# Optional ROOT argument: tests the tree at ROOT (used by the smoke's
# temporary copies). Default is this script's repo root.
#
# Exit: 0 pass, 1 fail (never 2 — there is nothing a prerequisite could miss).
set -u

ROOT="${1:-$(cd "$(dirname "$0")/.." && pwd)}"
cd "$ROOT" || { echo "FAIL: cannot enter repo root '$ROOT'"; exit 1; }

pass=0; fail=0
ok()  { echo "ok:   $1"; pass=$((pass + 1)); }
bad() { echo "FAIL: $1"; fail=$((fail + 1)); }

# Print one top-level function body (signature at column 0 through the first
# closing brace at column 0). Empty output means the signature was not found.
extract_func() {
    local file="$1" prefix="$2"
    [ -f "$file" ] || return 0
    awk -v p="$prefix" '
        index($0, p) == 1 { f = 1 }
        f { print }
        f && /^}/ { exit }
    ' "$file"
}

# First line number inside a function body matching an extended regex.
body_line() {
    local body="$1" re="$2"
    printf '%s\n' "$body" | grep -nE -- "$re" | head -n 1 | cut -d: -f1
}

# ─── 1. required files ─────────────────────────────────────────────────────
for f in kernel/syscall_dispatch.c kernel/process.c kernel/process.h \
         kernel/smp.c kernel/console_service.c; do
    if [ ! -f "$f" ]; then
        bad "$f is missing — this guard reads the single-vCPU service drain path"
    fi
done

# ─── 2. do_syscall() drives the uniprocessor drain in process context ───────
DISPATCH="$(extract_func kernel/syscall_dispatch.c \
    'uint64_t do_syscall(uint64_t num, void* arg) {')"
if [ -z "$DISPATCH" ]; then
    bad "kernel/syscall_dispatch.c: do_syscall() body not found — cannot verify the uniprocessor service drain call"
else
    if printf '%s\n' "$DISPATCH" | grep -qE 'if[[:space:]]*\([[:space:]]*!smp_ap_online\(\)[[:space:]]*\)'; then
        ok "kernel/syscall_dispatch.c: do_syscall() gates the drain on !smp_ap_online()"
    else
        bad "kernel/syscall_dispatch.c: do_syscall() must run the single-vCPU service drain under if (!smp_ap_online()) so an online AP remains the only driver"
    fi

    if printf '%s\n' "$DISPATCH" | grep -qE '^[[:space:]]*smp_uniprocessor_tick\(\);'; then
        ok "kernel/syscall_dispatch.c: do_syscall() calls smp_uniprocessor_tick()"
        tick_line="$(body_line "$DISPATCH" '^[[:space:]]*smp_uniprocessor_tick\(\);')"
    else
        bad "kernel/syscall_dispatch.c: do_syscall() must call smp_uniprocessor_tick(); without it one vCPU never drains the console queue in Phase 5 and the 32-slot message pool exhausts"
        tick_line=""
    fi

    enter_line="$(body_line "$DISPATCH" '^[[:space:]]*proc_kernel_service_enter\(\);')"
    leave_line="$(body_line "$DISPATCH" '^[[:space:]]*proc_kernel_service_leave\(\);')"
    if [ -n "$enter_line" ] && [ -n "$leave_line" ]; then
        ok "kernel/syscall_dispatch.c: do_syscall() brackets the drain with proc_kernel_service_enter()/leave()"
        if [ -n "$tick_line" ] && [ "$enter_line" -lt "$tick_line" ] && [ "$tick_line" -lt "$leave_line" ]; then
            ok "kernel/syscall_dispatch.c: the enter/leave bracket surrounds smp_uniprocessor_tick()"
        else
            bad "kernel/syscall_dispatch.c: proc_kernel_service_enter() must come before and proc_kernel_service_leave() after smp_uniprocessor_tick() in do_syscall()"
        fi
    else
        bad "kernel/syscall_dispatch.c: do_syscall() must bracket smp_uniprocessor_tick() with proc_kernel_service_enter()/leave() so kernel services run as kernel context"
    fi
fi

# ─── 3. kernel-context guard in process_find_current() ─────────────────────
if grep -qE 'void[[:space:]]+proc_kernel_service_enter\(void\);' kernel/process.h &&
   grep -qE 'void[[:space:]]+proc_kernel_service_leave\(void\);' kernel/process.h; then
    ok "kernel/process.h: declares proc_kernel_service_enter()/leave()"
else
    bad "kernel/process.h: must declare proc_kernel_service_enter(void) and proc_kernel_service_leave(void)"
fi

ENTER="$(extract_func kernel/process.c 'void proc_kernel_service_enter(void) {')"
LEAVE="$(extract_func kernel/process.c 'void proc_kernel_service_leave(void) {')"
CURRENT="$(extract_func kernel/process.c 'struct ProcessDescriptor* process_find_current(void) {')"

if printf '%s\n' "$ENTER" | grep -qE 'g_kernel_service_poll_depth(\+\+|[[:space:]]*\+=[[:space:]]*1)|(\+\+g_kernel_service_poll_depth)'; then
    ok "kernel/process.c: proc_kernel_service_enter() increments the service-poll depth"
else
    bad "kernel/process.c: proc_kernel_service_enter() must increment g_kernel_service_poll_depth"
fi

if printf '%s\n' "$LEAVE" | grep -qE 'g_kernel_service_poll_depth(--|[[:space:]]*-=[[:space:]]*1)|(--g_kernel_service_poll_depth)'; then
    ok "kernel/process.c: proc_kernel_service_leave() decrements the service-poll depth"
else
    bad "kernel/process.c: proc_kernel_service_leave() must decrement g_kernel_service_poll_depth"
fi

if printf '%s\n' "$CURRENT" | grep -qE 'if[[:space:]]*\([[:space:]]*g_kernel_service_poll_depth[[:space:]]*>[[:space:]]*0[[:space:]]*\)[[:space:]]*return[[:space:]]+(0|NULL);'; then
    ok "kernel/process.c: process_find_current() returns kernel context while g_kernel_service_poll_depth > 0"
else
    bad "kernel/process.c: process_find_current() must return 0/NULL while g_kernel_service_poll_depth > 0; otherwise pid-0 service sends can hand off from the Ring-3 syscall caller"
fi

# ─── 4. the uniprocessor tick drains console and IRQ work ──────────────────
SMP="$(extract_func kernel/smp.c 'void smp_uniprocessor_tick(void) {')"
if [ -z "$SMP" ]; then
    bad "kernel/smp.c: smp_uniprocessor_tick() body not found"
else
    for call in microkernel_service_poll console_service_deferred_tick cap_irq_drain_pending; do
        if printf '%s\n' "$SMP" | grep -qE "^[[:space:]]*${call}\\(\\);"; then
            ok "kernel/smp.c: smp_uniprocessor_tick() calls ${call}()"
        else
            case "$call" in
                console_service_deferred_tick)
                    bad "kernel/smp.c: smp_uniprocessor_tick() must call console_service_deferred_tick(); without it the console queue fills the 32-slot message pool during a single-vCPU Phase 5 boot" ;;
                *)
                    bad "kernel/smp.c: smp_uniprocessor_tick() must call ${call}()" ;;
            esac
        fi
    done
fi

CONSOLE_DEFER="$(extract_func kernel/console_service.c \
    'void console_service_deferred_tick(void) {')"
if printf '%s\n' "$CONSOLE_DEFER" | grep -qE '^[[:space:]]*console_service_tick\(\);'; then
    ok "kernel/console_service.c: console_service_deferred_tick() calls console_service_tick()"
else
    bad "kernel/console_service.c: console_service_deferred_tick() must call console_service_tick() so the deferred drain actually empties the console channel"
fi

echo
echo "single_vcpu_service_drain_check: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
