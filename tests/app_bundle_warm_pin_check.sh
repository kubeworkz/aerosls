#!/usr/bin/env bash
# tests/app_bundle_warm_pin_check.sh — guards the SEAM between the two sides of
# A2's warm-install request: the struct the kernel reads and writes (C,
# kernel/app_bundle_entry.h) and the struct init sends (Rust,
# user/proto/src/kabi.rs).
#
#   bash tests/app_bundle_warm_pin_check.sh      PASS / FAIL / ABORT (exit 2)
#
# ─── Why a pin ────────────────────────────────────────────────────────────
# SYS_SLS_APP_WARM_INSTALL (331) is not a one-way request. The kernel reads the
# create's facts out of the caller's struct and WRITES the claimed slot and the
# stored sequence back into it (`out_slot`, `out_sequence`). Both sides have to
# agree on one layout, and neither compiler checks it: C compile-asserts its
# size, Rust is #[repr(C)] of the same field list, and BOTH can be right about
# their own size while disagreeing on where a field sits. An `out_slot` written
# at Rust's `region_frames` is not an error on either side — the caller reads a
# slot that is half of another field.
#
# ─── The invariants ───────────────────────────────────────────────────────
#   A. Both halves, the dispatcher and init's caller exist.
#   B. The C size is a compile-time assertion in the header (112 bytes).
#   C. The field LISTS agree: same names, same order.
#   D. Every field's DERIVED offset and size agrees, and so does the total.
#      The derivation is done per side, from the declarations — including the
#      array extents, resolved from kernel/env_ckpt.h's own macros.
#   E. The pinned numbers are literals: 112 bytes, out_slot at 96,
#      out_sequence at 104.
#   F. The OUT fields are used as OUT fields: the kernel assigns both, and
#      Rust reads them only after the sign test.
#   G. The dispatcher passes the syscall argument as this struct.
#   H. init's caller is a CREATE's result, not a constant: app_warm.rs fills
#      the request from the `Environment`, and the manager calls it after
#      `create_environment_warm()` — the create that does NOT attach a store,
#      because the install claims it.
#
# Exit: 0 all invariants hold, 1 one failed, 2 a precondition is missing.
set -u

ROOT="${1:-$(cd "$(dirname "$0")/.." && pwd)}"
cd "$ROOT" || { echo "ABORT: cannot enter $ROOT" >&2; exit 2; }

C_HDR="kernel/app_bundle_entry.h"
C_VERB="kernel/app_bundle_entry.c"
C_DISPATCH="kernel/syscall_dispatch.c"
C_MACROS="kernel/env_ckpt.h"
R_KABI="user/proto/src/kabi.rs"
R_STRUCT="AppWarmInstallReq"
R_CALLER="user/init/src/app_warm.rs"
R_MANAGER="user/init/src/env_manager.rs"
C_STRUCT="SLSAppWarmInstallRequest"

fail=0
ok()  { echo "ok:   $*"; }
bad() { echo "FAIL: $*"; fail=1; }

TMP="$(mktemp -d)" || { echo "ABORT: cannot create a temp dir" >&2; exit 2; }
trap 'rm -rf "$TMP"' EXIT

# ── A. Preconditions ──────────────────────────────────────────────────────
for f in "$C_HDR" "$C_VERB" "$C_DISPATCH" "$C_MACROS" "$R_KABI" "$R_CALLER" "$R_MANAGER"; do
    if [ ! -f "$f" ]; then
        echo "ABORT: $f is missing — cannot evaluate the warm-install seam" >&2
        exit 2
    fi
done
ok "A. both halves are present ($C_HDR struct + $R_KABI::$R_STRUCT) with the dispatcher and init's caller"

# ── The derivation: one field table per side, from that side's declarations ─
# Prints one line per field, `<offset> <size> <name>`, then `size=<total>`.
# An unknown type or unresolved array extent is an error, not a guess.
cat > "$TMP/layout.py" <<'PY'
import re
import sys

SIZES = {"uint64_t": 8, "u64": 8, "uint32_t": 4, "u32": 4}


def macros(text):
    out = {}
    for m in re.finditer(r"#define\s+([A-Za-z_]\w*)\s+(\d+)u?", text):
        out[m.group(1)] = int(m.group(2))
    return out


def c_fields(text, mac):
    m = re.search(r"struct\s+" + sys.argv[3] + r"\s*\{(.*?)\};", text, re.S)
    if not m:
        sys.exit("struct %s not found" % sys.argv[3])
    body = re.sub(r"/\*.*?\*/", "", m.group(1), flags=re.S)
    body = re.sub(r"//[^\n]*", "", body)
    out = []
    for decl in body.split(";"):
        decl = decl.strip()
        if not decl:
            continue
        f = re.match(r"^(?:\w+\s+)*?(\w+)\s+(\w+)(?:\[([A-Za-z0-9_]+)\])?$", decl)
        if not f:
            sys.exit("cannot read C field: %r" % decl)
        ty, name, count = f.group(1), f.group(2), f.group(3)
        n = 1
        if count is not None:
            if count.isdigit():
                n = int(count)
            elif count in mac:
                n = mac[count]
            else:
                sys.exit("%s: array extent %r is not a known macro" % (name, count))
        out.append((name, ty, n))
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
        f = re.match(r"^pub\s+(\w+)\s*:\s*(.+)$", line)
        if not f:
            sys.exit("cannot read Rust field: %r" % line)
        name, ty = f.group(1), f.group(2).strip()
        n = 1
        a = re.match(r"^\[(\w+);\s*(\d+)\]$", ty)
        if a:
            ty, n = a.group(1), int(a.group(2))
        out.append((name, ty, n))
    return out


def layout(fields, where):
    off = 0
    biggest = 1
    rows = []
    for name, ty, n in fields:
        if ty not in SIZES:
            sys.exit("%s: %s has unknown type %r" % (where, name, ty))
        size = SIZES[ty] * n
        align = SIZES[ty]
        if off % align:
            off += align - (off % align)
        rows.append((off, size, name))
        off += size
        biggest = max(biggest, align)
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
    rows, total = layout(c_fields(text, macros(open(sys.argv[4]).read())), "C")
else:
    rows, total = layout(r_fields(text, sys.argv[3]), "Rust")
emit(rows, total)
PY

python3 "$TMP/layout.py" c "$C_HDR" "$C_STRUCT" "$C_MACROS" > "$TMP/c.layout" 2> "$TMP/c.err" \
    || bad "A. the C struct could not be read: $(cat "$TMP/c.err")"
python3 "$TMP/layout.py" r "$R_KABI" "$R_STRUCT" > "$TMP/r.layout" 2> "$TMP/r.err" \
    || bad "A. the Rust struct could not be read: $(cat "$TMP/r.err")"
[ "$fail" -ne 0 ] && { echo; echo "app_bundle_warm_pin_check: the seam cannot be evaluated."; exit 1; }

# ── B. The C size is a compile-time assertion, not a comment ──────────────
if grep -qF "_Static_assert(sizeof(struct $C_STRUCT) == 112," "$C_HDR"; then
    ok "B. $C_HDR compile-asserts sizeof(struct $C_STRUCT) == 112"
else
    bad "B. the _Static_assert tying sizeof(struct $C_STRUCT) to 112 is gone — a field added here would move every field after it in silence"
fi

# ── C. The field lists agree, name for name and in order ──────────────────
cut_names() { grep -v '^size=' "$1" | awk '{print $3}' | tr '\n' ' '; }
c_names="$(cut_names "$TMP/c.layout")"
r_names="$(cut_names "$TMP/r.layout")"
if [ "$c_names" = "$r_names" ]; then
    ok "C. both sides declare the same fields in the same order ($(echo $c_names | wc -w) fields)"
else
    bad "C. the field lists differ — C: $c_names | Rust: $r_names"
fi

# ── D. Every derived offset and size agrees ───────────────────────────────
if diff -u "$TMP/c.layout" "$TMP/r.layout" > "$TMP/layout.diff"; then
    ok "D. every field's derived offset and size agrees across the two files ($(tail -1 "$TMP/c.layout"))"
else
    bad "D. the field tables differ — the two sides would write and read DIFFERENT bytes for the same field:"
    sed 's/^/      /' "$TMP/layout.diff"
fi

# ── E. The pinned numbers, as literals ────────────────────────────────────
size="$(grep '^size=' "$TMP/c.layout" | cut -d= -f2)"
r_size="$(grep '^size=' "$TMP/r.layout" | cut -d= -f2)"
slot="$(grep -E ' [0-9]+ out_slot$' "$TMP/c.layout" | awk '{print $1}')"
seq="$(grep -E ' [0-9]+ out_sequence$' "$TMP/c.layout" | awk '{print $1}')"
r_slot="$(grep -E ' [0-9]+ out_slot$' "$TMP/r.layout" | awk '{print $1}')"
r_seq="$(grep -E ' [0-9]+ out_sequence$' "$TMP/r.layout" | awk '{print $1}')"
if [ "$size" = "112" ] && [ "$r_size" = "112" ] && \
   [ "$slot" = "96" ] && [ "$r_slot" = "96" ] && \
   [ "$seq" = "104" ] && [ "$r_seq" = "104" ]; then
    ok "E. the layout is the pinned one: 112 bytes, out_slot at 96, out_sequence at 104 on both sides"
else
    bad "E. the layout moved: size C=$size Rust=$r_size, out_slot C=$slot Rust=$r_slot, out_sequence C=$seq Rust=$r_seq (pinned: 112 / 96 / 104)"
fi

# ── F. The OUT fields are written by the kernel, read only on success ─────
if grep -qF "req->out_slot" "$C_VERB" && grep -qF "req->out_sequence" "$C_VERB"; then
    ok "F. the kernel's verb writes the claimed slot and the stored sequence into the caller's struct"
else
    bad "F. the verb no longer assigns req->out_slot / req->out_sequence — the caller would never learn what the import claimed"
fi
if grep -qF "if signed < 0 {" "$R_KABI" && \
   grep -qF "Ok((req.out_slot, req.out_sequence))" "$R_KABI"; then
    ok "F. init's twin reads the OUT fields back after the sign test, so a refusal is never read as a slot"
else
    bad "F. init's twin does not read the OUT fields under the success test — a refusal would then be read as a slot and a sequence"
fi

# ── G. The dispatcher hands the verb this struct ──────────────────────────
if grep -qF "sys_sls_app_warm_install((struct $C_STRUCT*)arg)" "$C_DISPATCH"; then
    ok "G. the dispatcher passes the syscall argument as struct $C_STRUCT*"
else
    bad "G. the dispatcher no longer casts the argument to struct $C_STRUCT*"
fi

# ── H. init's caller is a CREATE's result ─────────────────────────────────
h=0
grep -qF "pub fn create_environment_warm<K: Kernel>(" "$R_MANAGER" \
    || { bad "H. \$R_MANAGER has no create_environment_warm() — init's caller would build its facts by hand"; h=1; }
grep -qF "create_environment_mode(k, partition, index, images, false)" "$R_MANAGER" \
    || { bad "H. the warm create does not skip the store attach — the install would then refuse a store that already exists"; h=1; }
grep -qF "match crate::app_warm::install(k, &env, id, console_id)" "$R_MANAGER" \
    || { bad "H. the manager does not call app_warm::install() with the environment its create returned"; h=1; }
grep -qF "k.app_warm_install(&mut req)" "$R_CALLER" \
    || { bad "H. app_warm.rs does not send the request through the ABI twin"; h=1; }
for field in "env.px_heap, env.rd_heap, env.rd_storage" \
             "env.ramdisk_r, env.ramdisk_w, env.posix_r, env.posix_w" \
             "store_region_base: env.rd_storage"; do
    grep -qF "$field" "$R_CALLER" \
        || { bad "H. app_warm.rs does not take $field from the created environment"; h=1; }
done
[ "$h" -eq 0 ] && ok "H. init's caller sends the created environment's own regions, channels and store, in the record's order"

if [ "$fail" -ne 0 ]; then
    echo
    echo "app_bundle_warm_pin_check: the two sides of the warm-install request are not in step."
    echo "  C:    $C_HDR / $C_VERB / $C_DISPATCH"
    echo "  Rust: $R_KABI::$R_STRUCT / $R_CALLER / $R_MANAGER"
    exit 1
fi
echo
echo "app_bundle_warm_pin_check: the kernel's warm-install request and init's are the same 112 bytes, field for field, and init sends it from a real create."
exit 0
