#!/usr/bin/env bash
# tests/env_console_access_ro_check.sh — proves access(21) with W_OK on a
# read-only aerofs path returns EROFS through a live guest console.
#
# Why this exists:
#   The live tenant guest console has no read-only path: a tenant ramdisk is
#   blank at create and the sidecar formats it as v2 (writable), and the only
#   other mounts are /dev, /tmp (ramfs) and /lib (ramfs). The v1 pre-seeded
#   read-only rootfs belongs to the system POSIX sidecar, which the unified
#   boot does not spawn. So the VFS unit test aerofs_is_read_only covered the
#   EROFS branch, but no guest console ever observed it.
#
#   This guard supplies that console. The test-only sidecar profile
#   `e7_ro_access` seeds a tenant environment's root ramdisk with a minimal
#   v1 aerofs image (read-only) and stages a small probe ELF at
#   /tmp/ro_access_probe. The guard boots that ISO on a private QEMU port,
#   creates one partition and one environment, attaches to the environment
#   console, and sends /tmp/ro_access_probe. The probe calls access(21)
#   directly and prints one marker per call:
#
#     ROACCESS-FOK-OK       access("/root", F_OK) == 0   (path exists)
#     ROACCESS-WOK-EROFS    access("/root", W_OK) == -30 (-EROFS)
#     ROACCESS-TMP-OK       access("/tmp", W_OK) == 0    (writable control)
#
#   The guard also runs `mkdir /rotest` in the same console and requires the
#   read-only filesystem refusal, so the console itself shows the root is
#   read-only. Any ROACCESS-*-BAD marker fails the run.
#
# GUARD-KIND: runtime (needs the build toolchain and QEMU, or a prebuilt ISO
# via RO_ACCESS_ISO).
#
# Teeth: tests/env_console_access_ro_check_smoke.sh — it removes the EROFS
# refusal from Vfs::access, builds a real e7_ro_access ISO from that source,
# and requires this guard to fail (rc=1) naming the missing ROACCESS-WOK-EROFS
# marker; the unmodified guard must pass on the real ISO.
#
# Env knobs:
#   RO_ACCESS_ISO          prebuilt ISO path (skip the build when set)
#   RO_ACCESS_BOOT_ENTRY   1-based grub menu position (default 3 = unified)
#   RO_ACCESS_WINDOW_S     boot wait seconds (default 180)
#   RO_ACCESS_CASE_WAIT_S  seconds to wait for one case's output (default 30)
#
# Exit: 0 pass, 1 fail, 2 abort on missing prerequisite.
set -u
cd "$(dirname "$0")/.." || exit 1

FIX=user/sidecar/fixtures/ro_access_probe.elf
FIX_SRC=user/sidecar/fixtures/ro_access_probe.S
FIX_BLD=user/sidecar/fixtures/build_ro_access_probe.sh
MOD=user/sidecar/src/ro_access_probe.rs
W="$(mktemp -d "${TMPDIR:-/tmp}/roaccess.XXXXXX")"
QPID=""
CATPID=""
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
    kill ${QPID:-} 2>/dev/null
    kill ${CATPID:-} 2>/dev/null
    wait ${QPID:-} 2>/dev/null
    wait ${CATPID:-} 2>/dev/null
    restore_flat
    rm -rf "${W:-}"
}
trap cleanup EXIT
trap 'cleanup; exit 1' TERM INT

fails=0
ok()  { echo "ok:   $1"; }
bad() { echo "FAIL: $1"; fails=$((fails + 1)); }

echo "── source half ────────────────────────────────────────────────"
if [ -s "$FIX" ]; then
    fsize="$(wc -c < "$FIX")"
    magic="$(od -An -tx1 -N4 "$FIX" 2>/dev/null | tr -d ' \n')"
    if [ "$magic" = "7f454c46" ]; then
        ok "probe fixture present ($fsize bytes, ELF magic)"
    else
        bad "$FIX is not an ELF (magic '$magic')"
    fi
    [ "$fsize" -le 65536 ] && ok "probe fixture fits in 64 KiB" \
        || bad "probe fixture is $fsize bytes, over 64 KiB"
else
    bad "$FIX is missing/empty"
fi
[ -s "$FIX_SRC" ] && ok "probe assembly source present" \
    || bad "$FIX_SRC is missing/empty"
grep -qF 'mov     $21, %eax' "$FIX_SRC" 2>/dev/null &&
grep -qF 'ROACCESS-WOK-EROFS' "$FIX_SRC" 2>/dev/null &&
    ok "probe source calls syscall 21 and carries the EROFS marker" \
    || bad "probe source lost the access(21) call or the EROFS marker"
grep -qF -- '-Wl,-Ttext=0x400000' "$FIX_BLD" 2>/dev/null &&
grep -qF -- '-no-pie -static' "$FIX_BLD" 2>/dev/null &&
    ok "probe build script links a static ET_EXEC at 0x400000" \
    || bad "probe build script lost its ELF-shape flags"
grep -qF 'include_bytes!("../fixtures/ro_access_probe.elf")' "$MOD" 2>/dev/null &&
grep -qF 'pub const PROBE_PATH: &str = "/tmp/ro_access_probe";' "$MOD" 2>/dev/null &&
    ok "ro_access_probe.rs embeds the fixture and names /tmp/ro_access_probe" \
    || bad "ro_access_probe.rs lost the fixture include or PROBE_PATH"
grep -qF 'ImageBuilder::new()' user/sidecar/src/boot.rs 2>/dev/null &&
grep -qF 'e7_ro_access' user/sidecar/src/boot.rs 2>/dev/null &&
    ok "boot.rs seeds the v1 read-only root under e7_ro_access" \
    || bad "boot.rs lost the e7_ro_access v1 seed"
grep -qF 'ro_access_probe::stage' user/sidecar/src/entry.rs 2>/dev/null &&
grep -qF 'e7_ro_access' user/sidecar/src/entry.rs 2>/dev/null &&
    ok "entry.rs stages the probe under e7_ro_access" \
    || bad "entry.rs lost the e7_ro_access stage call"
grep -qE '^e7_ro_access = \[\]' user/sidecar/Cargo.toml 2>/dev/null &&
    ok "sidecar Cargo.toml defines the e7_ro_access feature" \
    || bad "sidecar Cargo.toml lacks the e7_ro_access feature"
grep -qF 'pub mod ro_access_probe;' user/sidecar/src/lib.rs 2>/dev/null &&
    ok "lib.rs declares the ro_access_probe module" \
    || bad "lib.rs does not declare ro_access_probe"
grep -qF 'SIDECAR_RO_ACCESS' Makefile 2>/dev/null &&
grep -qF 'x86-iso-ro-access:' Makefile 2>/dev/null &&
    ok "Makefile wires the test-only e7_ro_access profile" \
    || bad "Makefile lost SIDECAR_RO_ACCESS or x86-iso-ro-access"
grep -qF '!user/sidecar/fixtures/ro_access_probe.elf' .gitignore 2>/dev/null &&
    ok "the probe fixture is allowlisted in .gitignore" \
    || bad ".gitignore does not allowlist the probe fixture"

[ "$fails" -eq 0 ] || {
    echo "env_console_access_ro_check: $fails source failure(s)"
    exit 1
}

echo "── live half (boot) ───────────────────────────────────────────"
ISO="${RO_ACCESS_ISO:-}"
if [ -z "$ISO" ]; then
    command -v cargo >/dev/null 2>&1 || {
        echo "ABORT: cargo not found (or set RO_ACCESS_ISO to a prebuilt ISO)" >&2
        exit 2
    }
    backup_flat
    ISO="$W/ro_access.iso"
    CPIO="$W/sidecars_ro_access.cpio"
    echo "=== build: x86-iso-ro-access ==="
    if ! make -j"${JOBS:-$(nproc)}" x86-iso-ro-access \
            RO_ACCESS_CPIO="$CPIO" RO_ACCESS_ISO="$ISO" > "$W/make.log" 2>&1; then
        echo "FAIL: build of the e7_ro_access ISO failed:" >&2
        tail -40 "$W/make.log" >&2
        echo "      build log kept at /tmp/ro_access_make.log" >&2
        cp "$W/make.log" /tmp/ro_access_make.log 2>/dev/null || true
        exit 1
    fi
fi
[ -f "$ISO" ] || { echo "ABORT: $ISO not found" >&2; exit 2; }
command -v qemu-system-x86_64 >/dev/null 2>&1 || { echo "ABORT: qemu-system-x86_64 not installed" >&2; exit 2; }
command -v python3 >/dev/null 2>&1 || { echo "ABORT: python3 not installed" >&2; exit 2; }

ENTRY="${RO_ACCESS_BOOT_ENTRY:-3}"
WINDOW_S="${RO_ACCESS_WINDOW_S:-180}"
CASE_WAIT_S="${RO_ACCESS_CASE_WAIT_S:-30}"
TOKEN=deadbeef01234567cafebabe76543210
PORT="$(bash tests/free_port.sh)" || { echo "ABORT: no free loopback port" >&2; exit 2; }
BASE="http://127.0.0.1:$PORT"
LOG="$W/boot.log"
SER="$W/ser"
mkfifo "$SER.in" "$SER.out" 2>/dev/null || true
cat "$SER.out" > "$LOG" &
CATPID=$!

ACCEL="${QEMU_ACCEL:-}"
if [ -z "$ACCEL" ]; then
    if [ -e /dev/kvm ] && [ -r /dev/kvm ]; then ACCEL="-accel kvm"; else ACCEL="-accel tcg,thread=multi"; fi
fi
qemu-system-x86_64 -cdrom "$ISO" \
    -netdev user,id=net0,hostfwd=tcp:127.0.0.1:$PORT-:3000 \
    -device e1000,netdev=net0,mac=52:54:00:12:34:0c \
    -display none -m 4G -smp 4 -boot d -no-reboot $ACCEL \
    -serial pipe:"$SER" 2>"$W/qemu.err" &
QPID=$!

bash tests/grub_select_kernel_only.sh "$SER.in" "$LOG" "$QPID" "$ENTRY" || {
    bad "could not select grub entry $ENTRY"
    exit 1
}

api() {
    local out="$1"; shift
    : > "$out"
    local t
    for t in 1 2 3 4 5; do
        if curl -sf --max-time 30 -H "Authorization: Bearer $TOKEN" \
                -H "Content-Type: application/json" -o "$out" "$@" 2>/dev/null; then
            return 0
        fi
        sleep 2
    done
    return 1
}
jval() {
    python3 - "$1" "$2" <<'PY' 2>/dev/null
import json, sys
try:
    d = json.load(open(sys.argv[1]))
except Exception:
    print(""); sys.exit(0)
v = d.get(sys.argv[2]) if isinstance(d, dict) else None
print("" if v is None else ("true" if v is True else "false" if v is False else v))
PY
}

ready=0
for _ in $(seq 1 $((WINDOW_S * 2))); do
    if grep -aq "Listening on port 3000" "$LOG" 2>/dev/null && \
       [ "$(grep -ac '\[INIT\] heartbeat' "$LOG" 2>/dev/null)" -ge 5 ]; then
        ready=1
        break
    fi
    kill -0 "$QPID" 2>/dev/null || break
    sleep 0.5
done
if [ "$ready" -ne 1 ]; then
    bad "boot did not become ready within ${WINDOW_S}s"
    tail -10 "$LOG" 2>/dev/null | sed 's/^/      /'
    exit 1
fi
ok "unified boot ready on private port $PORT"

api "$W/p.json" -X POST -d '{"name":"roaccess"}' "$BASE/api/partitions" || true
pid="$(jval "$W/p.json" partition_id)"
if [ -z "$pid" ] || [ "$pid" = "0" ]; then
    bad "partition create failed: $(cat "$W/p.json" 2>/dev/null)"
    exit 1
fi
api "$W/e.json" -X POST -d '{"index":1}' "$BASE/api/partition/$pid/env" || true
eid="$(jval "$W/e.json" env_id)"
if [ -z "$eid" ] || [ "$eid" = "0" ]; then
    bad "environment create failed: $(cat "$W/e.json" 2>/dev/null)"
    exit 1
fi
bound=0
for _ in $(seq 1 120); do
    api "$W/envs.json" "$BASE/api/partition/$pid/env" || true
    if python3 - "$W/envs.json" "$eid" <<'PY'
import json, sys
try: d = json.load(open(sys.argv[1]))
except Exception: sys.exit(1)
for e in d.get("envs", []):
    if str(e.get("env_id")) == sys.argv[2] and e.get("index") is not None:
        sys.exit(0)
sys.exit(1)
PY
    then bound=1; break; fi
    sleep 0.5
done
if [ "$bound" -ne 1 ]; then
    bad "environment console never bound"
    exit 1
fi
ok "partition $pid, env $eid console bound"

OUT=""
drain() {
    api "$W/c.json" "$BASE/api/partition/$pid/env/$eid/console" || true
    if [ "$(jval "$W/c.json" ok)" = "true" ]; then
        local chunk
        chunk="$(python3 - "$W/c.json" <<'PY' 2>/dev/null
import json, sys
try: d = json.load(open(sys.argv[1]))
except Exception: sys.exit(0)
v = d.get("output") if isinstance(d, dict) else None
if isinstance(v, str): sys.stdout.write(v)
PY
)"
        OUT="$OUT$chunk"
    fi
}
wait_out() {
    local marker="$1" secs="$2" start="$3" i
    for i in $(seq 1 $((secs * 2))); do
        drain
        case "${OUT: $start}" in *"$marker"*) return 0 ;; esac
        sleep 0.5
    done
    return 1
}
send() {
    python3 - "$1" > "$W/body.json" <<'PY'
import json, sys
print(json.dumps({"input": sys.argv[1]}))
PY
    local t
    for t in $(seq 1 20); do
        api "$W/s.json" -X POST -d "$(cat "$W/body.json")" \
            "$BASE/api/partition/$pid/env/$eid/console" || true
        if [ "$(jval "$W/s.json" ok)" = "true" ] && \
           [ -n "$(jval "$W/s.json" queued)" ] && [ "$(jval "$W/s.json" queued)" != "0" ]; then
            return 0
        fi
        sleep 1
    done
    return 1
}

drain
for _ in $(seq 1 60); do
    drain
    case "$OUT" in *"# "*) break ;; esac
    sleep 0.5
done
case "$OUT" in
    *"# "*) ok "BusyBox guest shell prompt reached" ;;
    *) bad "no BusyBox shell prompt"; exit 1 ;;
esac

run_case() {
    local name="$1" cmd="$2" expect="$3" start
    drain
    start="${#OUT}"
    if ! send "$cmd"; then
        bad "$name: console refused the line"
        return
    fi
    if wait_out "$expect" "$CASE_WAIT_S" "$start"; then
        ok "$name printed expected output"
    else
        bad "$name did not print '$expect' (command: $cmd)"
        printf '%s\n' "${OUT: $start}" | tail -6 | sed 's/^/      out: /'
    fi
    local i
    for i in $(seq 1 40); do
        drain
        case "${OUT: $start}" in *"# "*) break ;; esac
        sleep 0.25
    done
}

run_case "read-only root refuses mkdir" \
    "mkdir /rotest; echo MKDIR-RC=\$?" "Read-only file system"
run_case "guest probe runs access(21) on the read-only root" \
    "/tmp/ro_access_probe; echo PROBE-RC=\$?" "ROACCESS-WOK-EROFS"

PROBE_OUT="${OUT}"
for marker in ROACCESS-FOK-OK ROACCESS-WOK-EROFS ROACCESS-TMP-OK; do
    case "$PROBE_OUT" in
        *"$marker"*) ok "probe printed $marker" ;;
        *) bad "probe did not print $marker" ;;
    esac
done
case "$PROBE_OUT" in
    *ROACCESS-FOK-BAD*|*ROACCESS-WOK-BAD*|*ROACCESS-TMP-BAD*)
        bad "probe printed a BAD marker (access(21) did not behave as expected)" ;;
    *) ok "probe printed no BAD marker" ;;
esac
case "$PROBE_OUT" in
    *"PROBE-RC=0"*) ok "probe exited with status 0" ;;
    *) bad "probe did not exit with status 0" ;;
esac

if grep -aE '\[FAULT\]|\[KERNEL PANIC\]' "$LOG" >/dev/null 2>&1; then
    bad "the serial log contains a fault or panic line"
else
    ok "the serial log contains no fault or panic line"
fi

echo ""
if [ "$fails" -eq 0 ]; then
    echo "env_console_access_ro_check: 0 failure(s)"
    exit 0
fi
echo "env_console_access_ro_check: $fails failure(s)"
exit 1
