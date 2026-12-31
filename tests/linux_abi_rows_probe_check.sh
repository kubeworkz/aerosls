#!/usr/bin/env bash
# linux_abi_rows_probe_check.sh — the ten Python-census rows' boot probe,
# plus the increment-45 syscall-gap batch (pipe/pipe2, dup/dup2/dup3,
# fcntl F_DUPFD/F_DUPFD_CLOEXEC, socketpair, uname, gettimeofday, getppid).
#
# kernel/linux_abi.c classifies ten numbers the Python candidate's census
# measured and the table used to leave UNKNOWN: fstat 5, ioctl 16, readv 19,
# getcwd 79, readlink 89 (LSC_FD) and getuid 102, getgid 104, geteuid 107,
# getegid 108, getrandom 318 (LSC_LOCAL). Each row has a sidecar arm
# (user/sidecar/src/linux.rs) and, where the caller's out-pointer gets bytes
# back, a kernel reply plan (kernel/linux_abi.c). This check is the boot half:
# each number really traps, is answered, and returns the value Linux returns
# for that call shape.
#
# Markers on serial (fixtures/e7_abi_rows_probe.S):
#   E7AR-START        the program ran
#   <num> <hex>       one line per call: the syscall number, then its return
#   E7AR-END          all ten were asked
#   E7AR-FAIL         the scratch page could not be mapped (must be absent)
#
# The answer is read from the SIDECAR's own line — `… child=e7.abi.probe.0
# write ok len=N |<num> <hex>…|` — not from the console stream. The sidecar
# logs the first 24 bytes of every console write in one atomic kernel line,
# and a tag plus sixteen digits is at most 21 bytes, so the answer cannot be
# spliced by another child's output (measured: one report's console line was
# interleaved into a kernel log line and could not be grepped).
#
# The expected returns are the call shapes' Linux answers:
#   fstat(1, buf)              0        (the console: a char device)
#   ioctl(1, TCGETS, buf)      0        (one termios back)
#   readv(0, {len 0}, 1)       0        (a zero-length gather)
#   getcwd(buf, 128)           2        (LEN of "/" plus its NUL)
#   readlink("/", buf, 128)    -22      (EINVAL: "/" is not a symlink)
#   getuid/getgid/geteuid/getegid  0    (the root identity this shim models)
#   getrandom(buf, 16, 0)      16       (the count it filled)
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

# The ten rows, each with the class the table gave it.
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
row  22 LSC_FD    pipe
row  32 LSC_FD    dup
row  33 LSC_FD    dup2
row  53 LSC_FD    socketpair
row  63 LSC_LOCAL uname
row  96 LSC_LOCAL gettimeofday
row 110 LSC_TASK  getppid
row 292 LSC_FD    dup3
row 293 LSC_FD    pipe2

# The arms themselves: one case per number in the sidecar, and the reply
# plans the count-truth answers need. A row whose arm was deleted reddens
# here rather than only at a boot.
arm() {
    if grep -qF "$1" user/sidecar/src/linux.rs; then
        sok "$2 has its sidecar arm ($1)"
    else
        sbad "user/sidecar/src/linux.rs no longer names $1 ($2's arm)"
    fi
}
arm 'LINUX_FSTAT =>'      fstat
arm 'LINUX_IOCTL =>'      ioctl
arm 'LINUX_READV =>'      readv
arm 'LINUX_GETCWD =>'     getcwd
arm 'LINUX_READLINK =>'   readlink
arm 'LINUX_GETRANDOM =>'  getrandom
arm 'LINUX_UNAME =>'      uname
arm 'LINUX_GETTIMEOFDAY =>' gettimeofday
arm 'LINUX_PIPE | LINUX_PIPE2 =>' pipe
arm 'LINUX_SOCKETPAIR =>' socketpair
arm 'LINUX_DUP | LINUX_DUP2 | LINUX_DUP3 =>' dup
arm 'F_DUPFD | F_DUPFD_CLOEXEC =>' fcntl
if grep -qF 'LINUX_GETUID | LINUX_GETGID | LINUX_GETEUID | LINUX_GETEGID =>' \
        user/sidecar/src/linux.rs; then
    sok "the four identities have one answer arm"
else
    sbad "linux.rs no longer answers getuid/getgid/geteuid/getegid"
fi
for plan in LINUX_FSTAT LINUX_IOCTL LINUX_GETCWD LINUX_READLINK LINUX_GETRANDOM \
            LINUX_UNAME LINUX_GETTIMEOFDAY LINUX_PIPE LINUX_SOCKETPAIR; do
    if grep -qF "num == $plan" kernel/linux_abi.c; then
        sok "$plan has a kernel reply plan"
    else
        sbad "kernel/linux_abi.c no longer plans $plan's reply"
    fi
done
grep -qF 'if (num == LINUX_READV)' kernel/syscall_dispatch.c \
    && sok "the dispatcher stages readv's iovec" \
    || sbad "syscall_dispatch.c no longer stages readv"
if ! grep -qE 'cmp +rax, 110' arch/x86/syscall.asm && \
   grep -qF 'SYS_SLS_VALLOC arm' arch/x86/syscall.asm && \
   grep -qF 'if (num == LINUX_GETPPID)' kernel/syscall_dispatch.c; then
    sok "110 (Linux getppid) is not routed by the pre-personality asm table and reaches the kernel-local arm"
else
    sbad "arch/x86/syscall.asm routes 110 before the personality branch or getppid's kernel-local arm is gone"
fi
[ -s tests/linux_syscall_table_host_test.c ] \
    && sok "the table host test is present" \
    || sbad "tests/linux_syscall_table_host_test.c is missing"

[ "$src_fails" -eq 0 ] || { echo "linux_abi_rows_probe_check: $src_fails source failure(s)"; exit 1; }

. tests/live_iso.inc || {
    echo "ABORT: tests/live_iso.inc missing — cannot refresh sls_operating_system.iso." >&2
    exit 2
}
ensure_fresh_iso "$(pwd)"
_iso_rc=$?
[ "$_iso_rc" -eq 0 ] || exit "$_iso_rc"
command -v qemu-system-x86_64 >/dev/null 2>&1 || {
    echo "ABORT: qemu-system-x86_64 not found — the live half cannot run here." >&2
    exit 2
}

W="$(mktemp -d)"
LOG="$W/boot.log"
QPID=""
qemu_err() { :; }
live_probe_boot "$LOG" || exit $?
cleanup() { rm -rf ${W:-}; }
trap cleanup EXIT
trap 'cleanup; exit 1' TERM INT

saw=0
for _ in $(seq 1 300); do
    if grep -aqF 'E7AR-END' "$LOG" 2>/dev/null; then saw=1; break; fi
    if ! kill -0 "$QPID" 2>/dev/null; then break; fi
    sleep 1
done

# A kernel yield line can land in the middle of a sidecar write excerpt
# because the sidecar logs with a serial write that the scheduler can
# preempt.  Remove the yield line and join its two halves, so the answer
# stays on one line for the greps below.  Keep the raw log for evidence.
RAW_LOG="$LOG"
awk '
    /\[PROC\] PID [0-9]+ yielded to PID [0-9]+/ {
        sub(/\[PROC\] PID [0-9]+ yielded to PID [0-9]+\r?$/, "")
        printf "%s", $0
        next
    }
    { print }
' "$LOG" > "$W/joined.log"
LOG="$W/joined.log"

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

# $1 = tag, $2 = the syscall number in the sidecar's 8-hex form, $3 = name,
# $4 = the expected return in 16 hex digits.
# One sidecar write excerpt may be intact, or its `write ok` words may be
# garbled by an interleaved yield line while `child=e7.abi.probe...` and
# the `|tag value` tail stay readable on that line.
write_excerpt_has() {
    if grep -aF "child=e7.abi.probe.0 write ok" "$LOG" \
            | grep -aqF "|$1 $2"; then
        return 0
    fi
    if grep -aF "child=e7.abi.probe" "$LOG" \
            | grep -aqF "|$1 $2"; then
        return 0
    fi
    return 1
}
num() {
    if grep -aqF "num=$2 child=e7.abi.probe.0" "$LOG"; then
        ok "$3 ($2): the sidecar logged the forward"
    else
        bad "$3: no 'num=$2 child=e7.abi.probe.0' line — the row did not reach the sidecar"
    fi
    if write_excerpt_has "$1" "$4"; then
        ok "$3 returned $4"
    else
        bad "$3: no write excerpt carrying '|$1 $4' (its answer)"
    fi
}
num  5   00000005 fstat     0000000000000000
num  16  00000010 ioctl     0000000000000000
num  19  00000013 readv     0000000000000000
num  79  0000004F getcwd    0000000000000002
num  89  00000059 readlink  ffffffffffffffea
num  102 00000066 getuid    0000000000000000
num  104 00000068 getgid    0000000000000000
num  107 0000006B geteuid   0000000000000000
num  108 0000006C getegid   0000000000000000
num  318 0000013E getrandom 0000000000000010
num  22  00000016 pipe      0000000000000000
num  33  00000021 dup2      0000000000000008
num  292 00000124 dup3      0000000000000009
num  32  00000020 dup       0000000000000005
num  72d 00000048 fcntl-F_DUPFD        000000000000000a
num  72c 00000048 fcntl-F_DUPFD_CLOEXEC 000000000000000b
num  72g 00000048 fcntl-F_GETFD        0000000000000001
num  53  00000035 socketpair 0000000000000000
num  63  0000003F uname      0000000000000000
num  96  00000060 gettimeofday 0000000000000000
num  293 00000125 pipe2      0000000000000000
num  35  00000023 nanosleep  0000000000000000
num  230 000000E6 clock_nanosleep 0000000000000000
num  51  00000033 getsockname 0000000000000000
num  54  00000036 setsockopt 0000000000000000
num  55  00000037 getsockopt 0000000000000000
num  46  0000002E sendmsg    0000000000000004
num  47  0000002F recvmsg    0000000000000004

# The write/read/content round trips in the same probe prove the descriptors
# share real backing, and the field checks prove the payloads' first bytes.
wrote() {
    if write_excerpt_has "$1" "$2"; then
        ok "$3 returned $2"
    else
        bad "$3: no write excerpt carrying '|$1 $2'"
    fi
}
wrote 22w  0000000000000004 "pipe write"
wrote 22r  0000000000000004 "pipe read"
wrote 22c  0000000000000001 "pipe bytes"
wrote 8w   0000000000000004 "dup2 write"
wrote 8r   0000000000000004 "dup2 read"
wrote 8c   0000000000000001 "dup2 bytes"
wrote 63c  0000000000000001 "uname field"
wrote 96c  0000000000000001 "gettimeofday epoch"
wrote 53w  0000000000000004 "socketpair write"
wrote 53r  0000000000000004 "socketpair read"
wrote 53c  0000000000000001 "socketpair bytes"
wrote 293w 0000000000000004 "pipe2 write"
wrote 293r 0000000000000004 "pipe2 read"
wrote 293c 0000000000000001 "pipe2 bytes"
wrote 51c  0000000000000001 "getsockname family and length"
wrote 55c  0000000000000001 "getsockopt SO_TYPE and length"
wrote 47c  0000000000000001 "recvmsg bytes and zeroed msg_flags"

if grep -aqF "num=0000006E child=e7.abi.probe.0" "$LOG"; then
    bad "getppid: reached the sidecar, expected the kernel-local parent pid"
else
    ok "getppid (110): answered kernel-locally without a sidecar forward"
fi
gp=$(grep -aF "child=e7.abi.probe" "$LOG" \
     | grep -aoE '\|110 [0-9a-f]{16}' | head -1 | awk '{print $2}')
if [ -n "$gp" ] && [ "$gp" != "0000000000000000" ]; then
    ok "getppid returned nonzero parent pid $gp"
else
    bad "getppid: no nonzero '|110 <16 hex>' write excerpt (got '${gp:-none}')"
fi

# The serial is kept on a green run too: it IS the record of what the ten
# rows answered (evidence/linux_abi_rows_probe_boot.log is this file from the
# committed run), not only a failure artifact.
cp "$RAW_LOG" "${E7AR_LOG:-/tmp/linux_abi_rows_probe_boot.log}" 2>/dev/null && \
    echo "boot log kept at ${E7AR_LOG:-/tmp/linux_abi_rows_probe_boot.log}"

echo ""
echo "linux_abi_rows_probe_check: $fails failure(s)"
[ "$fails" -eq 0 ]
