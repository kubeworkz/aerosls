#!/usr/bin/env bash
# app_bundle_admit_check.sh — A2's refusal skeleton
# (docs/AeroSLS-App-Bundle-Plan-v0.1.md §4, §5).
#
# The gate for this step. It holds four kinds of claim:
#
#   A. The files exist and the unit is actually linked into the kernel.
#   B. "Writes no byte" is STRUCTURAL: kernel/app_bundle_admit.c calls no
#      store, allocation, extent or device entry point. A predicate cannot
#      write, and this reads the source to hold that rather than trusting it.
#   C. The three refusals are named, and they are checked in the order the
#      header promises (placement, sequence, crash-path adoption).
#   D. The crash-path half is real: env_ckpt_restore_admissible() refuses a
#      bundle-marked record by name and the known-flags mask admits the mark.
#
# Then it builds and runs tests/app_bundle_admit_host_test.c, which asserts the
# behaviour (each code, its operands, and the empty table after each refusal).
set -u

ROOT="${1:-$(cd "$(dirname "$0")/.." && pwd)}"
cd "$ROOT"

fail=0
ok()   { echo "ok:   $*"; }
bad()  { echo "FAIL: $*"; fail=1; }
has()  { grep -qF -- "$2" "$1" 2>/dev/null; }
line_of() { grep -nF -- "$2" "$1" 2>/dev/null | head -1 | cut -d: -f1; }

# ── A. Preconditions ──────────────────────────────────────────────────────
for f in kernel/app_bundle_admit.h kernel/app_bundle_admit.c \
         kernel/env_ckpt.h kernel/env_ckpt.c kernel/env_payload.h \
         tests/app_bundle_admit_host_test.c tests/partition_host_stubs.h Makefile; do
    if [ ! -f "$f" ]; then
        echo "ABORT: $f is missing — cannot evaluate A2's refusal skeleton" >&2
        exit 2
    fi
done
ok "A. every file the admission gate lives in is present"

if grep -qE "^[[:space:]]+kernel/app_bundle_admit\.c " Makefile; then
    ok "A. Makefile X86_C_SRC builds kernel/app_bundle_admit.c"
else
    bad "A. kernel/app_bundle_admit.c is not in the Makefile's X86_C_SRC — the gate would never be linked into the kernel"
fi

# ── B. Purity: no write path in the gate's body ───────────────────────────
# The symbols below are the ways a module in this tree can write something:
# store a record, capture/restore a payload, take a frame, write a directory
# entry, or touch a device. A refusal that calls one of them is not a refusal.
banned=""
for sym in env_ckpt_record env_ckpt_adopt env_payload_capture env_payload_restore \
           env_payload_write env_payload_attach alloc_region_in alloc_physical_ram_frame \
           k_dev_write nvme_write persist_write memcpy memset; do
    if grep -qE "(^|[^_a-zA-Z0-9])$sym[[:space:]]*\(" kernel/app_bundle_admit.c; then
        banned="$banned $sym"
    fi
done
if [ -n "$banned" ]; then
    bad "B. kernel/app_bundle_admit.c calls a write path:$banned — a refusal that writes is not a refusal"
else
    ok "B. the gate calls no store, payload, allocator or device write entry point (it is a predicate over const inputs)"
fi

# ── C. The three refusals, named and in order ─────────────────────────────
for pair in "EP_REFUSE_PLACEMENT:placement" "EP_REFUSE_SEQ:sequence" \
            "ENV_CKPT_REFUSE_BUNDLE:crash-path adoption"; do
    code="${pair%%:*}"
    what="${pair#*:}"
    if ! has kernel/app_bundle_admit.c "$code"; then
        bad "C. the gate never names $code — the $what refusal would be an unnamed failure"
    elif ! has kernel/app_bundle_admit.h "$code"; then
        bad "C. $code is not in the header's contract — the gate's callers cannot read the reason it gives"
    else
        ok "C. the $what refusal is named $code in both the header and the gate"
    fi
done

place_line=$(line_of kernel/app_bundle_admit.c "if (rec->regions[i].base != in->landed_base[i])")
seq_line=$(line_of kernel/app_bundle_admit.c "if (rec->sequence == in->local_sequence)")
mark_line=$(line_of kernel/app_bundle_admit.c "if (!(rec->flags & ENV_CKPT_FLAG_FROM_BUNDLE))")
if [ -z "${place_line:-}" ] || [ -z "${seq_line:-}" ] || [ -z "${mark_line:-}" ]; then
    bad "C. could not locate the three checks — the guard's own anchors have moved"
elif [ "$place_line" -lt "$seq_line" ] && [ "$seq_line" -lt "$mark_line" ]; then
    ok "C. the checks run placement ($place_line) → sequence ($seq_line) → adoption ($mark_line), the order the header promises"
else
    bad "C. the checks are not in the promised order (placement $place_line, sequence $seq_line, adoption $mark_line) — a record with all three faults must name the placement"
fi

# ── D. The crash-path half, from the record layer's own side ──────────────
has kernel/env_ckpt.h "ENV_CKPT_FLAG_FROM_BUNDLE" \
    || bad "D. ENV_CKPT_FLAG_FROM_BUNDLE is not defined in kernel/env_ckpt.h"
has kernel/env_ckpt.h "ENV_CKPT_REFUSE_BUNDLE" \
    || bad "D. ENV_CKPT_REFUSE_BUNDLE is not defined in kernel/env_ckpt.h"
# The refusal must be CONDITIONED on the flag and returned on that path: the
# two lines are one decision, so they are read as one. (A tooth proved this:
# grepping for the flag and the return separately stayed green with the flag
# check replaced by `if (0)`, which is exactly the drift this clause is for.)
if grep -A1 -F "if (rec->flags & ENV_CKPT_FLAG_FROM_BUNDLE)" kernel/env_ckpt.c \
     | grep -qF "return ENV_CKPT_REFUSE_BUNDLE;"; then
    ok "D. env_ckpt_restore_admissible() refuses a bundle-marked record by name (the crash path never replays an installed app)"
else
    bad "D. kernel/env_ckpt.c does not refuse a bundle-marked record ON THE FLAG — an imported record would be adoptable by crash recovery"
fi
admissible_line=$(line_of kernel/env_ckpt.c "int env_ckpt_restore_admissible(const struct EnvCkptRecord* rec)")
bundle_line=$(line_of kernel/env_ckpt.c "return ENV_CKPT_REFUSE_BUNDLE;")
if [ -n "${admissible_line:-}" ] && [ -n "${bundle_line:-}" ] && [ "$bundle_line" -gt "$admissible_line" ]; then
    ok "D. the bundle refusal lives inside the replay gate, not beside it"
else
    bad "D. the bundle refusal is outside env_ckpt_restore_admissible() — the replay path could skip it"
fi
# The MASK itself must name every flag the header defines. Reading the
# expression (not the whole file) is the point: a tooth removed the bit from
# the mask while the name still appeared 15 lines below it, and a
# whole-file grep stayed green through that.
mask=$(awk '/rec->flags & ~\(/{grab=1} grab{print} grab&&/\)/{exit}' kernel/env_ckpt.c)
unmasked=""
for fl in $(grep -oE '^#define ENV_CKPT_FLAG_[A-Z_]+' kernel/env_ckpt.h | awk '{print $2}'); do
    case "$mask" in
        *"$fl"*) ;;
        *) unmasked="$unmasked $fl" ;;
    esac
done
if [ -z "$mask" ] || [ -n "$unmasked" ]; then
    bad "D. env_ckpt_valid()'s known-flags mask does not name:$unmasked — a record carrying that bit is refused as foreign, which is the opposite of what the flag is for"
else
    ok "D. the known-flags mask in env_ckpt_valid() names every defined flag bit, the bundle mark included"
fi

# ── E. Behaviour: the real module, driven by its own host test ────────────
if command -v gcc >/dev/null 2>&1; then
    bin="$(mktemp /tmp/app_bundle_admit_host_test.XXXXXX)" || bin=/tmp/app_bundle_admit_host_test
    if gcc -Wall -Wextra -std=c11 -I . -I kernel -I drivers \
           -o "$bin" tests/app_bundle_admit_host_test.c \
           kernel/app_bundle_admit.c kernel/env_ckpt.c 2>/tmp/app_bundle_admit_build.log; then
        if out=$("$bin"); then
            ok "E. the host test passes ($(printf '%s' "$out" | tail -1))"
        else
            printf '%s\n' "$out" | grep -E '^FAIL' | sed 's/^/      /'
            bad "E. the host test failed"
        fi
    else
        sed 's/^/      /' /tmp/app_bundle_admit_build.log
        bad "E. the host test did not compile"
    fi
    rm -f "$bin"
else
    echo "gap:  E. no gcc on this host — the behavioural half was NOT run here (it runs in CI and in WSL)"
fi

if [ "$fail" -ne 0 ]; then
    echo "FAIL: A2's refusal skeleton reds"
    exit 1
fi
echo "PASS: A2's admission gate refuses placement, sequence and crash adoption by name, and writes nothing"
exit 0
