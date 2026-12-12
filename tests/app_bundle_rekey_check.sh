#!/usr/bin/env bash
# app_bundle_rekey_check.sh — A2's re-key gate
# (docs/AeroSLS-App-Bundle-Plan-v0.1.md §4).
#
#   bash tests/app_bundle_rekey_check.sh      PASS / FAIL / ABORT (exit 2)
#
# What it holds, in order:
#
#   A. the files the re-key lives in, the Makefile entry, and a host test that
#      READS its record from an argument (the tool's warm bundle) instead of
#      building one in C;
#   B. the structure: the re-key calls the admission gate itself, writes no
#      record, allocates nothing and touches no device, stamps the bundle mark
#      and this boot's sequence, and asks the record layer's validator last;
#   C. the refusal names, present in BOTH the header and the source, and the
#      order the source checks them in (slot, extent, channels, build,
#      validator) — the order an operator relies on when a record has more
#      than one fault;
#   D. the behaviour: tools/app_bundle.py writes a warm bundle, its record is
#      extracted, and tests/app_bundle_rekey_host_test.c runs the REAL re-key
#      on it through the REAL gate, asserting each re-keyed fact, each
#      identity fact that must NOT move, and every named refusal.
#
# The teeth behind these clauses are in tests/app_bundle_rekey_check_smoke.sh.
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
for f in kernel/app_bundle_rekey.h kernel/app_bundle_rekey.c \
         kernel/app_bundle_admit.h kernel/app_bundle_admit.c \
         kernel/env_ckpt.h kernel/env_ckpt.c kernel/env_payload.h \
         tests/app_bundle_rekey_host_test.c tests/partition_host_stubs.h \
         tools/app_bundle.py Makefile; do
    if [ -f "$f" ]; then ok "A. $f is present"
    else bad "A. $f is missing — the re-key gate has nothing to read"; fi
done

if grep -qE "^[[:space:]]+kernel/app_bundle_rekey\.c " Makefile; then
    ok "A. Makefile X86_C_SRC builds kernel/app_bundle_rekey.c"
else
    bad "A. kernel/app_bundle_rekey.c is not in the Makefile's X86_C_SRC — the re-key would never be linked into the kernel"
fi

if has tests/app_bundle_rekey_host_test.c "argv[1]" && \
   has tests/app_bundle_rekey_host_test.c "fread(&g_base"; then
    ok "A. the host test takes its record from a file argument (the tool's warm bundle), not from a record built in C"
else
    bad "A. tests/app_bundle_rekey_host_test.c does not load its record from an argument — the input would be a C-built record"
fi

# ── B. The structure ─────────────────────────────────────────────────────
SRC=kernel/app_bundle_rekey.c
if has "$SRC" "app_bundle_admit(in,"; then
    ok "B. the re-key calls the admission gate itself, so no caller can re-key a record the gate refused"
else
    bad "B. the re-key does not call app_bundle_admit() — a caller could skip the gate"
fi

for name in env_ckpt_record env_ckpt_adopt env_ckpt_drop env_payload_capture \
            persist_ env_payload_restore cap_ frame_alloc nvme_; do
    if has "$SRC" "$name"; then
        bad "B. the re-key names $name — it is a stamp over its inputs, not a store, an allocator or a device path"
    fi
done
if ! grep -qF "env_ckpt_record" "$SRC"; then
    ok "B. the re-key stores no record, allocates nothing and calls no device entry point"
fi

if has "$SRC" "fresh_rec.flags |= ENV_CKPT_FLAG_FROM_BUNDLE;"; then
    ok "B. the re-key stamps the bundle mark on the record it produces"
else
    bad "B. the re-key does not stamp ENV_CKPT_FLAG_FROM_BUNDLE — a stored copy could be unmarked"
fi

if has "$SRC" "fresh_rec.sequence = in->local_sequence;"; then
    ok "B. the re-key takes its sequence from this boot, never from the bundle"
else
    bad "B. the re-key does not renumber the sequence from in->local_sequence"
fi

if has "$SRC" "env_ckpt_valid(&fresh_rec)" && \
   [ "$(line_of "$SRC" "env_ckpt_valid(&fresh_rec)")" -gt \
     "$(line_of "$SRC" "fresh_rec.state_bytes")" ]; then
    ok "B. the record layer's validator runs LAST, on the record this module built"
else
    bad "B. the validator does not run on the built record (or runs before the stamps) — a bad stamp could pass"
fi

if ! has "$SRC" "out->record = fresh_rec;" || \
   [ "$(line_of "$SRC" "out->record = fresh_rec;")" -gt \
     "$(line_of "$SRC" "env_ckpt_valid(&fresh_rec)")" ]; then
    ok "B. the caller's output is written only after the record layer accepts the built record"
else
    bad "B. out->record is written before the validator answers — a refused build would escape"
fi

# ── C. Names, and the order of the checks ────────────────────────────────
for code in AB_REKEY_OK AB_REKEY_GATE AB_REKEY_OUT AB_REKEY_SLOT \
            AB_REKEY_EXTENT AB_REKEY_CHANS; do
    if has kernel/app_bundle_rekey.h "$code" && has "$SRC" "$code"; then
        ok "C. $code is named in both the header and the source"
    else
        bad "C. $code is not in both files — the name table and the codes would drift"
    fi
done

slot=$(line_of "$SRC" "AB_REKEY_SLOT,")
extent=$(line_of "$SRC" "AB_REKEY_EXTENT,")
chans=$(line_of "$SRC" "AB_REKEY_CHANS,")
build=$(line_of "$SRC" "struct EnvCkptRecord fresh_rec = *rec;")
if [ -n "$slot" ] && [ -n "$extent" ] && [ -n "$chans" ] && [ -n "$build" ] && \
   [ "$slot" -lt "$extent" ] && [ "$extent" -lt "$chans" ] && [ "$chans" -lt "$build" ]; then
    ok "C. the rules run slot ($slot) → extent ($extent) → channels ($chans) → build ($build), the order the header promises"
else
    bad "C. could not locate the four checks in the promised order (slot=$slot extent=$extent chans=$chans build=$build)"
fi

# ── D. Behaviour: the tool's warm bundle, through the real gate ───────────
if command -v gcc >/dev/null 2>&1; then
    if ! python3 -c 'import sys' >/dev/null 2>&1; then
        echo "ABORT: gcc is present but python3 is not, so the warm bundle that" >&2
        echo "       feeds the re-key gate cannot be written." >&2
        exit 2
    fi
    work="$(mktemp -d /tmp/app_bundle_rekey.XXXXXX)" || exit 2
    trap 'rm -rf "$work"' EXIT

    ready=1
    python3 tools/app_bundle.py pin --root "$ROOT" >/dev/null 2>"$work/pin.err" \
        || { sed 's/^/      /' "$work/pin.err"
             bad "D. the tool's pin is red, so it cannot write the gate's input"
             ready=0; }
    python3 - "$work/payload.bin" <<'PY' || ready=0
import sys
with open(sys.argv[1], "wb") as handle:
    handle.write(bytes((i * 29 + 5) & 0xFF for i in range(4096)))
PY
    if [ "$ready" -eq 1 ]; then
        python3 tools/app_bundle.py write --warm-record --warm-sequence 41 \
            --payload "$work/payload.bin" --out "$work/warm.bin" \
            --name rekey --app-version 0.1 --arch x86_64 \
            >/dev/null 2>"$work/write.err" \
            || { sed 's/^/      /' "$work/write.err"
                 bad "D. tools/app_bundle.py could not write a warm bundle"
                 ready=0; }
    fi
    if [ "$ready" -eq 1 ]; then
        python3 tools/app_bundle.py read "$work/warm.bin" >/dev/null \
            2>"$work/read.err" \
            || { sed 's/^/      /' "$work/read.err"
                 bad "D. the tool wrote a warm bundle it then refused — the re-key has no honest input"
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
        bin="$(mktemp /tmp/app_bundle_rekey_host_test.XXXXXX)" || bin=/tmp/app_bundle_rekey_host_test
        if gcc -Wall -Wextra -std=c11 -I . -I kernel -I drivers \
               -o "$bin" tests/app_bundle_rekey_host_test.c \
               kernel/app_bundle_rekey.c kernel/app_bundle_admit.c \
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
    echo "FAIL: A2's re-key — $fail clause(s) red, $pass green"
    exit 1
fi
echo "PASS: A2's re-key stamps a fresh slot, extent, channels and sequence on a bundle the gate admitted, and writes nothing"
exit 0
