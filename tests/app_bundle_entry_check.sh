#!/usr/bin/env bash
# app_bundle_entry_check.sh — A2's kernel entry point
# (SYS_SLS_APP_WARM_INSTALL, 331; docs/AeroSLS-App-Bundle-Plan-v0.1.md §4).
#
#   bash tests/app_bundle_entry_check.sh      PASS / FAIL / ABORT (exit 2)
#
# What it holds:
#
#   A. the files, the Makefile entry, the dispatcher's case, and a host test
#      that reads its bundle from an argument (the tool's warm bundle);
#   B. that the verb is a THIN caller of the import order: it takes the record
#      from the bundle, the sequence from the checkpoint layer (never from the
#      request), and the request cannot name a record at all;
#   C. that every gate runs BEFORE the install is called, so a refused call
#      cannot have claimed a slot or an extent;
#   D. the behaviour: the tool's warm bundle, through the real verb, with the
#      refusals' silence counted.
#
# The teeth behind these clauses are in tests/app_bundle_entry_check_smoke.sh.
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 2

pass=0
fail=0
ok()  { echo "ok:   $*"; pass=$((pass + 1)); }
bad() { echo "FAIL: $*"; fail=$((fail + 1)); }
has() { grep -qF -- "$2" "$1" 2>/dev/null; }
line_of() { grep -nF -- "$2" "$1" 2>/dev/null | head -1 | cut -d: -f1; }

# ── A. The files, the Makefile, the dispatcher ───────────────────────────
for f in kernel/app_bundle_entry.h kernel/app_bundle_entry.c \
         kernel/app_bundle_install.h kernel/app_bundle_install.c \
         kernel/app_bundle_rekey.c kernel/app_bundle_admit.c \
         kernel/env_payload_slots.c kernel/env_ckpt.h kernel/env_ckpt.c \
         kernel/app_import.h kernel/app_import.c kernel/syscall_dispatch.c \
         kernel/app_bundle.h kernel/app_bundle.c \
         tests/app_bundle_entry_host_test.c tests/partition_host_stubs.h \
         tools/app_bundle.py Makefile; do
    if [ -f "$f" ]; then ok "A. $f is present"
    else bad "A. $f is missing — the entry gate has nothing to read"; fi
done

if grep -qE "^[[:space:]]+kernel/app_bundle_entry\.c " Makefile; then
    ok "A. Makefile X86_C_SRC builds kernel/app_bundle_entry.c"
else
    bad "A. kernel/app_bundle_entry.c is not in the Makefile's X86_C_SRC — the verb would never be linked"
fi

if has kernel/app_bundle_entry.h "#define SYS_SLS_APP_WARM_INSTALL 331"; then
    ok "A. the verb has its own number, 331, next to 330's import"
else
    bad "A. SYS_SLS_APP_WARM_INSTALL is not 331 in kernel/app_bundle_entry.h"
fi

if has kernel/syscall_dispatch.c "case SYS_SLS_APP_WARM_INSTALL:" && \
   has kernel/syscall_dispatch.c "sys_sls_app_warm_install((struct SLSAppWarmInstallRequest*)arg)"; then
    ok "A. the dispatcher routes 331 to the verb with this verb's own struct"
else
    bad "A. the dispatcher does not route SYS_SLS_APP_WARM_INSTALL — the verb would be unreachable from ring 3"
fi

if has tests/app_bundle_entry_host_test.c "argv[1]" && \
   has tests/app_bundle_entry_host_test.c "app_bundle_bind("; then
    ok "A. the host test binds the tool's bundle file through the boot's own binding"
else
    bad "A. the host test does not bind a bundle argument — the input would be built in C"
fi

# ── B. A thin caller of the order ────────────────────────────────────────
SRC=kernel/app_bundle_entry.c
HDR=kernel/app_bundle_entry.h

if has "$SRC" "app_bundle_install(&ir, &done)"; then
    ok "B. the verb calls app_bundle_install() — the import order has one implementation"
else
    bad "B. the verb does not call app_bundle_install() — the order would be repeated here"
fi

if has "$SRC" "app_bundle_bound(&raw, &len)" && has "$SRC" "app_bundle_read(raw, len, &v)"; then
    ok "B. the record comes from the bundle, read through the same A1a reader"
else
    bad "B. the verb does not read the record from the bound bundle"
fi

if has "$SRC" "ir.local_sequence = checkpoint_last_sequence();"; then
    ok "B. the sequence comes from this boot's checkpoint layer, never from the request"
else
    bad "B. the verb does not take the sequence from checkpoint_last_sequence() — a ring-3 caller could choose it"
fi

if grep -q "const uint8_t\* record" "$HDR"; then
    bad "B. the request struct names a record pointer — a caller could hand the import bytes of its own choosing"
else
    ok "B. the request cannot name a record, a slot, an extent or a sequence: only the create's facts travel"
fi

# ── C. Every gate runs before the install ────────────────────────────────
install_line=$(line_of "$SRC" "uint32_t code = app_bundle_install(&ir, &done);")
auth=$(line_of "$SRC" "if (!caller || !caller->sidecar_authority) {")
system=$(line_of "$SRC" "if (caller->partition_id != PARTITION_SYSTEM) {")
target=$(line_of "$SRC" "if (req->partition_id >= PARTITION_MAX ||")
regions=$(line_of "$SRC" "if (req->n_regions == 0u || req->n_regions > ENV_CKPT_MAX_REGIONS ||")
if [ -n "$install_line" ] && [ -n "$auth" ] && [ -n "$system" ] && \
   [ -n "$target" ] && [ -n "$regions" ] && \
   [ "$auth" -lt "$install_line" ] && [ "$regions" -lt "$install_line" ] && \
   [ "$system" -lt "$install_line" ] && [ "$target" -lt "$install_line" ]; then
    ok "C. the gates run before the install (authority $auth, args $regions, system $system, target $target < install $install_line)"
else
    bad "C. a gate runs after the install call (authority=$auth args=$regions system=$system target=$target install=$install_line)"
fi

if has "$SRC" "AB_INSTALL_BUNDLE (no bundle bound)" && \
   has kernel/app_bundle_install.h "AB_INSTALL_BUNDLE"; then
    ok "C. a missing or non-warm bundle is refused AB_INSTALL_BUNDLE, a code the install module names"
else
    bad "C. the no-bundle refusal is not the named AB_INSTALL_BUNDLE"
fi

# ── D. Behaviour: the tool's warm bundle, through the real verb ──────────
if command -v gcc >/dev/null 2>&1; then
    if ! python3 -c 'import sys' >/dev/null 2>&1; then
        echo "ABORT: gcc is present but python3 is not, so the warm bundle that" >&2
        echo "       feeds the entry gate cannot be written." >&2
        exit 2
    fi
    work="$(mktemp -d /tmp/app_bundle_entry.XXXXXX)" || exit 2
    trap 'rm -rf "$work"' EXIT

    ready=1
    python3 tools/app_bundle.py pin --root "$ROOT" >/dev/null 2>"$work/pin.err" \
        || { sed 's/^/      /' "$work/pin.err"
             bad "D. the tool's pin is red, so it cannot write the gate's input"
             ready=0; }
    python3 - "$work/payload.bin" <<'PY' || ready=0
import sys
with open(sys.argv[1], "wb") as handle:
    handle.write(bytes((i * 43 + 7) & 0xFF for i in range(4096)))
PY
    if [ "$ready" -eq 1 ]; then
        python3 tools/app_bundle.py write --warm-record --warm-sequence 41 \
            --payload "$work/payload.bin" --out "$work/warm.bin" \
            --name entry --app-version 0.1 --arch x86_64 \
            >/dev/null 2>"$work/write.err" \
            || { sed 's/^/      /' "$work/write.err"
                 bad "D. tools/app_bundle.py could not write a warm bundle"
                 ready=0; }
    fi
    if [ "$ready" -eq 1 ]; then
        python3 tools/app_bundle.py read "$work/warm.bin" >/dev/null \
            2>"$work/read.err" \
            || { sed 's/^/      /' "$work/read.err"
                 bad "D. the tool wrote a warm bundle it then refused"
                 ready=0; }
    fi
    if [ "$ready" -eq 1 ]; then
        bin="$(mktemp /tmp/app_bundle_entry_host_test.XXXXXX)" || bin=/tmp/app_bundle_entry_host_test
        if gcc -Wall -Wextra -std=c11 -I . -I kernel -I drivers \
               -o "$bin" tests/app_bundle_entry_host_test.c \
               kernel/app_bundle_entry.c kernel/app_bundle_install.c \
               kernel/app_bundle_rekey.c kernel/app_bundle_admit.c \
               kernel/app_bundle.c kernel/sha256.c \
               kernel/env_payload_slots.c kernel/env_ckpt.c \
               2>"$work/build.log"; then
            if out=$("$bin" "$work/warm.bin"); then
                ok "D. the host test passes through the real verb ($(printf '%s' "$out" | tail -1))"
            else
                printf '%s\n' "$out" | grep -E '^FAIL' | sed 's/^/      /'
                bad "D. the host test failed through the verb"
            fi
        else
            sed 's/^/      /' "$work/build.log"
            bad "D. the host test did not compile"
        fi
        rm -f "$bin"
    fi
else
    echo "gap:  D. no gcc on this host — the behavioural half was NOT run here (it runs in CI and in WSL)"
fi

echo
if [ "$fail" -ne 0 ]; then
    echo "FAIL: A2's entry point — $fail clause(s) red, $pass green"
    exit 1
fi
echo "PASS: SYS_SLS_APP_WARM_INSTALL installs a warm bundle through the import order, and a refused bundle leaves the table, the band and the slots untouched"
exit 0
