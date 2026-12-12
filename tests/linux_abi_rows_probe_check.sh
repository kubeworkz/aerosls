#!/usr/bin/env bash
# linux_abi_rows_probe_check.sh — the ten Python-census rows' boot probe.
#
# kernel/linux_abi.c classifies ten numbers the Python candidate's census
# measured and the table used to leave UNKNOWN: fstat 5, ioctl 16, readv 19,
# getcwd 79, readlink 89 (LSC_FD) and getuid 102, getgid 104, geteuid 107,
# getegid 108, getrandom 318 (LSC_LOCAL). tests/linux_syscall_table_host_test.c
# pins the CLASS of each row; this check is the boot half — the rows are really
# exercised, so a table class is not the only evidence.
#
# Markers on serial (fixtures/e7_abi_rows_probe.S):
#   E7AR-START        the program ran
#   E7AR-<NAME> <hex> that syscall's return (16 hex digits; an errno is
#                     negative, e.g. ffffffffffffffda = -ENOSYS)
#   E7AR-END          all ten were asked
#   E7AR-FAIL         the scratch page could not be mapped (must be absent)
# Sidecar lines (one per forward):
#   [E7] linux: num=00000005 child=e7.abi.probe.0 ...
# and the same for 00000010, 00000013, 0000004F, 00000059, 00000066,
# 00000068, 0000006B, 0000006C, 0000013E. A number with no row is refused at
# the trap as UNKNOWN and produces NO sidecar line at all, so these ten lines
# are the fact the class alone cannot show.
#
# The serial's hex columns are the record of WHAT the seam answered; this
# check does not require any of them to be a success, because a row says where
# an answer comes from, not that its arm exists yet.
#
# GUARD-KIND: runtime (needs the built ISO + QEMU + a serial pipe).
set -u
cd "$(dirname "$0")/.." || exit 1

# ─── Source half (runs even where the ISO/QEMU is unavailable) ───────────
src_fails=0
sok()  { echo "ok:   $1"; }
sbad() { echo "FAIL: $1"; src_fails=$((src_fails + 1)); }

[ -s user/sidecar/fixtures/e7_abi_rows_probe.flat ] \
    && sok "the ABI-rows probe's flat payload is present" \
    || sbad "user/sidecar/fixtures/e7_abi_rows_probe.flat is missing/empty"
grep -qF 'E7AR-END' user/sidecar/fixtures/e7_abi_rows_probe.S 2>/dev/null \
    && sok "the fixture carries its end marker" \
    || sbad "the fixture no longer carries E7AR-END"
grep -qF 'pub mod e7_abi_rows_probe;' user/sidecar/src/lib.rs \
    && sok "the sidecar declares the ABI-rows-probe module" \
    || sbad "user/sidecar/src/lib.rs does not declare e7_abi_rows_probe"
grep -qF 'crate::e7_abi_rows_probe::spawn' user/sidecar/src/entry.rs \
    && sok "the sidecar boot spawns the probe through the real create" \
    || sbad "entry.rs no longer spawns e7_abi_rows_probe"

# The ten rows, each with the class the change gave it. A row that moved to
# another class (or vanished, becoming UNKNOWN) reddens by number.
row() {
    if grep -qE "\{ *$1, *$2" kernel/linux_abi.c; then
        sok "$3 ($1) has its $2 row"
    else
        sbad "kernel/linux_abi.c has no { $1, $2 } row for $3"
    fi
}
row   5 LSC_FD    fstat
row  16 LSC_FD    ioctl
row  19 LSC_FD    readv
row  79 LSC_FD    getcwd
row  89 LSC_FD    readlink
row 102 LSC_LOCAL getuid
row 104 LSC_LOCAL getgid
row 107 LSC_LOCAL geteuid
row 108 LSC_LOCAL getegid
row 318 LSC_LOCAL getrandom

[ -s tests/linux_syscall_table_host_test.c ] \
    && sok "the table host test is present" \
    || sbad "tests/linux_syscall_table_host_test.c is missing"

[ "$src_fails" -eq 0 ] || { echo "linux_abi_rows_probe_check: $src_fails source failure(s)"; exit 1; }

[ -f sls_operating_system.iso ] || {
    echo "ABORT: sls_operating_system.iso not found — run 'make x86-iso' first." >&2
    exit 2
}
command -v qemu-system-x86_64 >/dev/null 2>&1 || {
    echo "ABORT: qemu-system-x86_64 not found — the live half cannot run here." >&2
    exit 2
}

W="$(mktemp -d)"
SER="$W/serial"
IMG="$W/disk.img"
LOG="$W/boot.log"
qemu-img create -f raw "$IMG" 10G >/dev/null 2>&1
mkfifo "$SER.in" "$SER.out" 2>/dev/null || true
cat "$SER.out" > "$LOG" &
CATPID=$!

ACCEL="${QEMU_ACCEL:-}"
if [ -z "$ACCEL" ]; then
    if [ -e /dev/kvm ] && [ -r /dev/kvm ]; then
        ACCEL="-accel kvm"
    else
        ACCEL="-accel tcg,thread=multi"
    fi
fi

qemu_err() { [ -s "$W/qemu.err" ] && sed 's/^/      qemu: /' "$W/qemu.err" >&2; }

qemu-system-x86_64 -cdrom sls_operating_system.iso \
    -drive id=disk,file="$IMG",if=none,format=raw \
    -device nvme,drive=disk,serial=slsdev0 \
    -netdev user,id=net0 \
    -device e1000,netdev=net0,mac=52:54:00:12:34:01 \
    -display none -m 4G -smp 4 -boot d -no-reboot \
    $ACCEL \
    -serial pipe:"$SER" 2>"$W/qemu.err" &
QPID=$!

cleanup() { kill ${QPID:-} 2>/dev/null; kill ${CATPID:-} 2>/dev/null; rm -rf ${W:-}; }
trap cleanup EXIT
trap 'cleanup; exit 1' TERM INT

saw=0
for _ in $(seq 1 300); do
    if grep -aqF 'E7AR-END' "$LOG" 2>/dev/null; then saw=1; break; fi
    if ! kill -0 "$QPID" 2>/dev/null; then break; fi
    sleep 1
done

fails=0
ok()  { echo "ok:   $1"; }
bad() { echo "FAIL: $1"; fails=$((fails + 1)); }

if [ "$saw" -ne 1 ]; then
    echo "FAIL: the ABI-rows probe did not reach E7AR-END in 300s"
    qemu_err
    tail -50 "$LOG" 2>/dev/null | sed 's/^/      /'
    cp "$LOG" "${E7AR_LOG:-/tmp/linux_abi_rows_probe_boot.log}" 2>/dev/null && \
        echo "      boot log kept at ${E7AR_LOG:-/tmp/linux_abi_rows_probe_boot.log}"
    exit 1
fi

grep -aqF 'E7AR-START' "$LOG" \
    && ok "the probe printed its start marker" \
    || bad "E7AR-START is missing"
grep -aqF 'E7AR-END' "$LOG" \
    && ok "the probe asked all ten numbers" \
    || bad "E7AR-END is missing"
if grep -aqF 'E7AR-FAIL' "$LOG"; then
    bad "the probe could not map its scratch page (E7AR-FAIL)"
else
    ok "no E7AR-FAIL marker"
fi

# Each label with its answer, and each forward the sidecar logged.
num() {   # $1 = label, $2 = 8-hex syscall number, $3 = name
    if grep -aqE "^E7AR-$1 [0-9a-f]{16}" "$LOG"; then
        ok "$3: the probe printed a return — $(grep -aE "^E7AR-$1 " "$LOG" | head -1)"
    else
        bad "$3: no E7AR-$1 line with a 16-digit return"
    fi
    if grep -aqF "num=$2 child=e7.abi.probe.0" "$LOG"; then
        ok "$3 ($2): the sidecar logged the forward"
    else
        bad "$3: no 'num=$2 child=e7.abi.probe.0' line — the row did not reach the sidecar"
    fi
}
num FSTAT    00000005 fstat
num IOCTL    00000010 ioctl
num READV    00000013 readv
num GETCWD   0000004F getcwd
num READLINK 00000059 readlink
num GETUID   00000066 getuid
num GETGID   00000068 getgid
num GETEUID  0000006B geteuid
num GETEGID  0000006C getegid
num GETRANDOM 0000013E getrandom

# The serial is kept on a green run too: it IS the record of what the ten
# rows answered (evidence/linux_abi_rows_probe_boot.log is this file from the
# committed run), not only a failure artifact.
cp "$LOG" "${E7AR_LOG:-/tmp/linux_abi_rows_probe_boot.log}" 2>/dev/null && \
    echo "boot log kept at ${E7AR_LOG:-/tmp/linux_abi_rows_probe_boot.log}"

echo ""
echo "linux_abi_rows_probe_check: $fails failure(s)"
[ "$fails" -eq 0 ]
