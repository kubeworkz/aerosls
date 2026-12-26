#!/usr/bin/env bash
# tools/busybox_live_host_test_smoke.sh — prove the cleanup path of
# tools/busybox_live_host_test.sh.
#
# Runs the real helper against a tiny temp fixture repo and fake QEMU
# children, then interrupts it with SIGTERM. It checks that:
#   - the capped systemd scope is stopped,
#   - the scratch QEMU child is stopped,
#   - the temp checkout is removed,
#   - an unrelated QEMU process survives.
#
# No real kernel boot is done. Needs Linux with a working systemd scope
# (systemd --user, or root). This is a standalone live-host smoke, not a
# CI source-only test.
#
# Run: bash tools/busybox_live_host_test_smoke.sh
set -u
set -o pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TOOL="$ROOT/tools/busybox_live_host_test.sh"
[ -f "$TOOL" ] || { echo "ABORT: missing $TOOL" >&2; exit 2; }

if [ "$(id -u)" -ne 0 ] && [ -z "${XDG_RUNTIME_DIR:-}" ]; then
    XDG_RUNTIME_DIR="/run/user/$(id -u)"
    export XDG_RUNTIME_DIR
fi
if [ "$(id -u)" -eq 0 ]; then
    SCOPE_CTL=(systemctl)
    timeout 10s systemd-run --scope --quiet true >/dev/null 2>&1 ||
        { echo "ABORT: root systemd scope is unavailable" >&2; exit 2; }
else
    SCOPE_CTL=(systemctl --user)
    timeout 10s systemd-run --user --scope --quiet true >/dev/null 2>&1 ||
        { echo "ABORT: systemd --user scope is unavailable" >&2; exit 2; }
fi

for tool in git tar sha256sum timeout ps; do
    command -v "$tool" >/dev/null 2>&1 || { echo "ABORT: missing $tool" >&2; exit 2; }
done

T="$(mktemp -d "${TMPDIR:-/tmp}/aerosls-busybox-smoke.XXXXXX")" ||
    { echo "ABORT: cannot create temp directory" >&2; exit 2; }
mkdir -p "$T/bin" "$T/repo/tests" "$T/cluster"
SCRATCH_PID=""
UNRELATED_PID=""
UNIT=""
CHECKOUT=""

cleanup() {
    if [ -z "$SCRATCH_PID" ] && [ -s "${T:-}/scratch.pid" ]; then
        SCRATCH_PID="$(cat "$T/scratch.pid" 2>/dev/null || true)"
    fi
    if [ -n "$UNRELATED_PID" ] && kill -0 "$UNRELATED_PID" 2>/dev/null; then
        kill -KILL "$UNRELATED_PID" 2>/dev/null || true
    fi
    if [ -n "$SCRATCH_PID" ] && kill -0 "$SCRATCH_PID" 2>/dev/null; then
        kill -KILL "$SCRATCH_PID" 2>/dev/null || true
    fi
    if [ -n "$UNIT" ] && "${SCOPE_CTL[@]}" show --property=LoadState --value "$UNIT" 2>/dev/null | grep -qx loaded; then
        "${SCOPE_CTL[@]}" stop "$UNIT" 2>/dev/null || true
    fi
    rm -rf "$T"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

cat > "$T/bin/qemu-system-x86_64" <<'EOF'
#!/usr/bin/env bash
trap '' TERM INT HUP
printf '%s\n' "$$" > "${FAKE_QEMU_PIDFILE:?}"
while true; do sleep 1; done
EOF
cat > "$T/bin/qemu-img" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
chmod +x "$T/bin/qemu-system-x86_64" "$T/bin/qemu-img"

cat > "$T/repo/tests/busybox_applets_check.sh" <<'EOF'
#!/usr/bin/env bash
echo "fake busybox check start"
qemu-system-x86_64 -cdrom "$BUSYBOX_ISO_1" -m 4G -smp 4 -display none -serial none &
echo "fake qemu launched pid=$!"
sleep 300
EOF
chmod +x "$T/repo/tests/busybox_applets_check.sh"
(
    cd "$T/repo" || exit 2
    git init -q
    git config user.email smoke@example.com
    git config user.name smoke
    git add tests/busybox_applets_check.sh
    git commit -qm smoke
) || { echo "ABORT: cannot create fixture git repo" >&2; exit 2; }

truncate -s 1M "$T/busybox_1.iso"
truncate -s 1M "$T/busybox_2.iso"

# An unrelated QEMU using a different ISO path. The helper must not touch it.
FAKE_QEMU_PIDFILE="$T/unrelated.pid" "$T/bin/qemu-system-x86_64" \
    -cdrom "$T/cluster/node1.iso" -m 1G -smp 1 >/dev/null 2>&1 &
UNRELATED_PID=$!
disown "$UNRELATED_PID" 2>/dev/null || true
for _ in $(seq 1 10); do [ -s "$T/unrelated.pid" ] && break; sleep 1; done
[ -s "$T/unrelated.pid" ] || { echo "ABORT: unrelated fake QEMU did not start" >&2; exit 2; }

FAKE_QEMU_PIDFILE="$T/scratch.pid" PATH="$T/bin:$PATH" \
    bash "$TOOL" --repo "$T/repo" \
    --iso1 "$T/busybox_1.iso" --iso2 "$T/busybox_2.iso" \
    --results-dir "$T/results" > "$T/wrapper.log" 2>&1 &
WPID=$!

for _ in $(seq 1 15); do
    [ -s "$T/scratch.pid" ] && break
    kill -0 "$WPID" 2>/dev/null || break
    sleep 1
done
if [ ! -s "$T/scratch.pid" ]; then
    echo "FAIL: fake scratch QEMU did not start"
    tail -20 "$T/wrapper.log" 2>/dev/null | sed 's/^/  /'
    exit 1
fi
SCRATCH_PID="$(cat "$T/scratch.pid")"
UNIT="$(sed -n 's/^scope=//p' "$T/results/run-info.txt" 2>/dev/null || true)"
CHECKOUT="$(sed -n 's/^\[busybox-live\] checkout=//p' "$T/wrapper.log" 2>/dev/null | tail -1)"

failed=0
check() {
    if [ "$1" = yes ]; then
        echo "ok:   $2"
    else
        echo "FAIL: $2"
        failed=$((failed + 1))
    fi
}

before=no
if [ -n "$UNIT" ] && "${SCOPE_CTL[@]}" is-active --quiet "$UNIT" 2>/dev/null; then
    before=yes
fi
check "$before" "capped scope is active before interrupt"
check "$([ -n "$CHECKOUT" ] && [ -d "$CHECKOUT" ] && echo yes || echo no)" "temp checkout exists before interrupt"
check "$(kill -0 "$UNRELATED_PID" 2>/dev/null && echo yes || echo no)" "unrelated QEMU is running before interrupt"

kill -TERM "$WPID"
for _ in $(seq 1 45); do
    kill -0 "$WPID" 2>/dev/null || break
    sleep 1
done
if kill -0 "$WPID" 2>/dev/null; then
    check no "helper did not exit after TERM"
    kill -KILL "$WPID" 2>/dev/null || true
fi
wait "$WPID" 2>/dev/null
WRC=$?
check "$([ "$WRC" -eq 143 ] && echo yes || echo no)" "helper exited with 143 after TERM (got $WRC)"
sleep 1

check "$(kill -0 "$SCRATCH_PID" 2>/dev/null && echo no || echo yes)" "scratch QEMU child is stopped"
if [ -n "$UNIT" ]; then
    check "$("${SCOPE_CTL[@]}" is-active --quiet "$UNIT" 2>/dev/null && echo no || echo yes)" "capped scope is inactive"
    check "$("${SCOPE_CTL[@]}" show --property=LoadState --value "$UNIT" 2>/dev/null | grep -qx loaded && echo no || echo yes)" "capped scope is unloaded"
else
    check no "capped scope name was recorded"
fi
check "$([ -n "$CHECKOUT" ] && [ ! -d "$CHECKOUT" ] && echo yes || echo no)" "temp checkout is removed"
check "$(kill -0 "$UNRELATED_PID" 2>/dev/null && echo yes || echo no)" "unrelated QEMU survived"

echo
if [ "$failed" -eq 0 ]; then
    echo "busybox_live_host_test_smoke: PASS"
    exit 0
fi
tail -30 "$T/wrapper.log" 2>/dev/null | sed 's/^/  /'
echo "busybox_live_host_test_smoke: $failed failure(s)"
exit 1
