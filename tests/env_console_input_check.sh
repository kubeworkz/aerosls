#!/usr/bin/env bash
# tests/env_console_input_check.sh — regression guard for the environment
# console's JSON input path and the added BusyBox applets.
#
# Why this exists:
#   POST /api/partition/{id}/env/{env_id}/console carries {"input":"..."}.
#   json_str() (net/http.c) copies raw bytes up to the next literal quote and
#   does not decode JSON escapes. A real JSON encoder sends \" for a double
#   quote, \\ for a backslash, and \n for a newline. That made quoted sed
#   commands arrive truncated and made printf escapes reach BusyBox as a
#   doubled backslash. The route now uses json_str_unescape(); this guard
#   proves the bytes reach BusyBox ash unchanged.
#
# Static half:
#   - the fixture is present and fits the 256 KiB tail reserve;
#   - console_shell.rs APPLETS lists grep, sed, awk, sort, cut, tr, uniq, tee;
#   - the fixture builder enables those applets;
#   - on Linux x86_64, the fixture itself runs each added applet.
#
# Live half:
#   Boots the unified ISO on a private QEMU port (no live cluster touched),
#   creates one partition and one environment, and sends commands through
#   the HTTP console with real JSON escaping:
#     - printf escapes:  printf 'aa\nbb\ncc\n' | grep bb
#     - double quotes:   printf 'foo foo\n' | sed "s/foo/BAR/g"
#     - awk fields:      printf '7 5\n' | awk '{print $1*$2}'
#     - literal \" and \\ inside a double-quoted argument
#     - sort, cut, tr, uniq, tee (and tee's file through cat)
#   It asserts each expected output appears, no literal \n is left in the
#   output, and no applet task reports ENOSYS/refusal/fault.
#
# GUARD-KIND: runtime (needs the built ISO + QEMU).
#
# Teeth: tests/env_console_input_check_smoke.sh — a fixture with an applet
# missing must fail the source half, ECI_TOOTH=no-unescape must fail the
# live cases, and the unmodified guard must pass on the real boot.
#
# Env knobs:
#   ECI_ISO         path to the ISO (default sls_operating_system.iso)
#   ECI_BOOT_ENTRY  1-based grub menu position (default 3 = unified)
#   ECI_WINDOW_S    boot wait seconds (default 180)
#   ECI_CASE_WAIT_S seconds to wait for one case's output (default 25)
#   ECI_TOOTH       smokes only: no-unescape — send the raw JSON escape text
#                   (as the old json_str() path delivered it) instead of the
#                   decoded command, so the live cases must go red.
#
# Exit: 0 pass, 1 fail, 2 abort on missing prerequisite.
set -u
cd "$(dirname "$0")/.." || exit 1

ISO="${ECI_ISO:-sls_operating_system.iso}"
ENTRY="${ECI_BOOT_ENTRY:-3}"
WINDOW_S="${ECI_WINDOW_S:-180}"
CASE_WAIT_S="${ECI_CASE_WAIT_S:-25}"
FIX=user/sidecar/fixtures/busybox_minimal.elf
SRC=user/sidecar/src/console_shell.rs
BLD=user/sidecar/fixtures/build_busybox_minimal.sh
W="$(mktemp -d "${TMPDIR:-/tmp}/eci.XXXXXX")"
QPID=""
CATPID=""
cleanup() {
    kill ${QPID:-} 2>/dev/null
    kill ${CATPID:-} 2>/dev/null
    wait ${QPID:-} 2>/dev/null
    wait ${CATPID:-} 2>/dev/null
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
    if [ "$fsize" -le 262144 ]; then
        ok "fixture present ($fsize bytes, fits 256 KiB reserve)"
    else
        bad "fixture is $fsize bytes, over the 256 KiB reserve"
    fi
else
    bad "$FIX is missing/empty"
fi

applet_block="$(sed -n '/pub const APPLETS/,/];/p' "$SRC" 2>/dev/null)"
for a in grep sed awk sort cut tr uniq tee; do
    if grep -qF "\"$a\"" <<< "$applet_block"; then
        ok "console_shell.rs APPLETS lists $a"
    else
        bad "console_shell.rs APPLETS lost $a"
    fi
done

if grep -qF 'GREP SED AWK SORT CUT TR UNIQ TEE' "$BLD" 2>/dev/null; then
    ok "build_busybox_minimal.sh enables GREP SED AWK SORT CUT TR UNIQ TEE"
else
    bad "build_busybox_minimal.sh lost one of the added applet configs"
fi

if [ "$(uname -s 2>/dev/null)" = Linux ] && [ "$(uname -m 2>/dev/null)" = x86_64 ] && [ -s "$FIX" ]; then
    BT="$W/bbhost"
    mkdir -p "$BT"
    cp "$FIX" "$BT/bb"
    chmod +x "$BT/bb"
    for a in grep sed awk sort cut tr uniq tee; do ln -sf bb "$BT/$a"; done
    if printf 'x\n' | "$BT/grep" x > "$W/h.out" 2>/dev/null && grep -qxF x "$W/h.out" && \
       printf 'x\n' | "$BT/sed" s/x/y/ > "$W/h.out" 2>/dev/null && grep -qxF y "$W/h.out" && \
       "$BT/awk" 'BEGIN{print 7}' > "$W/h.out" 2>/dev/null && grep -qxF 7 "$W/h.out" && \
       printf 'b\na\n' | "$BT/sort" > "$W/h.out" 2>/dev/null && [ "$(tr '\n' ' ' < "$W/h.out")" = "a b " ] && \
       printf 'a:b\n' | "$BT/cut" -d: -f2 > "$W/h.out" 2>/dev/null && grep -qxF b "$W/h.out" && \
       printf 'a\n' | "$BT/tr" a-z A-Z > "$W/h.out" 2>/dev/null && grep -qxF A "$W/h.out" && \
       printf 'a\na\n' | "$BT/uniq" -c > "$W/h.out" 2>/dev/null && grep -qF '2 a' "$W/h.out" && \
       printf 't\n' | "$BT/tee" "$W/h.tee" > /dev/null 2>&1 && grep -qxF t "$W/h.tee"; then
        ok "fixture runs grep, sed, awk, sort, cut, tr, uniq and tee on the host"
    else
        bad "fixture failed a host applet run (an applet is missing from the binary)"
    fi
else
    echo "note: host fixture applet run skipped (not Linux x86_64)"
fi

if [ "$fails" -ne 0 ]; then
    echo "env_console_input_check: $fails source failure(s) before boot"
    exit 1
fi

echo "── live half (boot) ───────────────────────────────────────────"
[ -f "$ISO" ] || { echo "ABORT: $ISO missing — build it with make x86-iso" >&2; exit 2; }
command -v qemu-system-x86_64 >/dev/null 2>&1 || { echo "ABORT: qemu-system-x86_64 not installed" >&2; exit 2; }
command -v python3 >/dev/null 2>&1 || { echo "ABORT: python3 not installed" >&2; exit 2; }

LOG="$W/boot.log"
SER="$W/ser"
TOKEN=deadbeef01234567cafebabe76543210
PORT="$(bash tests/free_port.sh)" || { echo "ABORT: no free loopback port" >&2; exit 2; }
BASE="http://127.0.0.1:$PORT"
mkfifo "$SER.in" "$SER.out" 2>/dev/null || true
cat "$SER.out" > "$LOG" &
CATPID=$!

ACCEL="${QEMU_ACCEL:-}"
if [ -z "$ACCEL" ]; then
    if [ -e /dev/kvm ] && [ -r /dev/kvm ]; then ACCEL="-accel kvm"; else ACCEL="-accel tcg,thread=multi"; fi
fi
qemu-system-x86_64 -cdrom "$ISO" \
    -netdev user,id=net0,hostfwd=tcp:127.0.0.1:$PORT-:3000 \
    -device e1000,netdev=net0,mac=52:54:00:12:34:0b \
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

api "$W/p.json" -X POST -d '{"name":"eci"}' "$BASE/api/partitions" || true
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
    if [ "${ECI_TOOTH:-}" = "no-unescape" ]; then
        python3 - "$1" > "$W/body.json" <<'PY'
import json, sys
raw = json.dumps(sys.argv[1])[1:-1]
print(json.dumps({"input": raw}))
PY
    else
        python3 - "$1" > "$W/body.json" <<'PY'
import json, sys
print(json.dumps({"input": sys.argv[1]}))
PY
    fi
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
    *"# "*) ok "BusyBox shell prompt reached" ;;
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

run_case "JSON printf escapes through grep" "printf 'aa\nbb\ncc\n' | grep bb" "bb"
run_case "JSON double quotes through sed" "printf 'foo foo\n' | sed \"s/foo/BAR/g\"" "BAR BAR"
run_case "JSON awk fields" "printf '7 5\n' | awk '{print \$1*\$2}'" "35"
run_case "JSON escaped quote and backslash" 'printf "%s\n" "q\"b\\s"' 'q"b\s'
run_case "sort applet" "printf 'c\na\nb\n' | sort" "a
b
c"
run_case "cut applet" "printf 'x:y:z\n' | cut -d: -f2" "y"
run_case "tr applet" "printf 'abc\n' | tr a-z A-Z" "ABC"
run_case "uniq applet" "printf 'a\na\nb\n' | uniq -c" "2 a"
run_case "tee applet stdout" "printf 'TEE-OK\n' | tee /tmp/eci_tee.out" "TEE-OK"
run_case "tee applet file via cat" "cat /tmp/eci_tee.out" "TEE-OK"

case "$OUT" in
    *'\n'*) bad "literal backslash-n appeared in console output (printf escapes were not decoded)" ;;
    *) ok "no literal backslash-n in console output" ;;
esac
if grep -aE 'child=busybox.*(-> ENOSYS|refused|FAILED)|\[FAULT\]' "$LOG" >/dev/null 2>&1; then
    bad "a BusyBox applet hit a syscall refusal, ENOSYS, or fault"
    grep -aE 'child=busybox.*(-> ENOSYS|refused|FAILED)|\[FAULT\]' "$LOG" | tail -10 | sed 's/^/      /'
else
    ok "no BusyBox applet syscall failure in the serial log"
fi
if grep -aE 'child=busybox\.sh\.[0-9]+(\.[0-9]+)? exit_group status=0' "$LOG" | grep -q .; then
    ok "BusyBox applet tasks exited with status 0"
else
    bad "no BusyBox applet task exit status=0 in the serial log"
fi

echo ""
if [ "$fails" -eq 0 ]; then
    echo "env_console_input_check: 0 failure(s)"
    exit 0
fi
echo "env_console_input_check: $fails failure(s)"
exit 1
