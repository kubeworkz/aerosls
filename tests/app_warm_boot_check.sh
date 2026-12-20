#!/usr/bin/env bash
# tests/app_warm_boot_check.sh — App-Bundles A2 on the real target: a WARM
# bundle installs, through SYS_SLS_APP_WARM_INSTALL (331), into an environment
# that init CREATED — not into one this check arranged.
#
#   bash tests/app_warm_boot_check.sh
#
# ─── Why this exists ───────────────────────────────────────────────────────
# A2's warm-install path was committed after passing host tests, a pin check
# and compile-only builds. None of those ran it on hardware: no ISO had been
# built with `ab_warm`, so no boot had ever asked the kernel to occupy an
# environment from a bundle. This check is that boot.
#
# ─── Why it takes TWO boots, and why that is now deterministic ─────────────
# A warm bundle is admitted only at the placement its record was CAPTURED in
# (§4.1): app_bundle_admit() compares every region base to the base the
# caller's create landed on, and refuses anything else with
# EP_REFUSE_PLACEMENT. The create's bases come from the frame pool, so a
# bundle written before the boot cannot name them. The check therefore does
# what a capture would: boot, read the placement the create actually logged
# (`[ENV] regions partition=0 index=3 …`), write the bundle's record at THAT
# placement, and boot again.
#
# The placement USED to drift between boots of the same image. The cause was
# measured, not guessed: the create ran while the system POSIX sidecar's
# applets were spawning Linux processes. Those spawns take page tables and
# stacks from the frame pool BETWEEN the create's own alloc_region_in calls —
# measured once as 192 frames, which put the storage and POSIX-heap regions in
# different runs on different boots. The fix is in init's boot order, not in
# this check: on `ab_warm`, the environment manager and the warm install now
# run BEFORE the network and POSIX sidecars are spawned (entry.rs), so the
# allocator's watermark is what boot left it when the create asks. This check
# still takes two boots because the placement is a function of the image, not
# a constant; the two ISOs it builds differ only in the record's placement
# bytes and have the same size, so the initrd reservation is the same. If the
# two boots ever disagree again, the check fails and names the placement — the
# drift is a real defect, not a retry budget.
#
# A pass requires the kernel's own success line,
#
#     [BUNDLE] installed partition=0 index=3 env=N slot=S seq=Q …
#
# which is written only after the admit, the slot claim, the extent attach,
# the re-key and the record store have all succeeded, AND init's
# `[INIT] warm bundle: installed into env N`. Both are required, so a check
# that only saw the caller claim success would fail. The two boots must also
# log the SAME placement: if they do not, the premise above is broken and the
# check says so by name.
#
# ─── What it builds, and where ─────────────────────────────────────────────
# Both phases build the sidecars with INIT_FEATURES=ab_warm and a bundle under
# build/, into their own Cargo target dir (build/warm-boot-target) and their
# own cpio/stamps (build/warm_cal.*, build/warm_run.*). The tracked
# sidecars.cpio, its stamps and the flattened user/target binaries are NOT
# touched — a variant init left there would make the next ordinary
# `make x86-iso` refuse its own archive.
#
# Prerequisites: make, cargo, python3, grub-mkrescue, qemu-system-x86_64, and
# the x86_64-unknown-none Rust target. Build host only.
#
# ─── The judging half is testable without a boot ───────────────────────────
# Everything after the two boots is a decision over their serial logs. Setting
# AW_CAL_LOG and AW_RUN_LOG makes this script skip the builds and boots and
# judge those two logs instead — that is how
# tests/app_warm_boot_check_smoke.sh proves the verdict can go red without
# needing an ISO, a toolchain or QEMU. The check itself is unchanged; only the
# inputs to the judgement are supplied.
#
# GUARD-KIND: runtime (needs the toolchain, grub and QEMU; no live cluster).
#
# ─── The store must be durable, and this boot must say so ──────────────────
# A warm bundle's record names the hybrid store's disk extent, so the install
# refuses a store that has none (the kernel's AB_INSTALL_EXTENT, "the attached
# store names no extent"). A store has an extent only when the NVMe I/O queue
# came up, and that queue comes up only when the NVMe BAR is inside the
# kernel's identity map — below 4 GiB. So the RAM size is part of this check's
# input, not a default: at -m 4G the NVMe's 64-bit BAR lands ABOVE 4 GiB
# ("[NVME] MMIO above 4 GiB"), the store falls back to RAM (durable=0), and
# every install here would be refused for a reason that has nothing to do with
# A2. The check therefore boots at -m 1G (the cluster default, the same RAM
# requirement tests/tcache_roundtrip_check.sh and
# tests/env_checkpoint_restore_check.sh carry) and, if a boot says its NVMe
# MMIO was above 4 GiB, fails by THAT name at once instead of waiting out the
# window and blaming the install.
#
# Knobs: AW_WINDOW_S (default 180), AW_KEEP (1 keeps the built ISOs and logs),
#        AW_RAM (default 1G — see above), AW_ACCEL (default: kvm where
#        readable, else tcg,thread=multi; CI has no KVM, so the check must
#        pass on tcg too).
#        AW_CAL_LOG + AW_RUN_LOG (judge these logs instead of booting).
#
# Exit: 0 the warm bundle installed from a real create; 1 it did not; 2 a
# prerequisite is missing.
set -u

cd "$(dirname "$0")/.." || exit 2
ROOT="$(pwd)"

WINDOW_S="${AW_WINDOW_S:-180}"
KEEP="${AW_KEEP:-0}"
RAM="${AW_RAM:-1G}"        # 1G keeps the NVMe 64-bit BAR below 4 GiB — see the header
APP_IMAGE="user/sidecar/fixtures/app_hello.elf"
MANIFEST="build/app.manifest"
EXTENT="build/app.extent"

# Judge-only mode: both logs are given, so nothing is built or booted.
JUDGE_ONLY=0
if [ -n "${AW_CAL_LOG:-}" ] && [ -n "${AW_RUN_LOG:-}" ]; then
    JUDGE_ONLY=1
fi

if [ "$JUDGE_ONLY" -eq 0 ]; then
    for tool in make cargo python3 grub-mkrescue qemu-system-x86_64; do
        command -v "$tool" >/dev/null 2>&1 || {
            echo "ABORT: $tool is not installed — this check needs a build host with grub and QEMU." >&2
            exit 2
        }
    done
    [ -f "$APP_IMAGE" ] || { echo "ABORT: $APP_IMAGE is missing (the bundle's app image)." >&2; exit 2; }
fi

W="$(mktemp -d)" || { echo "ABORT: cannot create a temp dir" >&2; exit 2; }
cleanup() {
    if [ "$KEEP" != "1" ]; then
        rm -rf "$W"
        # Judge mode built nothing, so it must not delete a real run's artifacts.
        if [ "$JUDGE_ONLY" -eq 0 ]; then
            rm -f build/warm_cal.bundle build/warm_run.bundle
            rm -f build/warm_cal.cpio* build/warm_run.cpio*
            rm -f build/warm_cal.iso build/warm_run.iso
        fi
    else
        echo "kept: $W and build/warm_*" >&2
    fi
}
trap cleanup EXIT
trap 'cleanup; exit 1' TERM INT

fail() { echo "FAIL: $*" >&2; exit 1; }

# no_durable_store <log> — this boot said it had no NVMe I/O queue, so its
# store is RAM-backed and a warm install must be refused (AB_INSTALL_EXTENT).
# Both lines are the kernel's own: the MMIO verdict at PCI scan time, and the
# attach that fell back to RAM for the environment this check creates.
no_durable_store() {
    grep -aqF "[NVME] MMIO above 4 GiB" "$1" 2>/dev/null && return 0
    grep -aqE "\[ENV-STORAGE\] attach partition=0 index=3 .*durable=0" "$1" 2>/dev/null && return 0
    return 1
}

# The diagnosis, by name — not "the boot did not reach A2's install".
no_store_fail() {
    echo "FAIL: the guest has no NVMe I/O queue: its NVMe MMIO landed above 4 GiB, outside" >&2
    echo "      the kernel's identity map. The store is then RAM-backed (durable=0), so a warm" >&2
    echo "      bundle has no extent to name and the kernel must refuse it (AB_INSTALL_EXTENT)." >&2
    echo "      Nothing about A2 is measured this way. Boot with -m 1G (AW_RAM) so the NVMe" >&2
    echo "      64-bit BAR stays below 4 GiB; this check asks for -m $RAM (AW_RAM)." >&2
    echo "      the kernel said:" >&2
    grep -a "\[NVME\] MMIO\|\[ENV-STORAGE\] attach partition=0 index=3" "$1" 2>/dev/null \
        | tail -3 | sed 's/^/      /' >&2
}

# The two phases share one Cargo target dir, so each build reuses the other's
# dependencies and the six sidecars, and neither touches user/target.
TGT="build/warm-boot-target"
REL="$TGT/x86_64-unknown-none/release"
MAKE_ARGS=(
    "CARGO_TARGET_DIR=$TGT"
    "INIT_FEATURES=ab_warm"
    "SIDECAR_INIT_ELF=$REL/init"
    "SIDECAR_DM_ELF=$REL/dm"
    "SIDECAR_POSIX_ELF=$REL/posix"
    "SIDECAR_RAMDISK_ELF=$REL/ramdisk"
    "SIDECAR_NET_ELF=$REL/network"
    "SIDECAR_E1000_ELF=$REL/e1000_driver"
    "SIDECAR_INIT_BIN=$REL/init.bin"
    "SIDECAR_DM_BIN=$REL/dm.bin"
    "SIDECAR_POSIX_BIN=$REL/posix.bin"
    "SIDECAR_RAMDISK_BIN=$REL/ramdisk.bin"
    "SIDECAR_NET_BIN=$REL/network.bin"
    "SIDECAR_E1000_BIN=$REL/e1000_driver.bin"
    "SIDECAR_WASM_ELF=$REL/wasm"
    "SIDECAR_WASM_BIN=$REL/wasm.bin"
    "SIDECAR_BUILD_MARKER=$TGT/selfhost-bootimage.built"
)

# build_iso <phase-name> <bundle> <pack-target> -> echoes the ISO path
#
# Phase 1 gets `selfhost-bootimage` (the six sidecars must be built once).
# Phase 2 gets `repack-bootimage`: only the app bundle changed, so the six
# binaries are the ones phase 1 just built and flattened; rebuilding them
# would produce the same bytes for minutes of cargo. The repack still writes
# the stamp record and both stamps, so x86-iso verifies it like any pack.
build_iso() {
    local name="$1" bundle="$2" pack="$3" cpio iso blog
    cpio="build/$name.cpio"
    iso="build/$name.iso"
    blog="$W/$name.build.log"
    rm -f "$cpio" "$cpio".* "$iso"
    if ! make "$pack" APP_BUNDLE="$bundle" SIDECAR_CPIO="$cpio" \
            "${MAKE_ARGS[@]}" >"$blog" 2>&1; then
        echo "FAIL: make $pack ($name) failed:" >&2
        tail -25 "$blog" | sed 's/^/      /' >&2
        return 1
    fi
    if ! make x86-iso SIDECAR_CPIO="$cpio" X86_ISO="$iso" "${MAKE_ARGS[@]}" >>"$blog" 2>&1; then
        echo "FAIL: make x86-iso ($name) failed:" >&2
        tail -25 "$blog" | sed 's/^/      /' >&2
        return 1
    fi
    printf '%s' "$iso"
}

# boot_iso <iso> <log> — one QEMU boot, bounded, ending when init reports its
# warm-install outcome (success or refusal: both are `[INIT] warm bundle:`).
boot_iso() {
    local iso="$1" log="$2" accel="" pid ready=0 i
    # AW_ACCEL exists so this check can be run the way CI runs it (no KVM).
    if [ -n "${AW_ACCEL:-}" ]; then
        accel="$AW_ACCEL"
    elif [ -e /dev/kvm ] && [ -r /dev/kvm ]; then
        accel="-accel kvm"
    else
        accel="-accel tcg,thread=multi"
    fi
    rm -f "$log" "$log.qemuerr" "$log.disk"
    # A scratch NVMe disk, fresh per boot: the warm install attaches the
    # environment's store as a durable extent, and a boot with no disk makes
    # env_storage_extent_of() answer "nothing to name" (the cold import
    # tolerates that; the install correctly refuses it). 2 GiB is the size
    # app_bundle_import_check.sh uses for the same store path.
    truncate -s 2G "$log.disk" || {
        echo "FAIL: cannot create the scratch NVMe image $log.disk" >&2
        return 1
    }
    qemu-system-x86_64 -cdrom "$iso" \
        -drive id=disk,file="$log.disk",if=none,format=raw \
        -device nvme,drive=disk,serial=slsdev0 \
        -netdev user,id=net0 -device e1000,netdev=net0,mac=52:54:00:12:35:07 \
        -display none -m "$RAM" -smp 4 -boot d -no-reboot $accel \
        -serial file:"$log" 2>"$log.qemuerr" &
    pid=$!
    for i in $(seq 1 $((WINDOW_S * 2))); do
        if grep -aqF "[INIT] warm bundle:" "$log" 2>/dev/null; then
            ready=1
            break
        fi
        # An install cannot happen without a durable store, so waiting out the
        # window here would report a timeout for a precondition the boot
        # already named. Say it now, in the kernel's own words.
        if no_durable_store "$log"; then
            no_store_fail "$log"
            kill "$pid" 2>/dev/null || true
            wait "$pid" 2>/dev/null || true
            return 1
        fi
        kill -0 "$pid" 2>/dev/null || break
        sleep 0.5
    done
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    if [ "$ready" -ne 1 ]; then
        echo "FAIL: no INIT warm-bundle line within ${WINDOW_S}s — the boot did not reach A2's install." >&2
        if [ -s "$log.qemuerr" ]; then
            echo "      qemu stderr: $(tr '\n' ' ' < "$log.qemuerr" | cut -c1-300)" >&2
        fi
        echo "      last 25 serial lines:" >&2
        tail -25 "$log" 2>/dev/null | sed 's/^/      /' >&2
        return 1
    fi
    return 0
}

# The region bases the create logged, in record order: POSIX heap, ramdisk
# heap, ramdisk storage.
placement_of() {   # placement_of <log> -> "px rdheap rdstorage" (hex, no 0x)
    local line
    line="$(grep -a "\[ENV\] regions partition=0 index=3 " "$1" 2>/dev/null | head -1)"
    [ -n "$line" ] || return 1
    printf '%s\n' "$line" | sed -n \
        's/.* px_heap=0x\([0-9a-fA-F]*\) rd_heap=0x\([0-9a-fA-F]*\) rd_storage=0x\([0-9a-fA-F]*\).*/\1 \2 \3/p'
}

# The re-key refuses a fresh channel EQUAL to a captured one and a fresh
# extent that OVERLAPS the captured range (app_bundle_rekey.c). Both are
# per-boot values the bundle cannot know, so the capture names values no boot
# can produce: the cap table never reaches 0xfffffff0, and 2^32 sectors is past
# every test disk. The record's own chans and LBA are what the check is free to
# choose; the create's are not.
PROOF_LBA=4294967296
PROOF_CHANS=(0xfffffff0 0xfffffff1 0xfffffff2 0xfffffff3)

# write_bundle <out> [base base base] — a warm bundle with the normal cold
# payload (the app image behind its 310 manifest), so the boot after the
# install still launches the app. The install runs before that launch.
write_bundle() {
    local out="$1" b; shift
    local args=()
    for b in "$@"; do args+=(--warm-base "0x$b"); done
    for b in "${PROOF_CHANS[@]}"; do args+=(--warm-chan "$b"); done
    if ! python3 tools/app_bundle.py write --warm-record --warm-sequence 41 \
            --payload "$APP_IMAGE" --manifest "$MANIFEST" --extent "$EXTENT" \
            "${args[@]}" --warm-state-lba "$PROOF_LBA" \
            --out "$out" --name hello --app-version 0.1 --arch x86_64 \
            >"$W/write.log" 2>&1; then
        echo "FAIL: tools/app_bundle.py could not write $out:" >&2
        sed 's/^/      /' "$W/write.log" >&2
        return 1
    fi
}

echo "app_warm_boot_check — a warm bundle installs into an environment init created"
echo "=============================================================================="
echo

if [ "$JUDGE_ONLY" -eq 0 ]; then
    # The two phases carry the same payload and extent, so the two ISOs are the
    # same size and the initrd reservation (and therefore the create's
    # placement) is the same.
    [ -s "$MANIFEST" ] || make "$MANIFEST" >/dev/null 2>&1 || fail "could not build $MANIFEST"
    [ -s "$EXTENT" ] || make "$EXTENT" >/dev/null 2>&1 || fail "could not build $EXTENT"

    # ── Phase 1: boot once to read the placement the create landed on ──────
    phase_t=$(date +%s)
    echo "phase 1: build the six sidecars, boot at the fixture placement"
    write_bundle build/warm_cal.bundle || exit 1
    cal_iso="$(build_iso warm_cal build/warm_cal.bundle selfhost-bootimage)" || exit 1
    boot_iso "$cal_iso" "$W/cal.log" || exit 1
    echo "      phase 1 took $(( $(date +%s) - phase_t ))s (build + ISO + boot)"
    CAL="$W/cal.log"
    RUN="$W/run.log"
else
    CAL="$AW_CAL_LOG"
    RUN="$AW_RUN_LOG"
    [ -f "$CAL" ] || { echo "ABORT: AW_CAL_LOG $CAL is missing" >&2; exit 2; }
    [ -f "$RUN" ] || { echo "ABORT: AW_RUN_LOG $RUN is missing" >&2; exit 2; }
    echo "judging the two given serial logs (no build, no boot)"
fi

placement="$(placement_of "$CAL")" || {
    echo "FAIL: the warm create never logged its placement ([ENV] regions partition=0 index=3):" >&2
    grep -a "\[ENV\]\|\[SIDECAR\]" "$CAL" | tail -20 | sed 's/^/      /' >&2
    exit 1
}
set -- $placement
echo "ok:   phase 1's create landed at px_heap=0x$1 rd_heap=0x$2 rd_storage=0x$3"
if grep -aq "\[BUNDLE\] warm install refused:" "$CAL"; then
    echo "ok:   phase 1's install was refused by the kernel, as a mismatched placement must be"
elif grep -aq "\[BUNDLE\] installed partition=0 index=3 " "$CAL"; then
    echo "note: the fixture placement happened to match this boot; phase 2 still proves the claim"
else
    echo "FAIL: phase 1 booted but no kernel verdict on the warm install appeared:" >&2
    grep -a "\[BUNDLE\]\|\[INIT\] warm" "$CAL" | tail -20 | sed 's/^/      /' >&2
    exit 1
fi
if ! grep -aqF "[INIT] warm bundle:" "$CAL"; then
    fail "init never reached A2's warm install on the first boot"
fi

# ── Phase 2: the same create, a bundle captured at ITS placement ───────────
if [ "$JUDGE_ONLY" -eq 0 ]; then
    phase_t=$(date +%s)
    echo "phase 2: repack with a bundle at that placement — the install must succeed"
    write_bundle build/warm_run.bundle $placement || exit 1
    run_iso="$(build_iso warm_run build/warm_run.bundle repack-bootimage)" || exit 1
    boot_iso "$run_iso" "$RUN" || exit 1
    echo "      phase 2 took $(( $(date +%s) - phase_t ))s (repack + ISO + boot)"
fi

placement2="$(placement_of "$RUN")" || fail "phase 2 logged no create placement"
if [ "$placement2" != "$placement" ]; then
    echo "FAIL: the create landed at a DIFFERENT placement on the second boot (phase 1: $placement, phase 2: $placement2)." >&2
    echo "      The bundle was written for phase 1's placement, so this run cannot admit it." >&2
    echo "      Both phases boot the same image, so something now allocates frames before the create." >&2
    exit 1
fi
echo "ok:   phase 2's create landed at the same placement ($placement2)"

grep -aqF "[INIT] warm bundle: installed into env " "$RUN" \
    || { if no_durable_store "$RUN"; then no_store_fail "$RUN"; exit 1; fi; \
         echo "FAIL: init did not report the warm bundle installed:" >&2; \
         grep -a "\[INIT\] warm\|\[BUNDLE\]" "$RUN" | tail -15 | sed 's/^/      /' >&2; exit 1; }
echo "ok:   init's caller reports the install: $(grep -aF '[INIT] warm bundle: installed' "$RUN" | head -1 | sed 's/^.*\[INIT\]/[INIT]/')"

grep -aqF "[BUNDLE] installed partition=0 index=3 env=" "$RUN" \
    || { echo "FAIL: the kernel never logged a successful install of partition 0 index 3:" >&2; \
         grep -a "\[BUNDLE\]" "$RUN" | tail -15 | sed 's/^/      /' >&2; exit 1; }
echo "ok:   the kernel stored it: $(grep -aF '[BUNDLE] installed partition=0 index=3 env=' "$RUN" | head -1 | sed 's/^.*\[BUNDLE\]/[BUNDLE]/')"

if grep -aq "\[BUNDLE\] warm install refused:\|\[BUNDLE\] install refused:" "$RUN"; then
    echo "FAIL: the successful run also carries a refusal:" >&2
    grep -a "refused" "$RUN" | sed 's/^/      /' >&2
    exit 1
fi

echo
echo "OK: a warm bundle installed through 331 into an environment init created on this boot,"
echo "    at the placement that create landed on (slot and sequence are the kernel's own)."
exit 0
