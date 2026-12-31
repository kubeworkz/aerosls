#!/usr/bin/env bash
# linux_exec_probe_check.sh — P1-E live execve probe.
#
# Source checks always run. With a built ISO and QEMU, this boots and checks:
#   E7EX-START       first stage ran and forked
#   E7EX-STAGE-OK    second stage reached its entry and saw argv/envp
#   E7EX-WAIT-OK     parent wait4 returned exit status 7
#   E7DYN-FMAP-OK    the guest ld.so mapped lib.so with file-backed mmap
#   E7DYN-LIB-OK     the guest ld.so loaded lib.so and called lib_answer
#   E7DYN-RUNPATH-OK the guest ld.so found libgnu.so through DT_RUNPATH,
#                    old open(2) and fstat(5)
#   E7DYN-MSEG-OK    the guest ld.so mapped 3+ file-backed PT_LOAD segments
#   E7DYN-GNU-HASH-OK the guest ld.so resolved gnu_answer through DT_GNU_HASH
#   E7DYN-LDSO-OK    the guest ld.so applied relocations and RELRO
#   E7DYN-BIG-OK     the relocated PIE main read its large rodata blob
#   E7DYN-MAIN-OK    the relocated PIE main ran
#   E7DYN-WAIT-OK    the probe reaped the dynamic main with exit status 0
#   E7STD-INTERP-OK  the standard /lib interpreter ran the standard main
#   E7STD-MAIN-OK    the PIE main with PT_INTERP /lib/ld-musl-x86_64.so.1 ran
#   E7STD-WAIT-OK    the probe reaped the standard-layout main with status 0
#   E7EX-OK          probe completed; E7EX-FAIL and E7EX-EXEC-FAIL absent
#
# GUARD-KIND: runtime (needs the built ISO + QEMU + a serial pipe).
set -u
cd "$(dirname "$0")/.." || exit 1
if [ ! -f user/sidecar/src/e7_exec_probe.rs ] || \
   [ ! -f user/sidecar/fixtures/e7_exec_probe.flat ] || \
   [ ! -f user/sidecar/fixtures/e7_exec_stage.elf ]; then
    echo "ABORT: the exec probe sources are not in this tree." >&2
    exit 2
fi

src_fails=0
sok()  { echo "ok:   $1"; }
sbad() { echo "FAIL: $1"; src_fails=$((src_fails + 1)); }

[ -s user/sidecar/fixtures/e7_exec_probe.flat ] \
    && sok "the exec probe flat payload is present" \
    || sbad "user/sidecar/fixtures/e7_exec_probe.flat is missing/empty"
[ -s user/sidecar/fixtures/e7_exec_stage.elf ] \
    && sok "the second-stage ELF is present" \
    || sbad "user/sidecar/fixtures/e7_exec_stage.elf is missing/empty"
grep -qF 'E7EX-STAGE-OK' user/sidecar/fixtures/e7_exec_stage.S 2>/dev/null \
    && sok "the second stage carries its entry marker" \
    || sbad "e7_exec_stage.S no longer carries E7EX-STAGE-OK"
grep -qF 'E7EX-WAIT-OK' user/sidecar/fixtures/e7_exec_probe.S 2>/dev/null \
    && sok "the first stage carries its wait marker" \
    || sbad "e7_exec_probe.S no longer carries E7EX-WAIT-OK"
grep -qF 'O_CLOEXEC' user/sidecar/fixtures/e7_exec_probe.S 2>/dev/null \
    && sok "the first stage opens an O_CLOEXEC descriptor" \
    || sbad "e7_exec_probe.S no longer opens an O_CLOEXEC descriptor"
grep -qF 'E7EX-CLOEXEC-OK' user/sidecar/fixtures/e7_exec_stage.S 2>/dev/null \
    && sok "the second stage checks the O_CLOEXEC descriptor closed" \
    || sbad "e7_exec_stage.S no longer checks the O_CLOEXEC descriptor"
grep -qF 'E7EX-SIG-OK' user/sidecar/fixtures/e7_exec_stage.S 2>/dev/null \
    && sok "the second stage checks the signal handler cleared" \
    || sbad "e7_exec_stage.S no longer checks the cleared signal handler"
grep -qF 'E7EX-IGN-OK' user/sidecar/fixtures/e7_exec_stage.S 2>/dev/null \
    && sok "the second stage checks SIG_IGN survives exec" \
    || sbad "e7_exec_stage.S no longer checks SIG_IGN survival"
grep -qF 'E7EX-MASK-OK' user/sidecar/fixtures/e7_exec_stage.S 2>/dev/null \
    && sok "the second stage checks the signal mask survives exec" \
    || sbad "e7_exec_stage.S no longer checks signal mask survival"
grep -qF 'E7EX-PEND-OK' user/sidecar/fixtures/e7_exec_stage.S 2>/dev/null \
    && sok "the second stage checks pending signals survive exec" \
    || sbad "e7_exec_stage.S no longer checks pending signal survival"
grep -qF 'E7EX-BADEXEC-OK' user/sidecar/fixtures/e7_exec_probe.S 2>/dev/null \
    && sok "the first stage checks a failed execve leaves state unchanged" \
    || sbad "e7_exec_probe.S no longer checks the failed execve path"
grep -qF 'E7VF-EXEC-CHILD' user/sidecar/fixtures/e7_exec_probe.S 2>/dev/null \
    && sok "the first stage checks vfork parent suspension through exec" \
    || sbad "e7_exec_probe.S no longer checks vfork through exec"
grep -qF 'E7VF-BADEXEC-CHILD' user/sidecar/fixtures/e7_exec_probe.S 2>/dev/null \
    && sok "the vfork child checks a failed execve does not wake the parent" \
    || sbad "e7_exec_probe.S no longer checks the vfork failed execve path"
grep -qF 'E7VF-BADEXEC-EXIT-CHILD' user/sidecar/fixtures/e7_exec_probe.S 2>/dev/null \
    && sok "the vfork exit child checks a failed execve does not wake the parent" \
    || sbad "e7_exec_probe.S no longer checks the vfork failed execve exit path"
grep -qF 'E7VF-EXIT-CHILD' user/sidecar/fixtures/e7_exec_probe.S 2>/dev/null \
    && sok "the first stage checks vfork parent suspension through exit" \
    || sbad "e7_exec_probe.S no longer checks vfork through exit"
grep -qF 'E7VF-SHARED-EXEC-CHILD' user/sidecar/fixtures/e7_exec_probe.S 2>/dev/null \
    && sok "the vfork exec child checks the shared-address-space write" \
    || sbad "e7_exec_probe.S no longer checks vfork shared writes through exec"
grep -qF 'E7VF-SHARED-EXIT-OK' user/sidecar/fixtures/e7_exec_probe.S 2>/dev/null \
    && sok "the vfork exit parent checks the shared-address-space write" \
    || sbad "e7_exec_probe.S no longer checks vfork shared writes through exit"
grep -qF 'linux_group_cr3_shared_by_other' kernel/linux_thread.c kernel/process.c \
    && sok "vfork shares one cr3 until exec or exit and frees it once" \
    || sbad "the shared-cr3 helper is missing from kernel/linux_thread.c or kernel/process.c"
grep -qF 'E7CHLD-HANDLER' user/sidecar/fixtures/e7_exec_probe.S 2>/dev/null \
    && sok "the fixture carries an async SIGCHLD handler marker" \
    || sbad "e7_exec_probe.S no longer checks async SIGCHLD delivery"
grep -qF 'LINUX_SIGFRAME_REPLY_STATUS' kernel/linux_abi.h kernel/chan.c user/sidecar/src/linux.rs \
    && sok "the sidecar-initiated signal-frame reply is wired in kernel and sidecar" \
    || sbad "LINUX_SIGFRAME_REPLY_STATUS is missing from kernel or sidecar"
grep -qF 'E7CHLD-FUTEX-HANDLER' user/sidecar/fixtures/e7_exec_probe.S 2>/dev/null \
    && sok "the fixture carries a futex-blocked SIGCHLD handler marker" \
    || sbad "e7_exec_probe.S no longer checks futex SIGCHLD delivery"
grep -qF 'E7LOOP-CHILD' user/sidecar/fixtures/e7_exec_probe.S 2>/dev/null \
    && sok "the fixture carries a sh-shaped fork/exec/wait loop child marker" \
    || sbad "e7_exec_probe.S no longer checks the fork/exec/wait loop"
grep -qF 'E7LOOP-WAIT-OK' user/sidecar/fixtures/e7_exec_probe.S 2>/dev/null \
    && sok "the fixture carries a sh-shaped fork/exec/wait loop reap marker" \
    || sbad "e7_exec_probe.S no longer checks the loop reap path"
grep -qF 'E7LOOP-OK' user/sidecar/fixtures/e7_exec_probe.S 2>/dev/null \
    && sok "the fixture carries the sh-shaped loop completion marker" \
    || sbad "e7_exec_probe.S no longer checks loop completion"
grep -qF 'E7COW-CHILD-OK' user/sidecar/fixtures/e7_exec_probe.S 2>/dev/null \
    && grep -qF 'E7COW-PARENT-OK' user/sidecar/fixtures/e7_exec_probe.S 2>/dev/null \
    && sok "the fixture carries the COW parent-write/child-view markers" \
    || sbad "e7_exec_probe.S no longer checks COW parent/child isolation"
grep -qF 'E7COW-UNMAP-CHILD' user/sidecar/fixtures/e7_exec_probe.S 2>/dev/null \
    && grep -qF 'E7COW-UNMAP-PARENT-OK' user/sidecar/fixtures/e7_exec_probe.S 2>/dev/null \
    && sok "the fixture carries the COW child-unmap/exit markers" \
    || sbad "e7_exec_probe.S no longer checks COW child unmap and exit"
grep -qF 'E7COW-STRESS-CHILD' user/sidecar/fixtures/e7_exec_probe.S 2>/dev/null \
    && grep -qF 'E7COW-STRESS-PARENT-OK' user/sidecar/fixtures/e7_exec_probe.S 2>/dev/null \
    && sok "the fixture carries the COW heap stress markers" \
    || sbad "e7_exec_probe.S no longer checks COW heap stress"
cow_put_uses=$(grep -cF 'frame_pool_cow_put(' kernel/syscall_dispatch.c)
if [ "$cow_put_uses" -ge 4 ] && \
   grep -qF 'frame_pool_cow_put(' arch/x86/user_paging.c && \
   grep -qF 'frame_pool_cow_put(' kernel/frame_pool.c; then
    sok "munmap, brk, MAP_FIXED and teardown release COW leaves through frame_pool_cow_put"
else
    sbad "a user-leaf free path does not release COW-shared frames through frame_pool_cow_put"
fi
grep -qF 'USER_PTE_COW' arch/x86/user_paging.h arch/x86/user_paging.c \
    && grep -qF 'user_cow_handle_fault' arch/x86/user_paging.c kernel/stubs.c \
    && grep -qF 'frame_pool_cow_share' arch/x86/user_paging.c kernel/frame_pool.c \
    && grep -qF 'LAB_PTE_COW' kernel/linux_abi.c \
    && sok "fork uses COW leaves with a write-fault break path" \
    || sbad "the COW page-sharing path is missing"
grep -qF 'SYS_SLS_LINUX_SIG_FUTEX' kernel/process.h kernel/process.c kernel/syscall_dispatch.c user/proto/src/kabi.rs \
    && sok "the futex SIGCHLD wake syscall is wired in kernel and proto" \
    || sbad "SYS_SLS_LINUX_SIG_FUTEX is missing from kernel or proto"
grep -qF 'LINUX_EXEC_COMMIT_TAG' kernel/linux_abi.h kernel/chan.c user/sidecar/src/linux.rs \
    && sok "exec cleanup is gated on the kernel commit tag" \
    || sbad "the kernel commit tag for exec cleanup is missing"
grep -qF 'SYS_LINUX_VFORK_RESUME' kernel/linux_abi.h kernel/process.c kernel/syscall_dispatch.c \
    && sok "vfork parent suspension uses its kernel park state" \
    || sbad "the vfork parent park state is missing"
grep -qF 'pub mod e7_exec_probe;' user/sidecar/src/lib.rs \
    && sok "the sidecar declares the exec-probe module" \
    || sbad "user/sidecar/src/lib.rs does not declare e7_exec_probe"
grep -qF 'crate::e7_exec_probe::stage' user/sidecar/src/entry.rs \
    && sok "the sidecar stages the second-stage ELF" \
    || sbad "entry.rs no longer stages e7_exec_probe"
grep -qF 'crate::e7_exec_probe::spawn' user/sidecar/src/entry.rs \
    && sok "the sidecar boot spawns the exec probe through the real create" \
    || sbad "entry.rs no longer spawns e7_exec_probe"
grep -qF 'LINUX_EXECVE' kernel/linux_abi.c user/sidecar/src/linux.rs \
    && sok "execve is wired in kernel and sidecar" \
    || sbad "execve is no longer named in both kernel and sidecar"
for m in E7DYN-FMAP-OK E7DYN-LIB-OK E7DYN-LDSO-OK E7DYN-RUNPATH-OK E7DYN-MSEG-OK E7DYN-GNU-HASH-OK E7DYN-SYS-OK E7DYN-BIG-OK E7DYN-MAIN-OK E7STD-INTERP-OK E7STD-MAIN-OK; do
    case "$m" in
        E7DYN-LIB-OK) f=user/sidecar/fixtures/e7_dyn_lib.c ;;
        E7DYN-SYS-OK|E7DYN-BIG-OK|E7DYN-MAIN-OK) f=user/sidecar/fixtures/e7_dyn_main.c ;;
        E7STD-INTERP-OK|E7STD-MAIN-OK) f=user/sidecar/fixtures/e7_std_main.c ;;
        *) f=user/sidecar/fixtures/e7_dyn_ldso.c ;;
    esac
    grep -qF "$m" "$f" 2>/dev/null \
        && sok "the M2 fixture carries $m" \
        || sbad "$f no longer carries $m"
done
grep -qF 'E7DYN-WAIT-OK' user/sidecar/fixtures/e7_exec_probe.S 2>/dev/null \
    && sok "the probe carries the dynamic exec/wait marker" \
    || sbad "e7_exec_probe.S no longer carries E7DYN-WAIT-OK"
grep -qF 'E7STD-WAIT-OK' user/sidecar/fixtures/e7_exec_probe.S 2>/dev/null \
    && sok "the probe carries the standard-layout exec/wait marker" \
    || sbad "e7_exec_probe.S no longer carries E7STD-WAIT-OK"
grep -qF '"/lib/ld-musl-x86_64.so.1"' user/sidecar/src/e7_exec_probe.rs \
    && grep -qF -- '--dynamic-linker=/lib/ld-musl-x86_64.so.1' user/sidecar/fixtures/build_dyn_probe.sh \
    && grep -aqF '/lib/ld-musl-x86_64.so.1' user/sidecar/fixtures/e7_std_main.elf \
    && grep -qF 'mount_ramfs("/lib")' user/sidecar/src/boot.rs \
    && grep -qF 'add_dir("/lib"' user/bootimage/src/rootfs.rs \
    && sok "the standard /lib interpreter path is staged, writable, built and in the fixture ELF" \
    || sbad "the standard /lib interpreter staging is incomplete"
for f in user/sidecar/fixtures/e7_dyn_main.elf user/sidecar/fixtures/e7_dyn_ldso.elf \
         user/sidecar/fixtures/e7_dyn_lib.elf user/sidecar/fixtures/e7_dyn_libgnu.elf \
         user/sidecar/fixtures/e7_std_main.elf; do
    [ -s "$f" ] && sok "the M2 fixture $f is present" \
        || sbad "$f is missing/empty"
done
[ "$(wc -c < user/sidecar/fixtures/e7_dyn_main.elf)" -gt 4096 ] \
    && sok "the dynamic main fixture is larger than the old inline exec cap" \
    || sbad "e7_dyn_main.elf is still small enough to hide the arena path"
grep -qF 'sys6(2,' user/sidecar/fixtures/e7_dyn_ldso.c \
    && grep -qF 'sys6(5,' user/sidecar/fixtures/e7_dyn_ldso.c \
    && grep -qF '0x6ffffef5' user/sidecar/fixtures/e7_dyn_ldso.c \
    && grep -qF 'm_runpath' user/sidecar/fixtures/e7_dyn_ldso.c \
    && sok "the guest loader covers old open, fstat, RUNPATH and GNU hash" \
    || sbad "the guest loader misses old open, fstat, RUNPATH or GNU hash"
grep -qF -- '--hash-style=gnu' user/sidecar/fixtures/build_dyn_probe.sh \
    && grep -qF -- '--enable-new-dtags' user/sidecar/fixtures/build_dyn_probe.sh \
    && grep -qF 'separate-code' user/sidecar/fixtures/build_dyn_probe.sh \
    && grep -qF 'e7_dyn_libgnu.c' user/sidecar/fixtures/build_dyn_probe.sh \
    && sok "the fixture build covers GNU hash, RUNPATH and separate-code segments" \
    || sbad "the fixture build misses GNU hash, RUNPATH or separate-code segments"
grep -qF '0x12,fd' user/sidecar/fixtures/e7_dyn_ldso.c \
    && grep -qF 'stage_mmap_file' user/sidecar/src/linux.rs \
    && grep -qF 'LINUX_MMAP_FILE_CAP' kernel/linux_abi.h user/sidecar/src/linux.rs \
    && sok "file-backed private mmap staging is wired in fixture, sidecar and ABI" \
    || sbad "file-backed mmap staging is missing from fixture, sidecar or ABI"
grep -qF 'LINUX_STAGE_DESC_MAGIC' kernel/linux_abi.h kernel/linux_abi.c user/sidecar/src/linux.rs \
    && grep -qF 'LINUX_STAGE_RELEASE_TAG' kernel/linux_abi.h kernel/chan.c user/sidecar/src/linux.rs \
    && sok "the staged-image descriptor and release tag span kernel and sidecar" \
    || sbad "the stage descriptor or release tag is missing from kernel or sidecar"
grep -qF 'LINUX_EXEC_IMAGE_CAP 1048576u' kernel/linux_abi.h \
    && grep -qF 'LINUX_EXEC_IMAGE_CAP: usize = 1048576' user/sidecar/src/linux.rs \
    && grep -qF 'LINUX_EXEC_FILE_MAX: usize = 1048576' user/sidecar/src/linux.rs \
    && sok "the exec image and read-buffer caps are 1 MiB at both ends" \
    || sbad "the exec image cap is not 1 MiB at both ends"
grep -qF 'int elf64_map_image(' kernel/elf64_load.h \
    && grep -qF 'elf64_map_image(' kernel/elf64_load.c kernel/process.c \
    && grep -qF 'ELF_EXEC_IMAGE_HDR_BYTES' kernel/elf64_load.h user/sidecar/src/linux.rs \
    && sok "the exec image container spans kernel mapper and sidecar" \
    || sbad "elf64_map_image or the exec container constant is missing"
for n in LINUX_SCHED_GETAFFINITY LINUX_NEWFSTATAT LINUX_READLINKAT LINUX_PRLIMIT64 LINUX_RSEQ; do
    grep -qF "$n" kernel/linux_abi.h kernel/linux_abi.c user/sidecar/src/linux.rs \
        && sok "$n is wired in kernel and sidecar" \
        || sbad "$n is missing from kernel or sidecar"
done

[ "$src_fails" -eq 0 ] || { echo "linux_exec_probe_check: $src_fails source failure(s)"; exit 1; }

. tests/live_iso.inc || {
    echo "ABORT: tests/live_iso.inc missing — cannot refresh sls_operating_system.iso." >&2
    exit 2
}
ensure_fresh_iso "$(pwd)"
_iso_rc=$?
[ "$_iso_rc" -eq 0 ] || exit "$_iso_rc"
command -v qemu-system-x86_64 >/dev/null 2>&1 || {
    echo "ABORT: qemu-system-x86_64 not found." >&2
    exit 2
}

W="$(mktemp -d)"
SER="$W/serial"
IMG="$W/disk.img"
LOG="$W/boot.log"
qemu-img create -f raw "$IMG" 10G >/dev/null 2>&1
truncate -s 10G "$IMG"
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
for _ in $(seq 1 600); do
    # Wait for the raw guest line, not just the sidecar's write-ok excerpt:
    # the excerpt appears before exit_group, but the console pump can flush
    # the guest's own E7EX-OK line after TORE.  Stopping on the excerpt left
    # marker_lines('E7EX-OK') empty and broke the ordering checks.
    if tr -d '\r' < "$LOG" 2>/dev/null | grep -aqFx 'E7EX-OK'; then saw=1; break; fi
    if ! kill -0 "$QPID" 2>/dev/null; then break; fi
    sleep 1
done
# Wait briefly for the exiting probe's address-space teardown line.
# Anchor on the first E7EX-OK line (the sidecar write-ok log, which
# precedes exit_group); the raw console echo can flush after TORE.
for _ in $(seq 1 10); do
    l8w=$(grep -anF 'E7EX-OK' "$LOG" 2>/dev/null | head -n1 | cut -d: -f1)
    if [ -n "$l8w" ] && sed -n "$((l8w + 1)),\$p" "$LOG" 2>/dev/null | \
       tr -d '\r' | grep -aoE 'destroyed: [0-9]+' | sed 's/destroyed: //' | \
       awk '$1 >= 24 { found = 1 } END { exit !found }'; then
        break
    fi
    sleep 1
done
# Strip stray NUL bytes from serial output before marker checks.
CLEAN="$W/boot.clean.log"
tr -d '\000' < "$LOG" > "$CLEAN"
LOG="$CLEAN"

fails=0
ok()  { echo "ok:   $1"; }
bad() { echo "FAIL: $1"; fails=$((fails + 1)); }
line_of() { grep -anF -- "$1" "$LOG" | head -n1 | cut -d: -f1; }
marker_lines() { tr -d '\r' < "$LOG" | grep -anFx -- "$1" | cut -d: -f1; }
resume_line() { grep -anF 'vfork resume:' "$LOG" | grep -F -- "$1" | head -n1 | cut -d: -f1; }

[ "$saw" -eq 1 ] || {
    echo "FAIL: the exec probe did not reach E7EX-OK in 600s"
    qemu_err
    tail -50 "$LOG" 2>/dev/null | sed 's/^/      /'
    cp "$LOG" "${E7EX_LOG:-/tmp/linux_exec_probe_boot.log}" 2>/dev/null && \
        echo "      boot log kept at ${E7EX_LOG:-/tmp/linux_exec_probe_boot.log}"
    exit 1
}

grep -aqF 'E7EX-START' "$LOG" && ok "the first stage printed its start marker" || bad "E7EX-START is missing"
grep -aqF 'E7EX-STAGE-OK' "$LOG" && ok "the second-stage ELF reached its entry with argv/envp intact" || bad "E7EX-STAGE-OK is missing"
grep -aqF 'E7EX-CLOEXEC-OK' "$LOG" && ok "the O_CLOEXEC descriptor was closed on exec" || bad "E7EX-CLOEXEC-OK is missing"
grep -aqF 'E7EX-SIG-OK' "$LOG" && ok "the caught SIGUSR1 handler was cleared on exec" || bad "E7EX-SIG-OK is missing"
grep -aqF 'E7EX-IGN-OK' "$LOG" && ok "the ignored SIGUSR2 disposition survived exec" || bad "E7EX-IGN-OK is missing"
grep -aqF 'E7EX-MASK-OK' "$LOG" && ok "the blocked signal mask survived exec" || bad "E7EX-MASK-OK is missing"
grep -aqF 'E7EX-PEND-OK' "$LOG" && ok "the pending signal survived exec" || bad "E7EX-PEND-OK is missing"
grep -aqF 'E7EX-BADEXEC-OK' "$LOG" && ok "a failed execve left descriptors and signal state unchanged" || bad "E7EX-BADEXEC-OK is missing"
grep -aqF 'E7VF-EXEC-CHILD' "$LOG" && ok "the vfork exec child printed before exec" || bad "E7VF-EXEC-CHILD is missing"
grep -aqF 'E7VF-BADEXEC-CHILD' "$LOG" && ok "the vfork child survived a failed execve" || bad "E7VF-BADEXEC-CHILD is missing"
grep -aqF 'E7VF-BADEXEC-EXIT-CHILD' "$LOG" && ok "the vfork exit child survived a failed execve" || bad "E7VF-BADEXEC-EXIT-CHILD is missing"
grep -aqF 'E7VF-EXEC-PARENT' "$LOG" && ok "the vfork exec parent resumed" || bad "E7VF-EXEC-PARENT is missing"
grep -aqF 'E7VF-EXEC-WAIT-OK' "$LOG" && ok "the vfork exec parent reaped status 7" || bad "E7VF-EXEC-WAIT-OK is missing"
grep -aqF 'E7VF-EXIT-CHILD' "$LOG" && ok "the vfork exit child printed before exit" || bad "E7VF-EXIT-CHILD is missing"
grep -aqF 'E7VF-EXIT-PARENT' "$LOG" && ok "the vfork exit parent resumed" || bad "E7VF-EXIT-PARENT is missing"
grep -aqF 'E7VF-EXIT-WAIT-OK' "$LOG" && ok "the vfork exit parent reaped status 11" || bad "E7VF-EXIT-WAIT-OK is missing"
grep -aqF 'E7VF-SHARED-EXEC-CHILD' "$LOG" && ok "the vfork exec child saw the parent sentinel and wrote the shared stack" || bad "E7VF-SHARED-EXEC-CHILD is missing"
grep -aqF 'E7VF-SHARED-EXEC-OK' "$LOG" && ok "the vfork exec parent saw the child's shared write after resume" || bad "E7VF-SHARED-EXEC-OK is missing"
grep -aqF 'E7VF-SHARED-EXIT-CHILD' "$LOG" && ok "the vfork exit child saw the parent sentinel and wrote the shared stack" || bad "E7VF-SHARED-EXIT-CHILD is missing"
grep -aqF 'E7VF-SHARED-EXIT-OK' "$LOG" && ok "the vfork exit parent saw the child's shared write after resume" || bad "E7VF-SHARED-EXIT-OK is missing"
lexec=$(line_of 'E7VF-EXEC-CHILD')
lbadexec=$(line_of 'E7VF-BADEXEC-CHILD')
rexec=$(resume_line 'after exec')
pexec=$(line_of 'E7VF-EXEC-PARENT')
if [ -n "$lexec" ] && [ -n "$lbadexec" ] && [ -n "$rexec" ] && [ -n "$pexec" ] && \
   [ "$lexec" -lt "$lbadexec" ] && [ "$lbadexec" -lt "$rexec" ] && \
   [ "$rexec" -lt "$pexec" ]; then
    ok "the vfork parent stayed blocked until the child's successful exec"
else
    bad "vfork parent was not suspended until exec (child=$lexec badexec=$lbadexec resume=$rexec parent=$pexec)"
fi
ls_exec_child=$(line_of 'E7VF-SHARED-EXEC-CHILD')
ls_exec_ok=$(line_of 'E7VF-SHARED-EXEC-OK')
if [ -n "$ls_exec_child" ] && [ -n "$ls_exec_ok" ] && \
   [ "$ls_exec_child" -lt "$rexec" ] && [ "$rexec" -lt "$ls_exec_ok" ] && \
   [ "$ls_exec_ok" -lt "$pexec" ]; then
    ok "the vfork exec shared write happened before exec and was seen by the parent after resume"
else
    bad "vfork exec shared-write ordering wrong (child=$ls_exec_child resume=$rexec ok=$ls_exec_ok parent=$pexec)"
fi
lexit=$(line_of 'E7VF-EXIT-CHILD')
lbadexit=$(line_of 'E7VF-BADEXEC-EXIT-CHILD')
rexit=$(resume_line 'after exit')
pexit=$(line_of 'E7VF-EXIT-PARENT')
if [ -n "$lexit" ] && [ -n "$lbadexit" ] && [ -n "$rexit" ] && [ -n "$pexit" ] && \
   [ "$lexit" -lt "$lbadexit" ] && [ "$lbadexit" -lt "$rexit" ] && \
   [ "$rexit" -lt "$pexit" ]; then
    ok "the vfork parent stayed blocked until the child exit"
else
    bad "vfork parent was not suspended until exit (child=$lexit badexec=$lbadexit resume=$rexit parent=$pexit)"
fi
ls_exit_child=$(line_of 'E7VF-SHARED-EXIT-CHILD')
ls_exit_ok=$(line_of 'E7VF-SHARED-EXIT-OK')
if [ -n "$ls_exit_child" ] && [ -n "$ls_exit_ok" ] && \
   [ "$ls_exit_child" -lt "$rexit" ] && [ "$rexit" -lt "$ls_exit_ok" ] && \
   [ "$ls_exit_ok" -lt "$pexit" ]; then
    ok "the vfork exit shared write happened before exit and was seen by the parent after resume"
else
    bad "vfork exit shared-write ordering wrong (child=$ls_exit_child resume=$rexit ok=$ls_exit_ok parent=$pexit)"
fi
grep -aqF 'E7CHLD-CHILD' "$LOG" && ok "the SIGCHLD child printed before exiting" || bad "E7CHLD-CHILD is missing"
grep -aqF 'E7CHLD-HANDLER' "$LOG" && ok "the SIGCHLD handler ran while the parent was parked" || bad "E7CHLD-HANDLER is missing"
grep -aqF 'E7CHLD-RESUME' "$LOG" && ok "the parent resumed after the SIGCHLD handler returned" || bad "E7CHLD-RESUME is missing"
grep -aqF 'E7CHLD-WAIT-OK' "$LOG" && ok "the parent reaped the child after the handler ran" || bad "E7CHLD-WAIT-OK is missing"
lcchild=$(line_of 'E7CHLD-CHILD')
lchld=$(line_of 'E7CHLD-HANDLER')
lchres=$(line_of 'E7CHLD-RESUME')
lchwait=$(line_of 'E7CHLD-WAIT-OK')
if [ -n "$lcchild" ] && [ -n "$lchld" ] && [ -n "$lchres" ] && [ -n "$lchwait" ] && \
   [ "$lcchild" -lt "$lchld" ] && [ "$lchld" -lt "$lchres" ] && \
   [ "$lchres" -lt "$lchwait" ]; then
    ok "the SIGCHLD handler ran after the child exit and before the parent resumed"
else
    bad "SIGCHLD handler ordering wrong (child=$lcchild handler=$lchld resume=$lchres wait=$lchwait)"
fi
grep -aqF 'E7CHLD-FUTEX-CHILD' "$LOG" && ok "the futex SIGCHLD child printed before exiting" || bad "E7CHLD-FUTEX-CHILD is missing"
grep -aqF 'E7CHLD-FUTEX-HANDLER' "$LOG" && ok "the futex-blocked parent ran the SIGCHLD handler" || bad "E7CHLD-FUTEX-HANDLER is missing"
grep -aqF 'E7CHLD-FUTEX-RESUME' "$LOG" && ok "the futex-blocked parent resumed after the handler returned" || bad "E7CHLD-FUTEX-RESUME is missing"
grep -aqF 'E7CHLD-FUTEX-WAIT-OK' "$LOG" && ok "the futex-blocked parent reaped the child after the handler ran" || bad "E7CHLD-FUTEX-WAIT-OK is missing"
lfchild=$(line_of 'E7CHLD-FUTEX-CHILD')
lfhld=$(line_of 'E7CHLD-FUTEX-HANDLER')
lfres=$(line_of 'E7CHLD-FUTEX-RESUME')
lfwait=$(line_of 'E7CHLD-FUTEX-WAIT-OK')
if [ -n "$lfchild" ] && [ -n "$lfhld" ] && [ -n "$lfres" ] && [ -n "$lfwait" ] && \
   [ "$lfchild" -lt "$lfhld" ] && [ "$lfhld" -lt "$lfres" ] && \
   [ "$lfres" -lt "$lfwait" ]; then
    ok "the futex SIGCHLD handler ran after the child exit and before the parent resumed"
else
    bad "futex SIGCHLD handler ordering wrong (child=$lfchild handler=$lfhld resume=$lfres wait=$lfwait)"
fi
grep -aqF 'E7LOOP-CHILD' "$LOG" && ok "the sh-shaped loop child printed" || bad "E7LOOP-CHILD is missing"
grep -aqF 'E7LOOP-WAIT-OK' "$LOG" && ok "the sh-shaped loop parent reaped a child" || bad "E7LOOP-WAIT-OK is missing"
grep -aqF 'E7LOOP-OK' "$LOG" && ok "the sh-shaped loop completed all iterations" || bad "E7LOOP-OK is missing"
nloopchild=$(marker_lines 'E7LOOP-CHILD' | wc -l | tr -d ' ')
nloopwait=$(marker_lines 'E7LOOP-WAIT-OK' | wc -l | tr -d ' ')
if [ "$nloopchild" -eq 3 ] && [ "$nloopwait" -eq 3 ]; then
    ok "the sh-shaped loop spawned and reaped 3 children"
else
    bad "sh-shaped loop count wrong (children=$nloopchild waits=$nloopwait)"
fi
loop_lines=$(marker_lines 'E7LOOP-CHILD' | tr '\n' ' ')
l1=$(marker_lines 'E7LOOP-CHILD' | sed -n '1p')
l2=$(marker_lines 'E7LOOP-WAIT-OK' | sed -n '1p')
l3=$(marker_lines 'E7LOOP-CHILD' | sed -n '2p')
l4=$(marker_lines 'E7LOOP-WAIT-OK' | sed -n '2p')
l5=$(marker_lines 'E7LOOP-CHILD' | sed -n '3p')
l6=$(marker_lines 'E7LOOP-WAIT-OK' | sed -n '3p')
l7=$(marker_lines 'E7LOOP-OK' | sed -n '1p')
l8=$(marker_lines 'E7EX-OK' | sed -n '1p')
if [ -n "$l1" ] && [ -n "$l2" ] && [ -n "$l3" ] && [ -n "$l4" ] && \
   [ -n "$l5" ] && [ -n "$l6" ] && [ -n "$l7" ] && [ -n "$l8" ] && \
   [ "$l1" -lt "$l2" ] && [ "$l2" -lt "$l3" ] && \
   [ "$l3" -lt "$l4" ] && [ "$l4" -lt "$l5" ] && \
   [ "$l5" -lt "$l6" ] && [ "$l6" -lt "$l7" ] && [ "$l7" -lt "$l8" ]; then
    ok "the sh-shaped loop ran its 3 children one at a time in order"
else
    bad "sh-shaped loop ordering wrong ($loop_lines ok=$l7 end=$l8)"
fi
grep -aqF 'E7COW-CHILD-OK' "$LOG" && ok "the fork child kept the pre-fork view after the parent wrote" || bad "E7COW-CHILD-OK is missing"
grep -aqF 'E7COW-PARENT-OK' "$LOG" && ok "the fork parent kept its write after the child wrote" || bad "E7COW-PARENT-OK is missing"
lcowc=$(marker_lines 'E7COW-CHILD-OK' | sed -n '1p')
lcowp=$(marker_lines 'E7COW-PARENT-OK' | sed -n '1p')
if [ -n "$l7" ] && [ -n "$l8" ] && [ -n "$lcowc" ] && [ -n "$lcowp" ] && \
   [ "$l7" -lt "$lcowc" ] && [ "$lcowc" -lt "$lcowp" ] && [ "$lcowp" -lt "$l8" ]; then
    ok "the COW child and parent markers ran in order before E7EX-OK"
else
    bad "COW marker ordering wrong (loop=$l7 child=$lcowc parent=$lcowp end=$l8)"
fi
grep -aqF 'E7COW-UNMAP-CHILD' "$LOG" && ok "the fork child unmapped its shared page and printed its marker" || bad "E7COW-UNMAP-CHILD is missing"
grep -aqF 'E7COW-UNMAP-PARENT-OK' "$LOG" && ok "the parent kept its page and stack after the child unmapped and exited" || bad "E7COW-UNMAP-PARENT-OK is missing"
lcowuc=$(marker_lines 'E7COW-UNMAP-CHILD' | sed -n '1p')
lcowup=$(marker_lines 'E7COW-UNMAP-PARENT-OK' | sed -n '1p')
if [ -n "$lcowp" ] && [ -n "$lcowuc" ] && [ -n "$lcowup" ] && [ -n "$l8" ] && \
   [ "$lcowp" -lt "$lcowuc" ] && [ "$lcowuc" -lt "$lcowup" ] && [ "$lcowup" -lt "$l8" ]; then
    ok "the COW unmap child and parent markers ran in order before E7EX-OK"
else
    bad "COW unmap marker ordering wrong (cow=$lcowp unmapc=$lcowuc unmapp=$lcowup end=$l8)"
fi
grep -aqF 'E7COW-STRESS-CHILD' "$LOG" && ok "the heap stress child printed its marker" || bad "E7COW-STRESS-CHILD is missing"
grep -aqF 'E7COW-STRESS-PARENT-OK' "$LOG" && ok "the heap stress parent verified all 15 pages and kept writing" || bad "E7COW-STRESS-PARENT-OK is missing"
nstress=$(marker_lines 'E7COW-STRESS-CHILD' | wc -l | tr -d ' ')
if [ "$nstress" -eq 4 ]; then
    ok "the COW heap stress ran 4 fork/exit/write cycles"
else
    bad "COW heap stress child count wrong (children=$nstress)"
fi
lsc1=$(marker_lines 'E7COW-STRESS-CHILD' | sed -n '1p')
lsp=$(marker_lines 'E7COW-STRESS-PARENT-OK' | sed -n '1p')
if [ -n "$lcowup" ] && [ -n "$lsc1" ] && [ -n "$lsp" ] && [ -n "$l8" ] && \
   [ "$lcowup" -lt "$lsc1" ] && [ "$lsc1" -lt "$lsp" ] && [ "$lsp" -lt "$l8" ]; then
    ok "the COW heap stress ran after unmap and before E7EX-OK"
else
    bad "COW heap stress ordering wrong (unmap=$lcowup child=$lsc1 parent=$lsp end=$l8)"
fi
stress_small=0
if [ -n "$lsc1" ] && [ -n "$lsp" ]; then
    for n in $(sed -n "${lsc1},${lsp}p" "$LOG" | tr -d '\r' | \
               grep -aoE '\[TORE\] address space 0x[0-9a-f]+ destroyed: [0-9]+' | \
               sed 's/.*destroyed: //'); do
        if [ "$n" -gt 0 ] && [ "$n" -lt 15 ]; then
            stress_small=$((stress_small + 1))
        fi
    done
fi
if [ "$stress_small" -ge 4 ]; then
    ok "each stress child freed only its page tables, not the 15 shared heap frames"
else
    bad "stress child teardown freed shared heap frames or did not run (small TORE lines=$stress_small)"
fi
parent_tore_max=0
l8t=$(grep -anF '|E7EX-OK.|' "$LOG" 2>/dev/null | head -n1 | cut -d: -f1)
[ -n "$l8t" ] || l8t=$(grep -anF 'E7EX-OK' "$LOG" 2>/dev/null | head -n1 | cut -d: -f1)
if [ -n "$l8t" ]; then
    for n in $(sed -n "$((l8t + 1)),\$p" "$LOG" | tr -d '\r' | \
               grep -aoE '\[TORE\] address space 0x[0-9a-f]+ destroyed: [0-9]+' | \
               sed 's/.*destroyed: //'); do
        if [ "$n" -gt "$parent_tore_max" ]; then parent_tore_max=$n; fi
    done
fi
if [ "$parent_tore_max" -ge 24 ]; then
    ok "parent teardown freed the stress heap and other frames (max freed=$parent_tore_max)"
else
    bad "parent teardown frame count too small (max freed=$parent_tore_max) — shared heap frames leaked"
fi
grep -aqF 'E7EX-WAIT-OK' "$LOG" && ok "wait4 reported exit status 7" || bad "E7EX-WAIT-OK is missing"
grep -aqF 'E7DYN-FMAP-OK' "$LOG" && ok "the guest ld.so mapped lib.so PT_LOAD segments from the file" || bad "E7DYN-FMAP-OK is missing"
grep -aqF 'E7DYN-LIB-OK' "$LOG" && ok "the guest ld.so loaded lib.so and called lib_answer" || bad "E7DYN-LIB-OK is missing"
grep -aqF 'E7DYN-RUNPATH-OK' "$LOG" && ok "the guest ld.so found libgnu.so through DT_RUNPATH, old open(2) and fstat(5)" || bad "E7DYN-RUNPATH-OK is missing"
grep -aqF 'E7DYN-MSEG-OK' "$LOG" && ok "the guest ld.so mapped three or more file-backed PT_LOAD segments" || bad "E7DYN-MSEG-OK is missing"
grep -aqF 'E7DYN-GNU-HASH-OK' "$LOG" && ok "the guest ld.so resolved gnu_answer through DT_GNU_HASH" || bad "E7DYN-GNU-HASH-OK is missing"
grep -aqF 'E7DYN-LDSO-OK' "$LOG" && ok "the guest ld.so relocated the main image and printed its marker" || bad "E7DYN-LDSO-OK is missing"
grep -aqF 'E7DYN-SYS-OK' "$LOG" && ok "the dynamic main passed the M2 syscall checks" || bad "E7DYN-SYS-OK is missing"
grep -aqF 'E7DYN-BIG-OK' "$LOG" && ok "the dynamic main read its large rodata blob from the staged exec image" || bad "E7DYN-BIG-OK is missing"
grep -aqF 'E7DYN-MAIN-OK' "$LOG" && ok "the relocated PIE main ran and read its relocated pointer" || bad "E7DYN-MAIN-OK is missing"
grep -aqF 'E7DYN-WAIT-OK' "$LOG" && ok "the probe reaped the dynamic main with exit status 0" || bad "E7DYN-WAIT-OK is missing"
if grep -aqF 'E7DYN-EXEC-FAIL' "$LOG"; then bad "the dynamic child reported E7DYN-EXEC-FAIL"; else ok "no E7DYN-EXEC-FAIL marker"; fi
grep -aqF 'E7STD-INTERP-OK' "$LOG" && ok "the standard /lib interpreter ran the standard main" || bad "E7STD-INTERP-OK is missing"
grep -aqF 'E7STD-MAIN-OK' "$LOG" && ok "the PIE main with PT_INTERP /lib/ld-musl-x86_64.so.1 ran" || bad "E7STD-MAIN-OK is missing"
grep -aqF 'E7STD-WAIT-OK' "$LOG" && ok "the probe reaped the standard-layout main with exit status 0" || bad "E7STD-WAIT-OK is missing"
if grep -aqF 'E7STD-EXEC-FAIL' "$LOG"; then bad "the standard-layout child reported E7STD-EXEC-FAIL"; else ok "no E7STD-EXEC-FAIL marker"; fi
l_fmap=$(marker_lines 'E7DYN-FMAP-OK' | sed -n '1p')
l_lib=$(marker_lines 'E7DYN-LIB-OK' | sed -n '1p')
l_run=$(marker_lines 'E7DYN-RUNPATH-OK' | sed -n '1p')
l_mseg=$(marker_lines 'E7DYN-MSEG-OK' | sed -n '1p')
l_gnu=$(marker_lines 'E7DYN-GNU-HASH-OK' | sed -n '1p')
l_ldso=$(marker_lines 'E7DYN-LDSO-OK' | sed -n '1p')
l_sys=$(marker_lines 'E7DYN-SYS-OK' | sed -n '1p')
l_big=$(marker_lines 'E7DYN-BIG-OK' | sed -n '1p')
l_main=$(marker_lines 'E7DYN-MAIN-OK' | sed -n '1p')
l_dynw=$(marker_lines 'E7DYN-WAIT-OK' | sed -n '1p')
if [ -n "$l_fmap" ] && [ -n "$l_lib" ] && [ -n "$l_run" ] && [ -n "$l_mseg" ] && \
   [ -n "$l_gnu" ] && [ -n "$l_ldso" ] && [ -n "$l_sys" ] && [ -n "$l_big" ] && \
   [ -n "$l_main" ] && [ -n "$l_dynw" ] && [ -n "$lsp" ] && [ -n "$l8" ] && \
   [ "$lsp" -lt "$l_fmap" ] && [ "$l_fmap" -lt "$l_lib" ] && [ "$l_lib" -lt "$l_run" ] && \
   [ "$l_run" -lt "$l_mseg" ] && [ "$l_mseg" -lt "$l_gnu" ] && [ "$l_gnu" -lt "$l_ldso" ] && \
   [ "$l_ldso" -lt "$l_sys" ] && [ "$l_sys" -lt "$l_big" ] && [ "$l_big" -lt "$l_main" ] && \
   [ "$l_main" -lt "$l_dynw" ] && [ "$l_dynw" -lt "$l8" ]; then
    ok "the dynamic linking phase ran in order after the COW stress and before E7EX-OK"
else
    bad "dynamic linking order wrong (fmap=$l_fmap lib=$l_lib run=$l_run mseg=$l_mseg gnu=$l_gnu ldso=$l_ldso sys=$l_sys big=$l_big main=$l_main wait=$l_dynw)"
fi
l_stdi=$(marker_lines 'E7STD-INTERP-OK' | sed -n '1p')
l_stdm=$(marker_lines 'E7STD-MAIN-OK' | sed -n '1p')
l_stdw=$(marker_lines 'E7STD-WAIT-OK' | sed -n '1p')
if [ -n "$l_dynw" ] && [ -n "$l_stdi" ] && [ -n "$l_stdm" ] && [ -n "$l_stdw" ] && [ -n "$l8" ] && \
   [ "$l_dynw" -lt "$l_stdi" ] && [ "$l_stdi" -lt "$l_stdm" ] && \
   [ "$l_stdm" -lt "$l_stdw" ] && [ "$l_stdw" -lt "$l8" ]; then
    ok "the standard /lib interpreter phase ran after the dynamic phase and before E7EX-OK"
else
    bad "standard /lib interpreter phase order wrong (dynw=$l_dynw interp=$l_stdi main=$l_stdm wait=$l_stdw ok=$l8)"
fi
grep -aqF 'E7EX-OK' "$LOG" && ok "the probe completed" || bad "E7EX-OK is missing"
if grep -aqF 'E7EX-FAIL' "$LOG"; then bad "the probe reported E7EX-FAIL"; else ok "no E7EX-FAIL marker"; fi
if grep -aqF 'E7EX-EXEC-FAIL' "$LOG"; then bad "the child reported E7EX-EXEC-FAIL"; else ok "no E7EX-EXEC-FAIL marker"; fi
if grep -aqF 'E7EX-STAGE-BAD' "$LOG"; then bad "the second stage reported E7EX-STAGE-BAD"; else ok "no E7EX-STAGE-BAD marker"; fi

echo ""
echo "linux_exec_probe_check: $fails failure(s)"
if [ "$fails" -ne 0 ]; then
    cp "$LOG" "${E7EX_LOG:-/tmp/linux_exec_probe_boot.log}" 2>/dev/null && \
        echo "boot log kept at ${E7EX_LOG:-/tmp/linux_exec_probe_boot.log}"
fi
[ "$fails" -eq 0 ]
