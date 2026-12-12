#!/usr/bin/env bash
# tests/app_import_pin_check.sh — guards the SEAM between the two sides of the
# app-bundle import request: the struct the kernel reads and writes (C) and the
# struct init sends (Rust).
#
# ─── Why a pin, and why this one is about a WRITE ──────────────────────────
# SYS_SLS_APP_IMPORT (330) is not a one-way request. The kernel copies the
# bundle's manifest, image and extent into the three destinations the caller
# names, and it WRITES the extent's length back into the caller's own struct:
# `req->out_extent_len`. Both sides therefore have to agree on one layout, and
# neither compiler checks it:
#
#   * C compile-asserts `sizeof(struct SLSAppImportRequest)` (kernel/cap.h) and
#     Rust's struct is #[repr(C)] of the same field list (user/proto/src/kabi.rs);
#   * BOTH can be right about their own size and still disagree on where a
#     field sits. An `out_extent_len` written at Rust's `_pad2` is not an error
#     on either side — it silently overwrites whatever Rust put there, and the
#     caller reads a length that is half of another field.
#
# So this guard reads both files, derives each struct's field table from its
# own declarations (x86-64 SysV rules for C, #[repr(C)] for Rust: 8-byte
# members at 8, 4-byte at 4), and compares them to EACH OTHER: the field
# names, their order, each field's derived offset and size, and the total.
# Source-only, so it runs where nothing can compile (no gcc, no cargo) and in
# CI's verify job on every push.
#
# ─── The invariants ────────────────────────────────────────────────────────
#   A. The files that carry the two halves exist (else exit 2: the guard could
#      not be evaluated at all).
#   B. The C side's size is still compile-time-checked against the struct: the
#      `_Static_assert(sizeof(struct SLSAppImportRequest) == 64, ...)` in
#      kernel/cap.h. Without it the C size is a hope.
#   C. The field LISTS agree: same names, same order, on both sides. A field
#      added to one side only is the drift a size check can miss (add 8 bytes
#      and remove 8 bytes and both sizes still agree).
#   D. Every field's DERIVED offset and size agrees, and so does the total. The
#      derivation is done here, per side, from the declared types — not read
#      from a shared macro, which would agree with any layout.
#   E. The pinned numbers are literals: 64 bytes total, `out_extent_len` at 52.
#      A change that both sides make together still has to come through this
#      clause, so the boot gate and the docs are not left describing an old
#      layout.
#   F. The OUT field is actually used as an OUT field: the kernel assigns it
#      (`req->out_extent_len = v.extent_len;`) and init reads it back ONLY on
#      success (`*out_extent_len = req.out_extent_len;` inside the sign test).
#   G. The dispatcher passes the same struct: syscall_dispatch.c casts the
#      syscall argument to `struct SLSAppImportRequest*`.
#
# ─── Teeth ────────────────────────────────────────────────────────────────
# tests/app_import_pin_check_smoke.sh mutates a copy of the two halves and
# requires this guard to go red, naming the clause, then requires it green on
# the untouched tree.
#
# Optional argument: the repository root to inspect (the smoke's hermetic seam;
# every real caller passes nothing and gets this script's own parent).
#
# Exit: 0 all invariants hold, 1 one failed, 2 a precondition is missing.
set -u

ROOT="${1:-$(cd "$(dirname "$0")/.." && pwd)}"
cd "$ROOT" || { echo "ABORT: cannot enter $ROOT" >&2; exit 2; }
. "$ROOT/tests/usable_python.sh" || exit 2

C_HDR="kernel/cap.h"
C_VERB="kernel/app_import.c"
C_DISPATCH="kernel/syscall_dispatch.c"
R_KABI="user/proto/src/kabi.rs"
R_STRUCT="AppImportReq"
C_STRUCT="SLSAppImportRequest"

fail=0
ok()  { echo "ok:   $*"; }
bad() { echo "FAIL: $*"; fail=1; }

TMP="$(mktemp -d)" || { echo "ABORT: cannot create a temp dir" >&2; exit 2; }
trap 'rm -rf "$TMP"' EXIT

# ── A. Preconditions ──────────────────────────────────────────────────────
for f in "$C_HDR" "$C_VERB" "$C_DISPATCH" "$R_KABI"; do
    if [ ! -f "$f" ]; then
        echo "ABORT: $f is missing — cannot evaluate the import request seam" >&2
        exit 2
    fi
done
ok "A. both halves are present ($C_HDR struct + $R_KABI::$R_STRUCT, and the paths that use them)"

# ── The derivation: one field table per side, from that side's declarations ─
# Prints one line per field, `<offset> <size> <name>`, then `size=<total>`.
# An unknown type is an error, not a guess: a guard that skipped a type would
# report agreement by omission.
cat > "$TMP/layout.py" <<'PY'
import re
import sys

SIZES = {
    "uint64_t": 8, "u64": 8,
    "uint32_t": 4, "u32": 4,
}


def c_fields(text):
    m = re.search(r"struct\s+SLSAppImportRequest\s*\{(.*?)\};", text, re.S)
    if not m:
        sys.exit("struct SLSAppImportRequest not found")
    body = re.sub(r"/\*.*?\*/", "", m.group(1), flags=re.S)
    body = re.sub(r"//[^\n]*", "", body)
    out = []
    for decl in body.split(";"):
        decl = decl.strip()
        if not decl:
            continue
        parts = decl.split()
        if len(parts) < 2:
            sys.exit("cannot read C field: %r" % decl)
        out.append((parts[-1], parts[0]))
    return out


def r_fields(text, name):
    m = re.search(r"struct\s+" + name + r"\s*\{(.*?)\n\s*\}", text, re.S)
    if not m:
        sys.exit("struct %s not found" % name)
    body = re.sub(r"//[^\n]*", "", m.group(1))
    out = []
    for line in body.splitlines():
        line = line.strip().rstrip(",")
        if not line:
            continue
        f = re.match(r"^(\w+)\s*:\s*([A-Za-z0-9_]+)$", line)
        if not f:
            sys.exit("cannot read Rust field: %r" % line)
        out.append((f.group(1), f.group(2)))
    return out


def layout(fields, where):
    off = 0
    biggest = 1
    rows = []
    for name, ty in fields:
        if ty not in SIZES:
            sys.exit("%s: %s has unknown type %r" % (where, name, ty))
        size = SIZES[ty]
        if off % size:
            off += size - (off % size)
        rows.append((off, size, name))
        off += size
        biggest = max(biggest, size)
    if off % biggest:
        off += biggest - (off % biggest)
    return rows, off


def emit(rows, total):
    for off, size, name in rows:
        print("%d %d %s" % (off, size, name))
    print("size=%d" % total)


mode = sys.argv[1]
text = open(sys.argv[2]).read()
if mode == "c":
    rows, total = layout(c_fields(text), "C")
else:
    rows, total = layout(r_fields(text, sys.argv[3]), "Rust")
emit(rows, total)
PY

python3 "$TMP/layout.py" c "$C_HDR" > "$TMP/c.layout" 2> "$TMP/c.err" \
    || { bad "A. the C struct could not be read: $(cat "$TMP/c.err")"; }
python3 "$TMP/layout.py" r "$R_KABI" "$R_STRUCT" > "$TMP/r.layout" 2> "$TMP/r.err" \
    || { bad "A. the Rust struct could not be read: $(cat "$TMP/r.err")"; }
[ "$fail" -ne 0 ] && { echo; echo "app_import_pin_check: the seam cannot be evaluated."; exit 1; }

# ── B. The C size is a compile-time assertion, not a comment ──────────────
if grep -qF "_Static_assert(sizeof(struct $C_STRUCT) == 64," "$C_HDR"; then
    ok "B. cap.h compile-asserts sizeof(struct $C_STRUCT) == 64"
else
    bad "B. the _Static_assert tying sizeof(struct $C_STRUCT) to 64 is gone — the C side's size is then a hope, and a field added to the struct moves every field after it in silence"
fi

# ── C. The field lists agree, name for name and in order ──────────────────
cut_names() { grep -v '^size=' "$1" | awk '{print $3}' | tr '\n' ' '; }
c_names="$(cut_names "$TMP/c.layout")"
r_names="$(cut_names "$TMP/r.layout")"
if [ "$c_names" = "$r_names" ]; then
    ok "C. both sides declare the same fields in the same order ($(echo $c_names | wc -w) fields)"
else
    bad "C. the field lists differ — C: $c_names | Rust: $r_names — a field on one side only is a request the other side cannot read"
fi

# ── D. Every derived offset and size agrees ───────────────────────────────
if diff -u "$TMP/c.layout" "$TMP/r.layout" > "$TMP/layout.diff"; then
    ok "D. every field's derived offset and size agrees across the two files ($(tail -1 "$TMP/c.layout"))"
else
    bad "D. the field tables differ — the two sides would write and read DIFFERENT bytes for the same field:"
    sed 's/^/      /' "$TMP/layout.diff"
fi

# ── E. The pinned numbers, as literals ────────────────────────────────────
c_size="$(grep '^size=' "$TMP/c.layout" | cut -d= -f2)"
r_size="$(grep '^size=' "$TMP/r.layout" | cut -d= -f2)"
c_out="$(grep -E ' [0-9]+ out_extent_len$' "$TMP/c.layout" | awk '{print $1}')"
r_out="$(grep -E ' [0-9]+ out_extent_len$' "$TMP/r.layout" | awk '{print $1}')"
if [ "$c_size" = "64" ] && [ "$r_size" = "64" ] && \
   [ "$c_out" = "52" ] && [ "$r_out" = "52" ]; then
    ok "E. the layout is the pinned one: 64 bytes, out_extent_len at 52 on both sides"
else
    bad "E. the layout moved: size C=$c_size Rust=$r_size, out_extent_len C=$c_out Rust=$r_out (pinned: 64 and 52) — if both sides moved together that is still a change the boot gate, the docs and the OUT write have not been re-checked for"
fi

# ── F. The OUT field is written by the kernel and read only on success ────
if grep -qF "req->out_extent_len = v.extent_len;" "$C_VERB"; then
    ok "F. the kernel's verb writes the staged extent length into the caller's struct"
else
    bad "F. the verb no longer assigns req->out_extent_len — the caller would read a zero and never learn the extent's length"
fi
if grep -qF "*out_extent_len = req.out_extent_len" "$R_KABI" && \
   grep -qF "if (ret as i64) >= 0 && !out_extent_len.is_null() {" "$R_KABI"; then
    ok "F. init reads the OUT field back after the syscall, and only when the reply is not a refusal"
else
    bad "F. init does not read the OUT field back under the success test — a refusal would then be read as a length"
fi

# ── G. The dispatcher hands the verb this struct ──────────────────────────
if grep -qF "sys_sls_app_import((struct $C_STRUCT*)arg)" "$C_DISPATCH"; then
    ok "G. the dispatcher passes the syscall argument as struct $C_STRUCT*"
else
    bad "G. the dispatcher no longer casts the argument to struct $C_STRUCT* — the verb would read some other struct's bytes as this request"
fi

if [ "$fail" -ne 0 ]; then
    echo
    echo "app_import_pin_check: the two sides of the import request are not in step."
    echo "  C:    $C_HDR / $C_VERB / $C_DISPATCH"
    echo "  Rust: $R_KABI::$R_STRUCT"
    exit 1
fi
echo
echo "app_import_pin_check: the kernel's import request and init's are the same 64 bytes, field for field."
exit 0
