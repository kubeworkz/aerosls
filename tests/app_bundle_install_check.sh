#!/usr/bin/env bash
# app_bundle_install_check.sh — A2's import path
# (docs/AeroSLS-App-Bundle-Plan-v0.1.md §4).
#
#   bash tests/app_bundle_install_check.sh      PASS / FAIL / ABORT (exit 2)
#
# What it holds:
#
#   A. the files, the two Makefile entries, and a host test that READS its
#      record from an argument (the tool's warm bundle);
#   B. the order: admit → claim a slot → claim the extent → re-key → name →
#      store, with the store last and a release on every refusal after a
#      claim (the clauses that make "a refused bundle stores nothing" true);
#   C. the names, in both the header and the source, and the ONE rule that
#      makes a claim mean something: the capture skips a claimed slot;
#   D. the behaviour: the tool's warm bundle, through the real install.
#
# The teeth behind these clauses are in tests/app_bundle_install_check_smoke.sh.
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 2

pass=0
fail=0
ok()  { echo "ok:   $*"; pass=$((pass + 1)); }
bad() { echo "FAIL: $*"; fail=$((fail + 1)); }
has() { grep -qF -- "$2" "$1" 2>/dev/null; }
line_of() { grep -nF -- "$2" "$1" 2>/dev/null | head -1 | cut -d: -f1; }

# ── A. The files ─────────────────────────────────────────────────────────
for f in kernel/app_bundle_install.h kernel/app_bundle_install.c \
         kernel/app_bundle_rekey.h kernel/app_bundle_rekey.c \
         kernel/app_bundle_admit.h kernel/app_bundle_admit.c \
         kernel/env_payload_slots.h kernel/env_payload_slots.c \
         kernel/env_payload.h kernel/env_payload.c \
         kernel/env_ckpt.h kernel/env_ckpt.c \
         tests/app_bundle_install_host_test.c tests/partition_host_stubs.h \
         tools/app_bundle.py Makefile; do
    if [ -f "$f" ]; then ok "A. $f is present"
    else bad "A. $f is missing — the install gate has nothing to read"; fi
done

for unit in kernel/app_bundle_install.c kernel/env_payload_slots.c; do
    if grep -qE "^[[:space:]]+$unit " Makefile; then
        ok "A. Makefile X86_C_SRC builds $unit"
    else
        bad "A. $unit is not in the Makefile's X86_C_SRC — it would never be linked"
    fi
done

if has tests/app_bundle_install_host_test.c "argv[1]" && \
   has tests/app_bundle_install_host_test.c "fread(&g_base"; then
    ok "A. the host test takes its record from a file argument (the tool's warm bundle), not from a record built in C"
else
    bad "A. the host test does not load its record from an argument — the input would be a C-built record"
fi

# ── B. The order, and the rollbacks ──────────────────────────────────────
SRC=kernel/app_bundle_install.c
admit=$(line_of "$SRC" "rc = app_bundle_admit(&in,")
slot=$(line_of "$SRC" "env_payload_slot_claim_free(")
attach=$(line_of "$SRC" "env_storage_attach(req->partition_id")
rekey=$(line_of "$SRC" "app_bundle_rekey(&in, &fresh, &keyed)")
name=$(line_of "$SRC" "keyed.record.console_id   = req->console_id;")
store=$(line_of "$SRC" "rc = env_ckpt_record(&keyed.record);")
if [ -n "$admit" ] && [ -n "$slot" ] && [ -n "$attach" ] && [ -n "$rekey" ] && \
   [ -n "$name" ] && [ -n "$store" ] && [ "$admit" -lt "$slot" ] && \
   [ "$slot" -lt "$attach" ] && [ "$attach" -lt "$rekey" ] && \
   [ "$rekey" -lt "$name" ] && [ "$name" -lt "$store" ]; then
    ok "B. the order is admit ($admit) → slot ($slot) → extent ($attach) → re-key ($rekey) → name ($name) → store ($store)"
else
    bad "B. the install steps are not in the promised order (admit=$admit slot=$slot extent=$attach rekey=$rekey name=$name store=$store)"
fi

# The store's existence must be asked BEFORE the attach: a release can only
# give back an extent this call attached, never one the environment already
# owned.
exist=$(line_of "$SRC" "if (env_storage_extent_of(req->partition_id, req->index,")
if [ -n "$exist" ] && [ -n "$attach" ] && [ "$exist" -lt "$attach" ]; then
    ok "B. the store's existence is asked BEFORE the attach ($exist < $attach), so a rollback can only release an extent this call made"
else
    bad "B. the install attaches before asking whether the environment already owns a store — a rollback could release somebody's extent"
fi

store_line=$store
slot_releases=$(grep -cF "env_payload_slot_release(slot);" "$SRC")
extent_releases=$(grep -cF "env_storage_release(req->region_base);" "$SRC")
if [ "$slot_releases" -ge 4 ] && [ "$extent_releases" -ge 3 ]; then
    ok "B. every refusal after a claim gives it back: $slot_releases slot releases, $extent_releases extent releases"
else
    bad "B. a refusal after a claim does not always give it back (slot releases=$slot_releases, extent releases=$extent_releases)"
fi

if [ -n "$store_line" ] && [ "$store_line" -gt "$rekey" ]; then
    ok "B. the store is the LAST step, after the re-key and the naming"
else
    bad "B. the record is stored before the re-key or the naming — a half-placed record could reach the table"
fi

# ── C. Names, and the rule that makes a claim mean something ─────────────
for code in AB_INSTALL_OK AB_INSTALL_ARGS AB_INSTALL_ADMIT AB_INSTALL_RECORD \
            AB_INSTALL_SLOT AB_INSTALL_EXTENT AB_INSTALL_STORE; do
    if has kernel/app_bundle_install.h "$code" && has "$SRC" "$code"; then
        ok "C. $code is named in both the header and the source"
    else
        bad "C. $code is not in both files — the name table and the codes would drift"
    fi
done

if has kernel/env_payload.c "env_payload_slot_claimed(s)"; then
    ok "C. the capture skips a CLAIMED payload slot — otherwise an import's slot could be overwritten before its blob exists"
else
    bad "C. the capture does not consult the slot claims — a claimed slot would be handed to the next capture"
fi

if has kernel/env_payload_slots.c "ep_slot_claimed[s] = 1u;" && \
   has kernel/env_payload_slots.h "boot-local"; then
    ok "C. the claims are boot-local, in one table with one owner (kernel/env_payload_slots.c)"
else
    bad "C. the slot-claim table is not the boot-local one kernel/env_payload_slots.c owns"
fi

# ── D. Behaviour: the tool's warm bundle, through the real install ────────
if command -v gcc >/dev/null 2>&1; then
    if ! python3 -c 'import sys' >/dev/null 2>&1; then
        echo "ABORT: gcc is present but python3 is not, so the warm bundle that" >&2
        echo "       feeds the install gate cannot be written." >&2
        exit 2
    fi
    work="$(mktemp -d /tmp/app_bundle_install.XXXXXX)" || exit 2
    trap 'rm -rf "$work"' EXIT

    ready=1
    python3 tools/app_bundle.py pin --root "$ROOT" >/dev/null 2>"$work/pin.err" \
        || { sed 's/^/      /' "$work/pin.err"
             bad "D. the tool's pin is red, so it cannot write the gate's input"
             ready=0; }
    python3 - "$work/payload.bin" <<'PY' || ready=0
import sys
with open(sys.argv[1], "wb") as handle:
    handle.write(bytes((i * 37 + 11) & 0xFF for i in range(4096)))
PY
    if [ "$ready" -eq 1 ]; then
        python3 tools/app_bundle.py write --warm-record --warm-sequence 41 \
            --payload "$work/payload.bin" --out "$work/warm.bin" \
            --name install --app-version 0.1 --arch x86_64 \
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
        mkdir "$work/out"
        python3 tools/app_bundle.py extract "$work/warm.bin" --dir "$work/out" \
            >/dev/null 2>&1 \
            || { bad "D. the warm bundle could not be split into its record"
                 ready=0; }
    fi
    if [ "$ready" -eq 1 ]; then
        bin="$(mktemp /tmp/app_bundle_install_host_test.XXXXXX)" || bin=/tmp/app_bundle_install_host_test
        if gcc -Wall -Wextra -std=c11 -I . -I kernel -I drivers \
               -o "$bin" tests/app_bundle_install_host_test.c \
               kernel/app_bundle_install.c kernel/app_bundle_rekey.c \
               kernel/app_bundle_admit.c kernel/env_payload_slots.c \
               kernel/env_ckpt.c 2>"$work/build.log"; then
            if out=$("$bin" "$work/out/record.bin"); then
                ok "D. the host test passes on the tool's warm record ($(printf '%s' "$out" | tail -1))"
            else
                printf '%s\n' "$out" | grep -E '^FAIL' | sed 's/^/      /'
                bad "D. the host test failed on the tool's warm record"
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
    echo "FAIL: A2's import path — $fail clause(s) red, $pass green"
    exit 1
fi
echo "PASS: A2's import path admits the bundle, claims a slot and an extent, re-keys, names and stores the record — and a refused bundle leaves nothing behind"
exit 0
