#!/usr/bin/env bash
# busybox_applets_check.sh — boot check for the minimal BusyBox applets
# spawned through linux_spawn.
#
# The dedicated `e7_busybox` profile embeds
# `user/sidecar/fixtures/busybox_minimal.elf` (BusyBox 1.36.1 + musl 1.2.4,
# static ET_EXEC at 0x40000000) and spawns its applets as Linux children:
#
#   set 1 (`e7_busybox`):      echo, cat, ls, wc, head, tail, seq, printf
#   set 2 (`e7_busybox_rest`): true, false, ash
#
# `printf '%01050d\n' 0` writes 1051 bytes through BusyBox stdio. The check
# requires the observed writev chunks 1024, 25 and 2, which exercise the
# shim's writev clamp and the retry of the short write.
#
# By default the check builds both scratch ISOs itself:
#
#   bash tests/busybox_applets_check.sh
#
# Set BUSYBOX_SKIP_BUILD=1 to boot already-built images from
# BUSYBOX_ISO_1 / BUSYBOX_ISO_2. The fixture is rebuilt reproducibly with:
#
#   bash user/sidecar/fixtures/build_busybox_minimal.sh
#
# GUARD-KIND: runtime (needs the build toolchain and QEMU + a serial pipe,
# or prebuilt scratch ISOs via BUSYBOX_SKIP_BUILD=1).
set -u
cd "$(dirname "$0")/.." || exit 1

# ─── Source half (runs even where the ISO/QEMU is unavailable) ───────────
src_fails=0
sok()  { echo "ok:   $1"; }
sbad() { echo "FAIL: $1"; src_fails=$((src_fails + 1)); }

le_uint() {
    od -An -tu1 -j "$2" -N "$3" "$1" 2>/dev/null | awk '{ for (i = 1; i <= NF; i++) b[n++] = $i }
        END { v = 0; for (i = n - 1; i >= 0; i--) v = v * 256 + b[i]; printf "%.0f", v }'
}

ELF=user/sidecar/fixtures/busybox_minimal.elf
SRC=user/sidecar/src/e7_busybox.rs
BLD=user/sidecar/fixtures/build_busybox_minimal.sh
if [ -s "$ELF" ]; then
    sok "the BusyBox fixture is present"
    le_size=$(wc -c < "$ELF")
    e_type=$(le_uint "$ELF" 16 2)
    e_entry=$(le_uint "$ELF" 24 8)
    e_phoff=$(le_uint "$ELF" 32 8)
    e_phentsize=$(le_uint "$ELF" 54 2)
    e_phnum=$(le_uint "$ELF" 56 2)
    has_text=0
    has_interp=0
    if [ -n "$e_phoff" ] && [ -n "$e_phentsize" ] && [ -n "$e_phnum" ] &&
       [ "$e_phentsize" -gt 0 ] 2>/dev/null; then
        i=0
        while [ "$i" -lt "$e_phnum" ]; do
            base=$(( e_phoff + i * e_phentsize ))
            p_type=$(le_uint "$ELF" "$base" 4)
            if [ "$p_type" = "3" ]; then has_interp=1; fi
            if [ "$p_type" = "1" ]; then
                v=$(le_uint "$ELF" "$(( base + 16 ))" 8)
                if [ "$v" = "1073741824" ]; then has_text=1; fi
            fi
            i=$(( i + 1 ))
        done
    fi
    [ "$e_type" = "2" ] && sok "the fixture is ET_EXEC" \
        || sbad "the fixture is not ET_EXEC (e_type=${e_type:-?})"
    [ "$has_text" -eq 1 ] && sok "the fixture has a PT_LOAD at 0x40000000" \
        || sbad "no PT_LOAD has p_vaddr 0x40000000"
    if [ -n "$e_entry" ] && [ "$e_entry" -ge 1073741824 ] 2>/dev/null &&
       [ "$e_entry" -lt 1075847168 ] 2>/dev/null; then
        sok "the fixture entry is inside the low image window"
    else
        sbad "the fixture entry is outside 0x40000000..0x40100000 (entry=${e_entry:-?})"
    fi
    [ "$has_interp" -eq 0 ] && sok "the fixture has no PT_INTERP (static)" \
        || sbad "the fixture has a PT_INTERP"
    [ "$le_size" -le 262144 ] && sok "the fixture fits the 256 KiB tail reserve" \
        || sbad "the fixture exceeds BB_RESERVE ($le_size bytes)"
else
    sbad "$ELF is missing/empty"
fi

for want in \
    'include_bytes!("../fixtures/busybox_minimal.elf")' \
    'pub const BB_RESERVE: u64 = 256 * 1024' \
    '"e7.bb.printf.0"' \
    '"%01050d\\n"' \
    '"e7.bb.ash.0"' \
    'LINUX_DEFAULT_ENV'; do
    grep -qF "$want" "$SRC" 2>/dev/null \
        && sok "e7_busybox.rs contains: $want" \
        || sbad "e7_busybox.rs lost: $want"
done
grep -qE '^e7_busybox = \[\]' user/sidecar/Cargo.toml 2>/dev/null &&
    grep -qE '^e7_busybox_rest = \[\]' user/sidecar/Cargo.toml 2>/dev/null \
    && sok "user/sidecar/Cargo.toml defines both BusyBox features" \
    || sbad "user/sidecar/Cargo.toml lacks e7_busybox or e7_busybox_rest"
grep -qF 'pub mod e7_busybox;' user/sidecar/src/lib.rs 2>/dev/null \
    && sok "the sidecar declares the e7_busybox module" \
    || sbad "lib.rs does not declare e7_busybox"
grep -qF 'crate::e7_busybox::spawn' user/sidecar/src/entry.rs 2>/dev/null &&
    grep -qF 'crate::e7_busybox::BB_RESERVE' user/sidecar/src/entry.rs 2>/dev/null &&
    grep -qF '!cfg!(feature = "e7_busybox")' user/sidecar/src/entry.rs 2>/dev/null &&
    grep -qF '!cfg!(feature = "e7_busybox_rest")' user/sidecar/src/entry.rs 2>/dev/null \
    && sok "entry.rs reserves the tail, spawns the applets, and excludes the census probes" \
    || sbad "entry.rs lost the BusyBox reserve, spawn, or census exclusion"
grep -qF 'SIDECAR_BUSYBOX' Makefile 2>/dev/null &&
    grep -qF 'x86-iso-busybox:' Makefile 2>/dev/null \
    && sok "the Makefile builds the dedicated BusyBox image" \
    || sbad "Makefile lost SIDECAR_BUSYBOX or x86-iso-busybox"
grep -qF '!user/sidecar/fixtures/busybox_minimal.elf' .gitignore 2>/dev/null \
    && sok "the fixture is allowlisted in .gitignore" \
    || sbad ".gitignore does not allowlist the BusyBox fixture"
grep -qF '7a35eae33d5372a7c0da1188de798726f68825513b7ae3ebe97aaaa52114f039' "$BLD" 2>/dev/null &&
    grep -qF 'b8cc24c9574d809e7279c3be349795c5d5ceb6fdf19ca709f80cde50e47de314' "$BLD" 2>/dev/null \
    && sok "the fixture builder pins both source tarballs by sha256" \
    || sbad "$BLD is missing or lost its pinned checksums"

[ "$src_fails" -eq 0 ] || {
    echo "busybox_applets_check: $src_fails source failure(s)"
    exit 1
}

command -v qemu-system-x86_64 >/dev/null 2>&1 || {
    echo "ABORT: qemu-system-x86_64 not found — the live half cannot run here." >&2
    exit 2
}

W="$(mktemp -d "${TMPDIR:-/tmp}/busybox_applets.XXXXXX")"
QPID=""
CATPID=""
# The profile builds reuse the shared flattened sidecar outputs under
# user/target/.../release/*.bin. Save them before building and restore them
# in cleanup so this guard leaves the default sidecars (and
# sidecar_stamp_check, which runs later in run_checks.sh) untouched.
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
    kill ${QPID:-} 2>/dev/null || true
    kill ${CATPID:-} 2>/dev/null || true
    restore_flat
    rm -rf "${W:-}"
}
trap cleanup EXIT
trap 'cleanup; exit 1' TERM INT

if [ "${BUSYBOX_SKIP_BUILD:-0}" = "1" ]; then
    ISO_1="${BUSYBOX_ISO_1:-sls_operating_system_busybox_1.iso}"
    ISO_2="${BUSYBOX_ISO_2:-sls_operating_system_busybox_2.iso}"
    for iso in "$ISO_1" "$ISO_2"; do
        [ -f "$iso" ] || {
            echo "ABORT: $iso not found — build it with make x86-iso-busybox BUSYBOX_SET=1/2." >&2
            exit 2
        }
    done
else
    backup_flat
    for setno in 1 2; do
        ISO="$W/busybox_$setno.iso"
        echo "=== build: x86-iso-busybox BUSYBOX_SET=$setno ==="
        if ! make -j"${JOBS:-$(nproc)}" x86-iso-busybox \
                BUSYBOX_SET="$setno" \
                BUSYBOX_CPIO="$W/sidecars_busybox_$setno.cpio" \
                BUSYBOX_ISO="$ISO" > "$W/make_$setno.log" 2>&1; then
            echo "FAIL: build of BusyBox set $setno failed:" >&2
            tail -40 "$W/make_$setno.log" >&2
            cp "$W/make_$setno.log" "/tmp/busybox_applets_make_$setno.log" 2>/dev/null || true
            echo "      build log kept at /tmp/busybox_applets_make_$setno.log" >&2
            exit 1
        fi
    done
    ISO_1="$W/busybox_1.iso"
    ISO_2="$W/busybox_2.iso"
fi

ACCEL="${QEMU_ACCEL:-}"
if [ -z "$ACCEL" ]; then
    if [ -e /dev/kvm ] && [ -r /dev/kvm ]; then
        ACCEL="-accel kvm"
    else
        ACCEL="-accel tcg,thread=multi"
    fi
fi

fails=0
ok()  { echo "ok:   $1"; }
bad() { echo "FAIL: $1"; fails=$((fails + 1)); }

boot_set() {
    local setno="$1" iso="$2" expected_names="$3"
    local img="$W/disk_$setno.img"
    local ser="$W/serial_$setno"
    local log="$W/boot_$setno.log"
    local qerr="$W/qemu_$setno.err"
    local name all_done

    qemu-img create -f raw "$img" 10G >/dev/null 2>&1
    mkfifo "$ser.in" "$ser.out" 2>/dev/null || true
    cat "$ser.out" > "$log" &
    CATPID=$!
    qemu-system-x86_64 -cdrom "$iso" \
        -drive id=disk,file="$img",if=none,format=raw \
        -device nvme,drive=disk,serial=slsdev0 \
        -netdev user,id=net0 -device e1000,netdev=net0,mac=52:54:00:12:34:01 \
        -display none -m 4G -smp 4 -boot d -no-reboot $ACCEL \
        -serial pipe:"$ser" 2>"$qerr" &
    QPID=$!

    for _ in $(seq 1 "${BUSYBOX_WAIT:-600}"); do
        all_done=1
        for name in $expected_names; do
            if ! grep -aqF "child=$name exit_group" "$log" 2>/dev/null; then
                all_done=0
                break
            fi
        done
        [ "$all_done" -eq 1 ] && break
        if grep -aqE '\[FAULT\] Kernel|\[KERNEL PANIC\]' "$log" 2>/dev/null; then
            break
        fi
        if ! kill -0 "$QPID" 2>/dev/null; then break; fi
        sleep 1
    done
    kill "$QPID" 2>/dev/null || true
    kill "$CATPID" 2>/dev/null || true
    wait "$QPID" 2>/dev/null || true
    wait "$CATPID" 2>/dev/null || true
    QPID=""
    CATPID=""

    if [ "$all_done" -ne 1 ]; then
        bad "set $setno did not finish all applet children"
        [ -s "$qerr" ] && sed 's/^/      qemu: /' "$qerr" >&2
        cp "$log" "/tmp/busybox_applets_set${setno}.log" 2>/dev/null &&
            echo "      boot log kept at /tmp/busybox_applets_set${setno}.log"
    fi
    BOOT_LOG_1="${BOOT_LOG_1:-}"
    if [ "$setno" = "1" ]; then BOOT_LOG_1="$log"; else BOOT_LOG_2="$log"; fi
}

BOOT_LOG_1=""
BOOT_LOG_2=""

check_common() {
    local setno="$1" log="$2"
    if grep -aqE '\[FAULT\] Kernel|\[KERNEL PANIC\]' "$log"; then
        bad "set $setno: the serial log contains a kernel fault/panic line"
    else
        ok "set $setno: the serial log contains no kernel fault or panic line"
    fi
    if grep -aqE 'child=e7\.bb\.[^ ]* (-> ENOSYS|refused|mismatch|FAILED|FAIL)|TRACK TABLE FULL|VFS task alloc FAILED' "$log"; then
        bad "set $setno: a candidate syscall or spawn failed:"
        grep -aE 'child=e7\.bb\.|TRACK TABLE FULL|VFS task alloc FAILED' "$log" | tail -20 | sed 's/^/      /'
    else
        ok "set $setno: no candidate ENOSYS, refusal, payload mismatch, or spawn failure"
    fi
}

check_exit() {
    local log="$1" name="$2" status="$3"
    grep -aqF "child=$name exit_group status=$status" "$log" \
        && ok "$name exited with status $status" \
        || bad "$name did not exit with status $status"
}

check_line() {
    local log="$1" needle="$2" why="$3"
    grep -aqF "$needle" "$log" \
        && ok "$why" \
        || bad "$why (missing: $needle)"
}

# ─── Set 1: file/stream applets and the >1 KiB stdio flush ───────────────
boot_set 1 "$ISO_1" "e7.bb.echo.0 e7.bb.cat.0 e7.bb.ls.0 e7.bb.wc.0 e7.bb.head.0 e7.bb.tail.0 e7.bb.seq.0 e7.bb.printf.0"
log="$BOOT_LOG_1"

for spec in \
    "e7.bb.echo.0 0" "e7.bb.cat.0 0" "e7.bb.ls.0 0" "e7.bb.wc.0 0" \
    "e7.bb.head.0 0" "e7.bb.tail.0 0" "e7.bb.seq.0 0" "e7.bb.printf.0 0"; do
    set -- $spec
    check_exit "$log" "$1" "$2"
done
check_line "$log" 'child=e7.bb.echo.0 write ok len=11' "echo wrote 11 bytes"
grep -aqF 'child=e7.bb.echo.0' "$log" && grep -aqF 'BB-ECHO-OK' "$log" \
    && ok "echo printed BB-ECHO-OK" || bad "echo did not print BB-ECHO-OK"
check_line "$log" 'child=e7.bb.cat.0 write ok len=155' "cat read and wrote 155 bytes of /etc/init.rc"
check_line "$log" 'child=e7.bb.ls.0 write ok' "ls completed a write"
check_line "$log" 'child=e7.bb.wc.0 write ok len=16' "wc counted /etc/init.rc"
grep -aqF 'child=e7.bb.wc.0' "$log" && grep -aqF '12 /etc/init.rc' "$log" \
    && ok "wc printed 12 /etc/init.rc" || bad "wc did not print 12 /etc/init.rc"
check_line "$log" 'child=e7.bb.head.0 write ok len=29' "head wrote the first line"
check_line "$log" 'child=e7.bb.tail.0 write ok len=3' "tail wrote the last line (sh)"
grep -aqF 'child=e7.bb.tail.0' "$log" && grep -aqF '|sh.|' "$log" \
    && ok "tail printed sh" || bad "tail did not print sh"
for n in 1 2 3; do
    check_line "$log" "child=e7.bb.seq.0 write ok len=2 |$n.|" "seq wrote $n"
done

# The >1 KiB stdio flush: BusyBox printf writes 1051 bytes. The shim's
# writev gather clamps each pass and BusyBox retries the remainder, so the
# trace must show the 1024, 25 and 2 byte writes for this child.
printf_lines="$(grep -aF 'child=e7.bb.printf.0' "$log" 2>/dev/null || true)"
echo "$printf_lines" | grep -qF 'write ok len=1024' \
    && ok "printf writev pass 1 is clamped to 1024 bytes" \
    || bad "printf did not show the 1024-byte clamped writev pass"
echo "$printf_lines" | grep -qF 'write ok len=25' \
    && ok "printf writev pass 2 retries 25 bytes" \
    || bad "printf did not show the 25-byte short-write retry"
echo "$printf_lines" | grep -qF 'write ok len=2' \
    && ok "printf writev pass 3 retries the final 2 bytes" \
    || bad "printf did not show the final 2-byte writev retry"
[ "$(echo "$printf_lines" | grep -cF 'write ok len=' || true)" -ge 3 ] \
    && ok "printf completed at least three successful writev passes" \
    || bad "printf made fewer than three successful writev passes"
if echo "$printf_lines" | grep -aqE -- '-> ENOSYS|refused|mismatch|FAILED'; then
    bad "printf saw a syscall refusal or mismatch"
else
    ok "printf saw no syscall refusal or mismatch"
fi
check_common 1 "$log"

# ─── Set 2: true, false and the ash shell ─────────────────────────────────
boot_set 2 "$ISO_2" "e7.bb.true.0 e7.bb.false.0 e7.bb.ash.0"
log="$BOOT_LOG_2"

check_exit "$log" "e7.bb.true.0" 0
check_exit "$log" "e7.bb.false.0" 1
check_exit "$log" "e7.bb.ash.0" 0
check_line "$log" 'child=e7.bb.ash.0 write ok len=10' "ash echoed 10 bytes"
grep -aqF 'child=e7.bb.ash.0' "$log" && grep -aqF 'BB-ASH-OK' "$log" \
    && ok "ash printed BB-ASH-OK" || bad "ash did not print BB-ASH-OK"
check_common 2 "$log"

echo ""
if [ "$fails" -eq 0 ]; then
    echo "busybox_applets_check: 0 failure(s)"
    exit 0
fi
echo "busybox_applets_check: $fails failure(s)"
exit 1
