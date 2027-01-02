#!/usr/bin/env bash
# tests/env_console_access_ro_check_smoke.sh — proves
# tests/env_console_access_ro_check.sh has teeth: when access(21) with W_OK on
# a read-only aerofs path does NOT return EROFS, the guard must FAIL (not pass
# quietly), and the unmodified guard must pass on the real ISO.
#
# ─── What the tooth is ─────────────────────────────────────────────────────
# The guard's live claim is that access(21) W_OK on the read-only v1 aerofs
# root returns -EROFS, which the probe reports as ROACCESS-WOK-EROFS. A guard
# that only checked "the console works" or "the probe exits 0" would pass even
# when the VFS stops refusing W_OK on a read-only mount.
#
# The smoke backs up user/vfs/src/vfs.rs, deletes the EROFS refusal from
# Vfs::access (the exact defect the guard exists to catch), and builds a real
# e7_ro_access ISO from that source into a temp path with
# `make x86-iso-ro-access`. It then runs the guard with RO_ACCESS_ISO pointing
# at that mutant ISO. The probe prints ROACCESS-WOK-BAD (access returned 0),
# so the guard MUST exit 1 and name the missing ROACCESS-WOK-EROFS marker and
# the BAD marker. The source is restored immediately after the mutant build;
# the tracked sidecars are never overwritten (the build uses a temp cpio).
#
# The smoke then runs the same guard against the real e7_ro_access ISO, which
# must pass (rc=0), so the smoke also proves the guard is not failing
# everything.
#
# Needs Linux x86_64, cargo + the bare-metal sidecar toolchain, make + the
# kernel build toolchain (grub-mkrescue), python3 and QEMU. It is on
# run_source_smokes.sh's build-needed exclusion list and runs on a build host
# via run_guard_smokes.sh (and in CI's kernel-guards job).
#
# Exit: 0 when the tooth fired and the real input still passed, 1 otherwise,
# 2 on a missing prerequisite.
set -u

cd "$(dirname "$0")/.." || exit 2

command -v qemu-system-x86_64 >/dev/null 2>&1 || {
    echo "ABORT: qemu-system-x86_64 not installed" >&2
    exit 2
}
command -v python3 >/dev/null 2>&1 || {
    echo "ABORT: python3 not installed" >&2
    exit 2
}
command -v make >/dev/null 2>&1 || {
    echo "ABORT: make not installed" >&2
    exit 2
}
command -v cargo >/dev/null 2>&1 || {
    echo "ABORT: cargo not installed" >&2
    exit 2
}
[ "$(uname -s)" = Linux ] && [ "$(uname -m)" = x86_64 ] || {
    echo "ABORT: this smoke needs Linux x86_64" >&2
    exit 2
}

W="$(mktemp -d "${TMPDIR:-/tmp}/roaccess_smoke.XXXXXX")"
VFS_SRC=user/vfs/src/vfs.rs
VFS_ORIG="$W/vfs.rs.orig"
MUTATED=0

# The profile build rewrites the shared flattened sidecar outputs under
# user/target/.../release/*.bin. Save and restore them so this smoke leaves
# the default sidecars untouched.
FLAT_DIR=user/target/x86_64-unknown-none/release
FLAT_BACKUP="$W/flat_backup"
FLAT_ORIGINAL="$W/flat_original"
backup_flat() {
    mkdir -p "$FLAT_BACKUP"
    : > "$FLAT_ORIGINAL"
    if [ -d "$FLAT_DIR" ]; then
        for f in "$FLAT_DIR"/*.bin; do
            [ -e "$f" ] || continue
            basename "$f" >> "$FLAT_ORIGINAL"
            cp -p "$f" "$FLAT_BACKUP/"
        done
    fi
}
restore_flat() {
    [ -f "$FLAT_ORIGINAL" ] || return 0
    if [ -d "$FLAT_DIR" ]; then
        for f in "$FLAT_DIR"/*.bin; do
            [ -e "$f" ] || continue
            if ! grep -qxF "$(basename "$f")" "$FLAT_ORIGINAL"; then
                rm -f "$f"
            fi
        done
    fi
    for f in "$FLAT_BACKUP"/*.bin; do
        [ -e "$f" ] || continue
        cp -p "$f" "$FLAT_DIR/"
    done
}
cleanup() {
    if [ "$MUTATED" = 1 ]; then
        [ -f "$VFS_ORIG" ] && cp -p "$VFS_ORIG" "$VFS_SRC"
        touch "$VFS_SRC"
        MUTATED=0
    fi
    restore_flat
    rm -rf "$W"
}
trap cleanup EXIT
trap 'cleanup; exit 1' TERM INT

# Match the toolchain the job used: host gcc/ld when x86_64-elf-gcc is absent.
MAKE_ARGS=()
if ! command -v x86_64-elf-gcc >/dev/null 2>&1 && command -v gcc >/dev/null 2>&1 && \
   command -v ld >/dev/null 2>&1; then
    MAKE_ARGS=(X86_CC=gcc X86_LD=ld)
fi

fails=0

backup_flat

# ── Build the real e7_ro_access ISO once ────────────────────────────────────
echo "BUILD  real e7_ro_access ISO"
REAL_ISO="$W/real.iso"
if ! make -j"${JOBS:-$(nproc)}" "${MAKE_ARGS[@]}" x86-iso-ro-access \
        RO_ACCESS_CPIO="$W/real.cpio" RO_ACCESS_ISO="$REAL_ISO" \
        > "$W/make_real.log" 2>&1; then
    echo "FAIL   real e7_ro_access ISO build failed:" >&2
    tail -30 "$W/make_real.log" | sed 's/^/       /' >&2
    exit 1
fi

# ── Mutate Vfs::access: remove the W_OK -> EROFS refusal ───────────────────
echo "TOOTH  env_console_access_ro_check.sh against an ISO whose access(21) W_OK does not return EROFS"
cp -p "$VFS_SRC" "$VFS_ORIG"
MUTATED=1
if python3 - "$VFS_SRC" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
old = """        if mode & 2 != 0 && fs.read_only() {
            return Err(Errno::ERofs); // W_OK on a read-only filesystem
        }
"""
new = """        // TOOTH: W_OK on a read-only mount no longer returns EROFS
"""
if s.count(old) != 1:
    sys.exit("expected exactly one access W_OK EROFS refusal block, found %d" % s.count(old))
open(p, "w").write(s.replace(old, new))
PY
then
    MUTANT_ISO="$W/mutant.iso"
    if make -j"${JOBS:-$(nproc)}" "${MAKE_ARGS[@]}" x86-iso-ro-access \
            RO_ACCESS_CPIO="$W/mutant.cpio" RO_ACCESS_ISO="$MUTANT_ISO" \
            > "$W/make_mutant.log" 2>&1; then
        # Restore the source before running anything else.
        cp -p "$VFS_ORIG" "$VFS_SRC"
        touch "$VFS_SRC"
        MUTATED=0

        out="$(RO_ACCESS_ISO="$MUTANT_ISO" RO_ACCESS_CASE_WAIT_S=5 \
               bash tests/env_console_access_ro_check.sh 2>&1)"
        rc=$?
        needle1="guest probe runs access(21) on the read-only root did not print 'ROACCESS-WOK-EROFS'"
        needle2="probe printed a BAD marker"
        if [ "$rc" -eq 1 ] && printf '%s' "$out" | grep -qF "$needle1" && \
           printf '%s' "$out" | grep -qF "$needle2"; then
            echo "TOOTH OK   guard failed (rc=1) against the no-EROFS mutant ISO"
        else
            echo "TOOTH FAIL guard rc=$rc against the mutant ISO, expected 1 naming '$needle1' and '$needle2'" >&2
            printf '%s\n' "$out" | tail -30 | sed 's/^/           /' >&2
            fails=$((fails + 1))
        fi
    else
        echo "TOOTH FAIL mutant ISO build failed:" >&2
        tail -30 "$W/make_mutant.log" | sed 's/^/           /' >&2
        fails=$((fails + 1))
    fi
else
    echo "TOOTH FAIL could not apply the access W_OK mutation to $VFS_SRC" >&2
    fails=$((fails + 1))
fi
if [ "$MUTATED" = 1 ]; then
    cp -p "$VFS_ORIG" "$VFS_SRC"
    touch "$VFS_SRC"
    MUTATED=0
fi
restore_flat

# ── RESTORE: the real ISO must still pass ───────────────────────────────────
echo "RESTORE env_console_access_ro_check.sh on the real ISO"
out="$(RO_ACCESS_ISO="$REAL_ISO" bash tests/env_console_access_ro_check.sh 2>&1)"
rc=$?
if [ "$rc" -eq 0 ]; then
    echo "RESTORE OK guard passed on the real ISO"
else
    echo "RESTORE FAIL guard rc=$rc on the real ISO, expected 0" >&2
    printf '%s\n' "$out" | tail -30 | sed 's/^/           /' >&2
    fails=$((fails + 1))
fi

[ "$fails" -eq 0 ] || { echo "FAIL   $fails tooth/restore assertion(s) failed" >&2; exit 1; }
echo "OK: the read-only access(21) guard reddens when W_OK does not return EROFS and passes on the real ISO (teeth proven)"
exit 0
