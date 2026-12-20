#!/usr/bin/env bash
# tests/app_bundle_import_check.sh — A1b's exit gate: the initrd's cold bundle
# is imported on a real boot, and the app it carries runs.
#
# ─── What this proves, in order ─────────────────────────────────────────────
#   A. The fixture bundle exists, is the archive's `boot/app.bundle`, and the
#      A0 tool reads it as a COLD bundle (manifest + image, not one blob).
#      The image is a LINUX ELF (app_hello.elf): a LINUX-personality child
#      forwards every syscall to its parent's sidecar, so an SLS image could
#      never print from a 328 spawn.
#   B. The BOOT shows the kernel binding the entry out of the initrd:
#      `[BUNDLE] bound boot/app.bundle: <n> bytes`, with <n> equal to the
#      bundle file's own size.
#   C. The BOOT shows the kernel VERIFYING it with the A1a reader and staging
#      it: `[BUNDLE] staged name=hello v=0.1 digest=<hex> manifest=236
#      image=<n> ...`, where <n> is the app ELF's own size. The digest must be
#      the one the host tool computed for
#      the same file, so a reader that verifies its own wrong canonical form
#      can never pass.
#   D. The BOOT shows init staging the bundle's manifest and handing the
#      image to the POSIX sidecar: `[APP] manifest staged: image=<n> B
#      name=aerosls.app.hello.0 ...` and `[APP] launch sent: <k> chunk(s),
#      <n> bytes to the POSIX sidecar`.
#   E. The BOOT shows the APP RUNNING: `[hello] linux app: starting` exactly
#      once and `[hello] linux app: done` — the imported image executed to
#      completion, which is the only claim that matters.
#   L. The app was spawned by the POSIX sidecar through 328, not by init
#      through 310: `[APP] launch received ... bytes`, `[APP] launched 328
#      ch_r=...` and the kernel's `[SIDECAR] PID ... 'aerosls.app.hello.0'
#      released` are all on the boot. init never creates the app itself.
#   M. The app REACHED its bundle's files. init sent a READ-only MEM cap over
#      the store region (`[APP] extent handed to the POSIX sidecar: 4096
#      bytes`), the sidecar installed that region as its store view
#      (`[APP] store view bytes=00100000`), and the app opened `/app.store`,
#      read its first 8 bytes and wrote them as hex:
#      `[hello] linux app: extent 112e4b6885a2bfdc`. That prefix is the
#      fixture's own definition (byte i = (i*29 + 17) & 0xFF), so a pass
#      means the app read the imported bytes, not some other file. A missing
#      file is a named MISSING line, and this clause refuses it.
#   N. The read is the STORE, not a snapshot, and a write that landed LATER
#      is what the app sees. The fixture reads offset 4096 once and prints it
#      (`[hello] linux app: before 0000000000000000`), then polls the same
#      offset through the same open fd. The sidecar serves that first read and
#      sends a notice back to init, and only THEN does init write "LIVESTOR"
#      at offset 4096 through a mapping of its own cap: the order is a
#      handshake, not a timer. The wait exists ONLY in the proof build
#      (`AB_STORE_PROOF=1`, which is how this gate's sidecars are packed), so
#      an ordinary build maps nothing, writes nothing and is never held; a boot
#      without the proof names itself (`store marker skipped`), and the gate
#      checks that name BEFORE E/done so a plain ISO reds at once. The boot
#      prints the measured latency and its ceiling; this gate pins the ceiling
#      to the 10 s it measured on a loaded host (7.7 s was the worst notice)
#      and refuses a notice that leaves less than 1 s under it. The app then
#      prints
#      `[hello] linux app: marker 4c49564553544f52`. The clause requires the
#      zero read, the marker value, the zero line BEFORE the marker line, and
#      at least two store reads at 4096 — so the retry path is proven, not
#      assumed. A frozen view would print NONE (its poll timed out) or SHORT
#      (EOF at 4096), and this clause refuses both. The negative side of the
#      handshake is a build tooth: `AB_STORE_NOTICE_TOOTH=1` compiles the
#      sidecar without the notice, and tests/app_bundle_import_tooth_check.sh
#      requires this clause to fail with "N/order: init wrote the marker
#      without the app's read notice" — a green run here means the handshake
#      is load-bearing, not decorative.
#   F. No `[BUNDLE] import refused` line anywhere EXCEPT the cap-gate tooth.
#   G. The cap gate refuses a destination no cap covers, on BOTH halves: the
#      boot shows `[BUNDLE] import refused: AB_REFUSE_CAP (manifest dst 0x1000
#      not in a caller MEM cap)` and the same for the image. init asks for
#      0x1000 on purpose before the real import, once per destination; before
#      this gate existed, the verb copied the manifest or the image there.
#   H. The cap gate refuses a destination that STARTS inside a MEM cap and
#      ENDS past it. init aims the image destination at the extent cap's last
#      512 bytes, so the start is inside the cap it minted and the 4 KiB range
#      runs past its end. Both destinations are covered, so the refusal is
#      the range check alone. The real import must still succeed — D and E
#      prove that.
#   I. A1c: the bundle carries the app's FILES as its extent (4096 bytes).
#      The host tool reads it as part of the cold bundle, and the boot shows
#      the kernel staging it (staged ... extent=4096).
#   J. A1c: the store is ATTACHED on import and the staged extent is written
#      through it. The boot shows `[ENV-STORAGE] attach partition=0 index=7
#      ... bytes=1048576` for init's storage region — durable=1 when the NVMe
#      queue is up, and the documented RAM-backed line when it is not, because
#      init imports before the queue exists — then `[APP] extent written
#      through: 4096 bytes @lba 0`. Durability on the device is NOT claimed
#      here; tests/env_storage_host_test.c owns that half.
#   K. A TAKEN STORE INDEX is refused by name, not failed on. After the real
#      import, init asks the verb for the same (partition, index) with a
#      different region size; the attach answers ENV_STORAGE_ERR_ID and the
#      verb AB_REFUSE_STORE, before any byte is copied. Why index 7 is safe:
#      it is the last of the eight stores, the boot's only store attach is
#      init's own (I), and a collision would now NAME itself here rather than
#      leave the app unlaunched with no reason.
#
# ─── What it does NOT prove (stated here so no one reads more into a pass) ──
# The bad-digest refusal, the declared-buffer-too-small refusal and the
# OVER-QUOTA STORE refusal are NOT exercised here: they need a bundle, a
# request or a partition state the guest does not have, and this gate boots the
# ISO as it ships. tests/app_import_kernel_check.sh covers them on the host
# against the real verb, reader and store — a name byte flipped
# (AB_REFUSE_DIGEST), a declared buffer one byte short (AB_REFUSE_ARGS), an
# extent region that is not a whole page (AB_REFUSE_ARGS) and a store whose
# occupancy no longer fits its quota (AB_REFUSE_QUOTA, entry kept) — and checks
# that none of them copies a byte. H here proves the over-quota range refusal
# on a real boot.
#
# The markers are matched with `grep -a` on the serial log. The serial wire is
# not byte-faithful under load (see tests/phase5_boot_markers.py), so a marker
# split by one dropped byte reads as absent. This gate takes ONE boot with a
# generous window and reports the whole log tail on failure instead of
# retrying; the flake guard is where repeated boots belong.
#
# ─── Before running ────────────────────────────────────────────────────────
# GUARD-KIND: runtime (needs a proof-build ISO + QEMU; the shipped ISO is an
# ordinary build, so a default gate run aborts here as an owed skip).
#   AB_STORE_PROOF=1 CARGO_INCREMENTAL=0 make selfhost-bootimage
#   make -B -j4 x86-iso
# The first line packs the sidecars with the live-write proof (an ordinary
# pack builds init without it, and this gate then fails at N/proof by name);
# the second rebuilds the kernel (the import verb) and packs the ISO from the
# sidecars.cpio just made. The fixture bundle (build/app.bundle) is a build
# artifact and is not in the repo; when it is missing this gate builds it with
# `make build/app.bundle`, which writes the fixture and leaves sidecars.cpio
# alone, so one command works from a clean clone. Build that file by hand only
# if you changed the app image or the manifest tool: `make build/app.bundle`.
#
# Usage: tests/app_bundle_import_check.sh [iso]
# Exit: 0 all clauses hold, 1 one failed, 2 a precondition is missing.
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || { echo "ABORT: cannot enter $ROOT" >&2; exit 2; }
ISO="${1:-$ROOT/sls_operating_system.iso}"
BUNDLE="$ROOT/build/app.bundle"
LOG="/tmp/app_bundle_import_boot.log"
DISK="/tmp/app_bundle_import_disk.img"
WINDOW="${APP_IMPORT_WINDOW:-150}"
TOOL="tools/app_bundle.py"

fail() { echo "FAIL: $*" >&2; exit 1; }

# ─── Preconditions ─────────────────────────────────────────────────────────
command -v qemu-system-x86_64 >/dev/null 2>&1 || {
    echo "ABORT: qemu-system-x86_64 is not on PATH; this is a boot gate." >&2
    echo "       Run it on the build host (WSL); see note P1." >&2
    exit 2; }
command -v python3 >/dev/null 2>&1 || {
    echo "ABORT: python3 is not on PATH, so the A0 tool cannot read the fixture." >&2
    exit 2; }
[ -f "$ISO" ] || { echo "ABORT: $ISO not found; run make -B -j4 x86-iso" >&2; exit 2; }
# The fixture is a build artifact, so a clean clone has none. Build just that
# file: its rule depends on the app image and the manifest tool, never on the
# pack step, so this cannot repack sidecars.cpio or change its stamped bytes.
if [ ! -f "$BUNDLE" ]; then
    echo "A/fixture: $BUNDLE is missing — building it (sidecars.cpio is not repacked)"
    CARGO_INCREMENTAL=0 make build/app.bundle || true
fi
[ -f "$BUNDLE" ] || {
    echo "ABORT: $BUNDLE not found — it is a build artifact:" >&2
    echo "       make build/app.bundle writes it; that needs cargo on PATH." >&2
    exit 2; }

# ─── A. The fixture, as the host reads it ─────────────────────────────────
# The image's size is the ELF fixture's own size: the bundle must carry the
# app it claims, not a stale copy.
[ -f user/sidecar/fixtures/app_hello.elf ] \
    || fail "A/elf: the Linux app fixture is missing (user/sidecar/fixtures/app_hello.elf)"
img_bytes="$(wc -c < user/sidecar/fixtures/app_hello.elf | tr -d ' ')"
bundle_bytes="$(wc -c < "$BUNDLE" | tr -d ' ')"
read_out="$(python3 "$TOOL" read "$BUNDLE" 2>&1)" \
    || fail "A/read: the A0 tool refused the fixture: $read_out"
case "$read_out" in
    *"cold      manifest 236 bytes, image $img_bytes bytes"*) ;;
    *) fail "A/cold: the fixture is not the expected cold split: $read_out" ;;
esac
case "$read_out" in
    *"extent    4096 bytes"*) ;;
    *) fail "A/extent: the fixture carries no 4096-byte extent: $read_out" ;;
esac
host_digest="$(python3 "$TOOL" read --digest-only "$BUNDLE" 2>&1)" \
    || fail "A/digest: the tool could not digest the fixture: $host_digest"
grep -a -q 'boot/app.bundle' sidecars.cpio \
    || fail "A/initrd: sidecars.cpio has no boot/app.bundle — repack with make selfhost-bootimage"
echo "A OK: fixture cold (manifest 236 + image $img_bytes), $bundle_bytes bytes, digest ${host_digest:0:16}…, packed in sidecars.cpio"

# ─── B-F. One boot, polled until the app is done ──────────────────────────
rm -f "$LOG" "$DISK"
truncate -s 2G "$DISK" || fail "boot: cannot make the disk image"
qemu-system-x86_64 -cdrom "$ISO" \
    -drive id=disk,file="$DISK",if=none,format=raw \
    -device nvme,drive=disk,serial=slsdev0 \
    -netdev user,id=net0 -device e1000,netdev=net0,mac=52:54:00:12:34:01 \
    -display none -monitor none -serial "file:$LOG" \
    -m 4G -smp 4 -boot d >/dev/null 2>&1 &
qpid=$!
trap 'kill "$qpid" 2>/dev/null; wait "$qpid" 2>/dev/null' EXIT

deadline=$(( $(date +%s) + WINDOW ))
while [ "$(date +%s)" -lt "$deadline" ]; do
    # Also stop at a non-proof build: its boot writes no marker, so the fixture
    # would poll until this window ends for a write that is not coming.
    if [ -f "$LOG" ] \
       && grep -a -q '\[hello\] done\|store marker skipped: this is not the proof build' "$LOG"; then
        break
    fi
    kill -0 "$qpid" 2>/dev/null || break
    sleep 0.5
done
kill "$qpid" 2>/dev/null
wait "$qpid" 2>/dev/null
[ -f "$LOG" ] || fail "boot: QEMU wrote no serial log"

show_tail() {
    echo "--- serial log tail ---" >&2
    grep -a "BUNDLE\|\[APP\]\|\[hello\]\|app.hello" "$LOG" | tail -24 >&2
    echo "--- end ---" >&2
}

# N/proof. Checked FIRST, long before E/done: an ordinary build maps nothing
# and writes no marker, so its fixture would poll to the end of the window for
# a write that never comes. This gate needs the profile that makes the ordered
# write, and a plain ISO must red by name here, at once.
if grep -a -q 'store marker skipped: this is not the proof build' "$LOG"; then
    show_tail
    echo "ABORT: N/proof: this ISO is not the proof build — build one with AB_STORE_PROOF=1 (see this file's header) and pass it as the ISO argument; the shipped ISO is an ordinary build." >&2
    exit 2
fi

# B. The kernel bound the entry, at its real size.
bound="$(grep -a -o '\[BUNDLE\] bound boot/app.bundle: [0-9]* bytes' "$LOG" | head -1)"
[ -n "$bound" ] || { show_tail; fail "B/bound: the kernel never bound boot/app.bundle"; }
[ "${bound##*: }" = "$bundle_bytes bytes" ] \
    || fail "B/size: kernel saw '${bound##*: }', the file is $bundle_bytes bytes"

# C. The kernel verified it, and agrees with the host tool on the digest.
staged="$(grep -a -o '\[BUNDLE\] staged name=hello v=0.1 digest=[0-9a-f]*' "$LOG" | head -1)"
[ -n "$staged" ] || { show_tail; fail "C/staged: the kernel never staged the bundle (was it refused?)"; }
kernel_digest="${staged##*digest=}"
[ "$kernel_digest" = "$host_digest" ] \
    || fail "C/digest: kernel staged ${kernel_digest:0:16}…, the host tool says ${host_digest:0:16}…"
grep -a -q "\[BUNDLE\] staged .* manifest=236 image=$img_bytes extent=4096" "$LOG" \
    || { show_tail; fail "C/split: the staged split is not manifest=236 image=$img_bytes extent=4096"; }

# D. init staged the manifest and handed the image to the POSIX sidecar.
grep -a -q "\[APP\] manifest staged: image=$img_bytes B name=aerosls.app.hello.0" "$LOG" \
    || { show_tail; fail "D/staged: init did not stage the bundle's manifest/image split"; }
grep -a -q "\[APP\] launch sent: [0-9]* chunk(s), $img_bytes bytes to the POSIX sidecar" "$LOG" \
    || { show_tail; fail "D/handoff: init did not hand the whole image to the POSIX sidecar"; }

# E. The app RAN — once.
runs="$(grep -a -c '\[hello\] linux app: starting' "$LOG")"
[ "$runs" = "1" ] || { show_tail; fail "E/run: '[hello] linux app: starting' appears $runs times, expected 1"; }
grep -a -q '\[hello\] linux app: done' "$LOG" \
    || { show_tail; fail "E/done: the app started but never finished"; }

# L. The POSIX sidecar spawned it through 328.
grep -a -q '\[APP\] launch received[0-9A-F]* bytes' "$LOG" \
    || { show_tail; fail "L/received: the POSIX sidecar never assembled the app image"; }
grep -a -q '\[APP\] launched 328 ch_r=[0-9A-F]*' "$LOG" \
    || { show_tail; fail "L/spawn: the app was not spawned through SYS_SLS_LINUX_SPAWN (328)"; }
grep -a -q '\[APP\] app running ch_r=' "$LOG" \
    || { show_tail; fail "L/track: the spawned app was not registered with linux::service"; }
grep -a -q "\[SIDECAR\] PID [0-9]* 'aerosls.app.hello.0' released" "$LOG" \
    || { show_tail; fail "L/create: the kernel did not create 'aerosls.app.hello.0'"; }

# M. The app reached the extent its bundle carried.
grep -a -q '\[APP\] extent handed to the POSIX sidecar: 4096 bytes' "$LOG" \
    || { show_tail; fail "M/grant: init did not hand the store region to the POSIX sidecar"; }
grep -a -q '\[APP\] store view bytes=00100000' "$LOG" \
    || { show_tail; fail "M/view: the POSIX sidecar did not install the 1 MiB store view"; }
grep -a -q '\[APP\] store read off=00000000' "$LOG" \
    || { show_tail; fail "M/read: the app's read was not served from the store view"; }
grep -a -q '\[hello\] linux app: store MISSING' "$LOG" \
    && { show_tail; fail "M/missing: the app could not open /app.store"; }
grep -a -q '\[hello\] linux app: extent 112e4b6885a2bfdc' "$LOG" \
    || { show_tail; fail "M/content: the app did not read the extent's first 8 bytes (112e4b6885a2bfdc)"; }

# N. The read is the store itself, and it sees a write that landed AFTER the
#    launch: init writes LIVESTOR at offset 4096, the app polls that offset
#    and prints it.
grep -a -q 'store marker written: .*WITHOUT the read notice' "$LOG" \
    && { show_tail; fail "N/order: init wrote the marker without the app's read notice"; }
# The live-write proof is a GATE PROFILE: only an ISO packed with
# AB_STORE_PROOF=1 waits for the notice and writes the marker. An ordinary
# build skips both, so a real app launch is never held; this gate names that
# case rather than reading it as a broken handshake.
notice_line="$(grep -a -o "\[APP\] store read notice: [0-9]* ms after the launch (ceiling [0-9]* ms)" "$LOG" | head -1)"
[ -n "$notice_line" ] \
    || { show_tail; fail "N/notice: init did not log the store read notice's latency"; }
notice_ms="$(printf '%s\n' "$notice_line" | sed 's/.*notice: \([0-9]*\) ms.*/\1/')"
ceiling_ms="$(printf '%s\n' "$notice_line" | sed 's/.*ceiling \([0-9]*\) ms.*/\1/')"
# The ceiling is a MEASURED bound, not a number to grow when a boot is slow.
# The worst notice this gate saw on a loaded host (six busy loops on the build
# host, four vCPUs in the guest) was 7.7 s, against 1.1–4.8 s idle; 10 s is the
# shortest ceiling that keeps that worst case green. A larger ceiling buys no
# safety — a missed notice still reds at N/order — and only lengthens the
# tooth's timeout, so this clause refuses one. A notice that eats the margin
# reds too: that means the ceiling is no longer the measured bound.
CEILING_MS=10000
MIN_MARGIN_MS=1000
[ "$ceiling_ms" = "$CEILING_MS" ] \
    || { show_tail; fail "N/notice: the boot's ceiling is ${ceiling_ms} ms, but this gate measured ${CEILING_MS} ms under load — re-measure before the ceiling changes"; }
spare_ms=$(( ceiling_ms - notice_ms ))
[ "$spare_ms" -ge "$MIN_MARGIN_MS" ] \
    || { show_tail; fail "N/notice: the notice took ${notice_ms} ms of its ${ceiling_ms} ms ceiling — only ${spare_ms} ms spare, under the ${MIN_MARGIN_MS} ms margin"; }
mark_line="$(grep -an "\[APP\] store marker written: 8 bytes @offset 4096 after the app's first read" "$LOG" | head -1 | cut -d: -f1)"
sent_line="$(grep -an '\[APP\] launch sent:' "$LOG" | head -1 | cut -d: -f1)"
[ -n "$mark_line" ] \
    || { show_tail; fail "N/write: init did not write the store marker after the launch"; }
[ -n "$sent_line" ] && [ "$mark_line" -gt "$sent_line" ] \
    || { show_tail; fail "N/order: the marker write is not after the launch sent line"; }
grep -a -q '\[APP\] store marker refused' "$LOG" \
    && { show_tail; fail "N/write: init refused to write the store marker"; }
grep -a -q '\[hello\] linux app: marker NONE' "$LOG" \
    && { show_tail; fail "N/snapshot: the app polled the store and never saw the boot's write"; }
grep -a -q '\[hello\] linux app: marker SHORT' "$LOG" \
    && { show_tail; fail "N/snapshot: the read past the extent was short — the app is reading a copy"; }
grep -a -q '\[hello\] linux app: before 0000000000000000' "$LOG" \
    || { show_tail; fail "N/before: the app's FIRST read of offset 4096 was not eight zeros — the marker was already there, so the retry path proves nothing"; }
grep -a -q '\[hello\] linux app: marker 4c49564553544f52' "$LOG" \
    || { show_tail; fail "N/live: the app did not read the boot's LIVESTOR marker (4c49564553544f52) at offset 4096"; }
# The fixture's own order: the zero read is printed before the marker read.
before_at="$(grep -an '\[hello\] linux app: before ' "$LOG" | head -1 | cut -d: -f1)"
marker_at="$(grep -an '\[hello\] linux app: marker ' "$LOG" | head -1 | cut -d: -f1)"
[ -n "$before_at" ] && [ -n "$marker_at" ] && [ "$before_at" -lt "$marker_at" ] \
    || { show_tail; fail "N/order: the app's marker read is not after its zero read"; }
# The RETRY actually ran: the sidecar logs one line per read at 4096, and the
# app reads it once as "before" then again in the poll.
read_count="$(grep -ac '\[APP\] store read off=00001000' "$LOG")"
[ "$read_count" -ge 2 ] \
    || { show_tail; fail "N/retry: the app read offset 4096 only $read_count time(s) — the poll never ran"; }

# G. The cap gate refused the uncovered probe destinations (checked before F,
#    because those lines ARE `import refused` lines by design).
for part in 'manifest dst 0x1000' 'image dst 0x1000'; do
    n="$(grep -a -c "\[BUNDLE\] import refused: AB_REFUSE_CAP ($part not in a caller MEM cap)" "$LOG")"
    [ "$n" = "1" ] \
        || { show_tail; fail "G/cap: expected exactly 1 AB_REFUSE_CAP refusal for '$part', saw $n"; }
done
grep -a -q '\[APP\] cap probe: uncovered manifest address refused, as expected' "$LOG" \
    || { show_tail; fail "G/probe: init did not see the manifest probe refused"; }
grep -a -q '\[APP\] cap probe: uncovered image buffer refused, as expected' "$LOG" \
    || { show_tail; fail "G/probe: init did not see the image probe refused"; }

# H. The over-quota destination — starts inside the image cap, ends past it.
#    The refusing address is the one init named, so this cannot pass on a
#    refusal of some other range.
overq="$(grep -a -o '\[APP\] cap probe: over-quota image dst 0x[0-9a-f]* refused, as expected' "$LOG" | head -1)"
[ -n "$overq" ] \
    || { show_tail; fail "H/probe: init did not see the over-quota image probe refused"; }
overq_dst="$(printf '%s\n' "$overq" | grep -a -o '0x[0-9a-f]*' | head -1)"
n="$(grep -a -c "\[BUNDLE\] import refused: AB_REFUSE_CAP (image dst $overq_dst not in a caller MEM cap)" "$LOG")"
[ "$n" = "1" ] \
    || { show_tail; fail "H/cap: expected exactly 1 AB_REFUSE_CAP refusal for the over-quota dst $overq_dst, saw $n"; }

# I/J. A1c: the store is attached on import and the extent is written through.
#      The attach is durable=1 only when the NVMe queue is up; init imports
#      before it exists, so the RAM-backed line is the documented shape here.
grep -a -q '\[ENV-STORAGE\] attach partition=0 index=7 base=[0-9]* bytes=1048576 .*durable=' "$LOG" \
    || { show_tail; fail "I/attach: the import did not attach init's store (partition 0 index 7, 1 MiB)"; }
grep -a -q '\[APP\] extent written through: 4096 bytes @lba 0 (store index 7' "$LOG" \
    || { show_tail; fail "J/persist: init did not write the staged extent through the store"; }

# K. A taken store index is a NAMED refusal on a real boot.
grep -a -q '\[APP\] store probe: taken index 7 with other bytes refused, as expected' "$LOG" \
    || { show_tail; fail "K/probe: init did not see the taken index refused (or the verb re-placed the live store)"; }
store_refusals="$(grep -a -c '\[BUNDLE\] import refused: AB_REFUSE_STORE (extent attach partition=0 index=7' "$LOG")"
[ "$store_refusals" = "1" ] \
    || { show_tail; fail "K/refusal: expected exactly 1 AB_REFUSE_STORE for the taken index 7, saw $store_refusals"; }

# F. No OTHER refusal anywhere.
grep -a '\[BUNDLE\] import refused' "$LOG" \
    | grep -a -v 'AB_REFUSE_CAP (\(manifest\|image\) dst 0x1000' \
    | grep -a -v "AB_REFUSE_CAP (image dst $overq_dst" \
    | grep -a -v 'AB_REFUSE_STORE (extent attach partition=0 index=7' >/dev/null \
    && { show_tail; fail "F/refused: the kernel refused an import this boot"; }

echo "B OK: kernel bound boot/app.bundle ($bundle_bytes bytes) from the initrd"
echo "C OK: kernel verified it and staged manifest 236 + image $img_bytes (digest agrees with A0)"
echo "D OK: init staged the manifest and handed all $img_bytes bytes to the POSIX sidecar"
echo "E OK: the imported app ran — '[hello] linux app: starting' once, '... done'"
echo "L OK: the POSIX sidecar spawned it through 328 and tracked it"
echo "M OK: the extent reached the app — it read 112e4b6885a2bfdc from /app.store"
echo "N OK: offset 4096 read zero first, then LIVESTOR after the boot's write — the retry path ran (notice in ${notice_ms} ms of a ${ceiling_ms} ms proof ceiling)"
echo "G OK: the cap gate refused both uncovered probe addresses (AB_REFUSE_CAP)"
echo "H OK: the cap gate refused an over-quota image range (AB_REFUSE_CAP image dst $overq_dst)"
echo "I OK: the bundle carried a 4096-byte extent and the store was attached (1 MiB, partition 0 index 7)"
echo "J OK: the staged extent (4096 B) was written through the attached store"
echo "K OK: a taken store index is refused by name (AB_REFUSE_STORE), and init's index 7 is the boot's only store"
echo "F OK: no other import refusal"
echo "app_bundle_import_check: OK (bound, verified, staged, store attached, extent persisted, handed to POSIX, spawned via 328, app ran, store read live)"
