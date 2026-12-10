#!/usr/bin/env bash
# app_bundle_install_check_smoke.sh — the teeth behind A2's import path.
#
# Each clause of tests/app_bundle_install_check.sh is a claim. A claim without a
# tooth is a sentence, so this script mutates ONE thing in a throwaway copy per
# tooth and requires the check to go RED, then requires it GREEN on the
# untouched copy. Every tooth names the claim it removes.
#
# Usage: bash tests/app_bundle_install_check_smoke.sh
# Exit: 0 every tooth bit and the tree is green, 1 one did not, 2 cannot run.
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
W="$(mktemp -d "${TMPDIR:-/tmp}/app_bundle_install_smoke.XXXXXX")" || exit 2
trap 'rm -rf "$W"' EXIT

copy_tree() {
    rm -rf "$W/t"
    mkdir -p "$W/t/tests" "$W/t/drivers" "$W/t/kernel" "$W/t/tools"
    cp -a "$ROOT/Makefile" "$W/t/Makefile" || return 1
    cp -a "$ROOT"/kernel/*.c "$ROOT"/kernel/*.h "$W/t/kernel/" 2>/dev/null
    cp -a "$ROOT/tools/app_bundle.py" "$W/t/tools/" || return 1
    cp -a "$ROOT/tests/app_bundle_install_host_test.c" \
          "$ROOT/tests/partition_host_stubs.h" \
          "$ROOT/tests/app_bundle_install_check.sh" "$W/t/tests/" || return 1
    return 0
}

run_check() {
    ( cd "$1" && bash tests/app_bundle_install_check.sh ) >"$W/out.log" 2>&1
}

fail=0
tooth() {   # tooth <name> <expected-substring>
    name="$1"; want="$2"
    if run_check "$W/t"; then
        echo "FAIL: tooth '$name' did not bite — the check stayed green after: $name"
        fail=1
    elif grep -qF -- "$want" "$W/out.log"; then
        echo "ok:   tooth '$name' bites by name: $want"
    else
        echo "FAIL: tooth '$name' bit, but not for the named reason (wanted: $want)"
        sed 's/^/      /' "$W/out.log" | tail -6
        fail=1
    fi
}

copy_tree || { echo "ABORT: could not copy the tree" >&2; exit 2; }

# ── Control: the untouched copy is green ─────────────────────────────────
if run_check "$W/t"; then
    echo "ok:   the untouched copy is green (a tooth below is the only difference)"
else
    echo "ABORT: the untouched copy is already red — the teeth would prove nothing" >&2
    sed 's/^/      /' "$W/out.log" | tail -8
    exit 2
fi

# ── 1. A store refusal keeps the slot ────────────────────────────────────
copy_tree
python3 - "$W/t/kernel/app_bundle_install.c" <<'PY'
import sys
path = sys.argv[1]
text = open(path).read()
old = """        if (extent_attached) env_storage_release(req->region_base);
        env_payload_slot_release(slot);
        kernel_serial_printf(
            "[BUNDLE] install refused: AB_INSTALL_STORE"""
new = """        if (extent_attached) env_storage_release(req->region_base);
        kernel_serial_printf(
            "[BUNDLE] install refused: AB_INSTALL_STORE"""
assert old in text, "the store refusal's slot release was not found"
open(path, "w").write(text.replace(old, new, 1))
PY
tooth "the store refusal stops giving the payload slot back" \
      "gave back BOTH claims"

# ── 2. A store refusal keeps the extent ──────────────────────────────────
copy_tree
python3 - "$W/t/kernel/app_bundle_install.c" <<'PY'
import sys
path = sys.argv[1]
text = open(path).read()
old = """    if (rc != ENV_CKPT_REFUSE_NONE) {
        if (extent_attached) env_storage_release(req->region_base);
        env_payload_slot_release(slot);"""
new = """    if (rc != ENV_CKPT_REFUSE_NONE) {
        env_payload_slot_release(slot);"""
assert old in text, "the store refusal's extent release was not found"
open(path, "w").write(text.replace(old, new, 1))
PY
tooth "the store refusal stops giving the extent back" \
      "gave back BOTH claims"

# ── 3. The capture stops honouring the claims ────────────────────────────
copy_tree
sed -i 's#if (!used \&\& !env_payload_slot_claimed(s)) { slot = s; break; }#if (!used) { slot = s; break; }#' \
    "$W/t/kernel/env_payload.c"
tooth "the capture stops skipping a claimed payload slot" \
      "does not consult the slot claims"

# ── 4. The record is stored under the exporting node's identity ──────────
copy_tree
sed -i 's#^    keyed.record.partition_id = req->partition_id;#    keyed.record.partition_id = keyed.record.partition_id;#' \
    "$W/t/kernel/app_bundle_install.c"
sed -i 's#^    keyed.record.index        = req->index;#    keyed.record.index        = keyed.record.index;#' \
    "$W/t/kernel/app_bundle_install.c"
tooth "the install stops naming the created environment" \
      "keyed by the environment the CALLER created"

# ── 5. The store's existence is no longer asked first ────────────────────
# With the check gone the attach runs over a store the environment already
# owns, and the point of the tooth is that the install can no longer tell.
copy_tree
python3 - "$W/t/kernel/app_bundle_install.c" <<'PY'
import sys
path = sys.argv[1]
text = open(path).read()
old = r'''        uint64_t had_lba = 0ull, had_sectors = 0ull;
        uint32_t had_bytes = 0u;
        if (env_storage_extent_of(req->partition_id, req->index,
                                  &had_lba, &had_sectors, &had_bytes) == 0) {
            env_payload_slot_release(slot);
            kernel_serial_printf(
                "[BUNDLE] install refused: AB_INSTALL_EXTENT (partition=%u index=%u already owns an extent of %u bytes; this import will not take it)\n",
                (unsigned)req->partition_id, (unsigned)req->index,
                (unsigned)had_bytes);
            return ai_refuse(AB_INSTALL_EXTENT, had_bytes, 2u);
        }
'''
assert old in text, "the store-existence check was not found"
open(path, "w").write(text.replace(old, "", 1))
PY
tooth "the install stops asking whether the environment already owns a store" \
      "the pre-existing store survives"

if [ "$fail" -ne 0 ]; then
    echo "FAIL: A2's import path has a tooth that does not bite"
    exit 1
fi
echo "PASS: every tooth bites, and the untouched tree is green"
exit 0
