#!/usr/bin/env bash
# tests/app_bundle_smoke.sh — the TEETH for tests/app_bundle_check.sh.
#
# ─── What a teeth check is for ─────────────────────────────────────────────
# A guard that has never been seen to fail is a guard nobody can trust. The
# bundle guard's subject is a binary format no compiler checks: a Python offset
# table against kernel/env_ckpt.h, and a canonical form that must ignore
# placement while still covering content. Every tooth below breaks ONE way
# those can drift, in a throwaway copy of the two files, and requires the guard
# to (a) exit 1 and (b) name THAT clause.
#
#   * pin teeth — a bumped record version, and a widened chans array, which
#     moves the record's size and the zeroed run without touching any magic
#     number a reader would look at; a declaration the field regex cannot
#     parse, which a skipping parser would count as zero bytes and call green;
#   * canonical-form tooth — dropping state_lba from the zeroed runs leaves two
#     bundles that differ only in placement digesting differently;
#   * refusal tooth — a reader that stops checking a part digest turns a
#     content edit into a whole-bundle mismatch, which is a refusal but not the
#     NAMED one an import needs to report;
#   * dependency tooth — a third-party import breaks the stdlib-only gate a
#     fresh build host depends on.
#
# The last tooth is the vacuity control: the guard must be GREEN on the
# unmutated copy. Without it, a guard that always failed would pass every other
# tooth in this file.
#
# The hermetic seam is the guard's own optional root argument: it inspects a
# repository root, defaulting to its own parent. This smoke builds a minimal
# root containing exactly the files the guard reads and runs the real guard
# against it — no network, no build, no boot.
#
# Exit: 0 every tooth bit, 1 a tooth did not, 2 a mutation did not apply.
set -u
cd "$(dirname "$0")/.." || exit 2
. "$(dirname "$0")/usable_python.sh" || exit 2
ROOT="$(pwd)"
GUARD="$ROOT/tests/app_bundle_check.sh"

[ -f "$GUARD" ] || { echo "ABORT: $GUARD not found — run from the repo root." >&2; exit 2; }

TMP="$(mktemp -d)" || { echo "ABORT: cannot create a temp dir" >&2; exit 2; }
trap 'rm -rf "$TMP"' EXIT

# A minimal repository root with exactly what the guard reads.
build_root() {   # build_root <dir>
    mkdir -p "$1/tools" "$1/kernel" "$1/tests" || return 2
    cp "$ROOT/tools/app_bundle.py" "$1/tools/app_bundle.py" || return 2
    cp "$ROOT/kernel/env_ckpt.h" "$1/kernel/env_ckpt.h" || return 2
    cp "$ROOT/tests/app_bundle_warm_host_test.py" \
       "$1/tests/app_bundle_warm_host_test.py" || return 2
    cp "$ROOT/tests/usable_python.sh" "$1/tests/usable_python.sh" || return 2
}

# mutate <file> <python-expression finding old> <old> <new>
# Applies one textual mutation, or aborts: a tooth whose mutation did not apply
# has proved nothing, which must not look like a pass.
mutate() {
    python3 - "$1" "$2" "$3" <<'PY'
import sys

path, old, new = sys.argv[1], sys.argv[2], sys.argv[3]
with open(path, "r", encoding="utf-8") as handle:
    text = handle.read()
if old not in text:
    sys.stderr.write("mutation marker not found in %s: %r\n" % (path, old))
    sys.exit(2)
text = text.replace(old, new, 1)
with open(path, "w", encoding="utf-8") as handle:
    handle.write(text)
PY
}

# expect_red <root> <label> <required-text>
expect_red() {
    out="$(bash "$GUARD" "$1" 2>&1)"
    rc=$?
    [ "$rc" -eq 1 ] || {
        echo "ABORT: tooth '$2' did not redden the guard (exit $rc):" >&2
        printf '%s\n' "$out" | sed 's/^/      /' >&2
        return 2
    }
    case "$out" in
        *"$3"*) ;;
        *)
            echo "ABORT: tooth '$2' reddened the guard without naming '$3':" >&2
            printf '%s\n' "$out" | sed 's/^/      /' >&2
            return 2
            ;;
    esac
    return 0
}

pass=0
fail=0

tooth() {   # tooth <label> <expected-text> <mutation function>
    if "$3"; then
        if expect_red "$TMP/root" "$1" "$2"; then
            echo "PASS  $1"
            pass=$((pass + 1))
        else
            fail=$((fail + 1))
        fi
    else
        echo "FAIL  $1 (mutation did not apply)" >&2
        fail=$((fail + 1))
    fi
}

# ── Tooth 1: the record version moves in the header ────────────────────────
t1() {
    build_root "$TMP/root" || return 2
    mutate "$TMP/root/kernel/env_ckpt.h" \
        '#define ENV_CKPT_REC_VERSION  2u' \
        '#define ENV_CKPT_REC_VERSION  3u'
}

# ── Tooth 2: the chans array widens, moving offsets and the record size ────
t2() {
    build_root "$TMP/root" || return 2
    mutate "$TMP/root/kernel/env_ckpt.h" \
        '#define ENV_CKPT_MAX_CHANS    4u' \
        '#define ENV_CKPT_MAX_CHANS    5u'
}

# ── Tooth 3: state_lba stops being zeroed in the canonical form ────────────
# The table itself is pinned, so a change there is caught by the pin clause
# first; the tooth this file wants must be invisible to the pin, which is only
# the zeroing step reading the table shorter than the table is.
t3() {
    build_root "$TMP/root" || return 2
    mutate "$TMP/root/tools/app_bundle.py" \
        'return _zero_runs(record, PLACEMENT_RUNS)' \
        'return _zero_runs(record, PLACEMENT_RUNS[:5])'
}

# ── Tooth 4: the record's own digest is no longer checked ──────────────────
t4() {
    build_root "$TMP/root" || return 2
    mutate "$TMP/root/tools/app_bundle.py" \
        'if _sha(rec_canon) != h["record_digest"]:' \
        'if False:'
}

# ── Tooth 5: a third-party import breaks the stdlib-only gate ──────────────
t5() {
    build_root "$TMP/root" || return 2
    mutate "$TMP/root/tools/app_bundle.py" \
        'import argparse' \
        'import argparse
import requests'
}

# ── Tooth 6: a declaration the field regex cannot parse is not skipped ────
# A bitfield is valid C, invisible to _FIELD_RE, and zero bytes to a parser
# that just moves on -- so the pinned size and offsets would all still match.
# The pin must refuse it by name instead.
t6() {
    build_root "$TMP/root" || return 2
    mutate "$TMP/root/kernel/env_ckpt.h" \
        '    uint32_t n_tasks;
    uint32_t n_regions;' \
        '    uint32_t extra : 8;
    uint32_t n_tasks;
    uint32_t n_regions;'
}

# ── Tooth 7: two same-size record fields swap, and a warm stamp moves ──────
# The record's SIZE and every placement run stay put, so only the offsets the
# warm writer stamps (REC_OFF_N_REGIONS, REC_OFF_N_CHANS) disagree. Without
# that check the writer would stamp a warm record whose counts and regions are
# in the wrong bytes and the round trip would still "work".
t7() {
    build_root "$TMP/root" || return 2
    mutate "$TMP/root/kernel/env_ckpt.h" \
        '    uint32_t n_regions;
    uint32_t n_chans;' \
        '    uint32_t n_chans;
    uint32_t n_regions;'
}

# ── Tooth 8 (vacuity control): the unmutated copy is GREEN ─────────────────
build_root "$TMP/root" || { echo "ABORT: cannot build the control root" >&2; exit 2; }
if out="$(bash "$GUARD" "$TMP/root" 2>&1)"; then
    echo "PASS  vacuity: unmutated tree is green"
    pass=$((pass + 1))
else
    echo "FAIL  vacuity: the guard rejects the untouched tree:" >&2
    printf '%s\n' "$out" | sed 's/^/      /' >&2
    fail=$((fail + 1))
fi

tooth "record version pins against EnvCkptRecord" "AB_REFUSE_PIN" t1
# The pin must name the struct it could not finish, not just exit 1.
tooth "unparsed declaration refuses by name"      "struct EnvCkptRecord: unrecognised declaration" t6
tooth "widened chans moves the pinned layout"     "AB_REFUSE_PIN" t2
tooth "state_lba stays out of the canonical form" "canonical form is recording placement" t3
tooth "part digest refusal stays named"           "AB_REFUSE_RECORD_DIGEST" t4
tooth "stdlib-only gate"                          "not stdlib allowlisted" t5
tooth "warm record stamps pin against the struct"  "this tool stamps" t7

echo
if [ "$fail" -gt 0 ]; then
    echo "app_bundle_smoke: $pass teeth bit, $fail did not"
    exit 1
fi
echo "app_bundle_smoke: all $pass teeth bit"
