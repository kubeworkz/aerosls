#!/usr/bin/env bash
# linux_exec_musl_probe_check.sh — server-side real-musl check for the
# standard /lib interpreter path (gap #3).
#
# Requires: Docker (with alpine:3.20), make, cargo, readelf, python3, and
# qemu-system-x86_64. Run it from a server scratch tree such as
# /tmp/aerosls-test (no .git needed). It builds the real musl ld.so and a
# real musl hello binary, stages them at /lib/ld-musl-x86_64.so.1 and
# /tmp/e7-std/main with a temporary server-only edit to e7_exec_probe.rs,
# rebuilds the ISO, runs the live exec probe, and checks the boot log for
# MUSL-HELLO-OK and the E7STD/E7EX markers. It restores the edited source
# and removes the temporary binaries on exit; nothing is committed.
set -euo pipefail
cd "$(dirname "$0")/.."

LOG="${MUSL_PROBE_LOG:-/tmp/linux_exec_musl_probe_boot.log}"
WORK="$(mktemp -d /tmp/aerosls-musl-probe.XXXXXX)"
SRC="user/sidecar/src/e7_exec_probe.rs"
LDSO_BIN="user/sidecar/fixtures/__musl_live_ld.so.bin"
HELLO_BIN="user/sidecar/fixtures/__musl_live_hello.bin"
KEEP_PROBE="tests/.musl_live_keep_probe.sh"

for tool in docker make qemu-system-x86_64 readelf python3; do
    command -v "$tool" >/dev/null 2>&1 || {
        echo "ABORT: $tool not found" >&2
        exit 2
    }
done
export PATH="$HOME/.cargo/bin:$PATH"
command -v cargo >/dev/null 2>&1 || {
    echo "ABORT: cargo not found" >&2
    exit 2
}

restore() {
    if [ -f "$WORK/e7_exec_probe.rs.orig" ]; then
        cp "$WORK/e7_exec_probe.rs.orig" "$SRC"
    fi
    rm -f "$LDSO_BIN" "$HELLO_BIN" "$KEEP_PROBE"
    rm -rf "$WORK"
}
trap restore EXIT

cat > "$WORK/hello.c" <<'EOF'
#include <unistd.h>
int main(void) {
    const char a[] = "MUSL-HELLO-OK\n";
    const char b[] = "E7STD-INTERP-OK\n";
    const char c[] = "E7STD-MAIN-OK\n";
    write(1, a, sizeof(a)-1);
    write(1, b, sizeof(b)-1);
    write(1, c, sizeof(c)-1);
    return 0;
}
EOF

echo "[musl-live] building real musl ld.so and hello with alpine:3.20"
docker run --rm -v "$WORK:/work" -w /work alpine:3.20 sh -c '
    set -eu
    apk add --no-cache gcc musl-dev >/dev/null
    gcc -O2 -o std_hello hello.c
    cp /lib/ld-musl-x86_64.so.1 real_ld.so
'
[ -s "$WORK/real_ld.so" ] || { echo "ABORT: real musl ld.so build failed" >&2; exit 1; }
[ -s "$WORK/std_hello" ] || { echo "ABORT: real musl hello build failed" >&2; exit 1; }
if ! readelf -lW "$WORK/std_hello" | grep -qF '/lib/ld-musl-x86_64.so.1'; then
    echo "ABORT: real musl hello does not request /lib/ld-musl-x86_64.so.1" >&2
    exit 1
fi

cp "$WORK/real_ld.so" "$LDSO_BIN"
cp "$WORK/std_hello" "$HELLO_BIN"
cp "$SRC" "$WORK/e7_exec_probe.rs.orig"

python3 - "$SRC" <<'PY'
import sys
p = sys.argv[1]
s = open(p, encoding='utf-8').read()
a = 'static STD_MAIN: &[u8] = include_bytes!("../fixtures/e7_std_main.elf");'
b = '''static STD_MAIN: &[u8] = include_bytes!("../fixtures/e7_std_main.elf");
static REAL_MUSL_LDSO: &[u8] = include_bytes!("../fixtures/__musl_live_ld.so.bin");
static REAL_MUSL_HELLO: &[u8] = include_bytes!("../fixtures/__musl_live_hello.bin");'''
assert a in s, "STD_MAIN include_bytes line not found"
s = s.replace(a, b)
a = 'stage_file(vfs, task, STD_INTERP_PATH, DYN_LDSO)?;'
b = 'stage_file(vfs, task, STD_INTERP_PATH, REAL_MUSL_LDSO)?;'
assert a in s, "STD_INTERP_PATH staging line not found"
s = s.replace(a, b)
a = 'stage_file(vfs, task, STD_MAIN_PATH, STD_MAIN)?;'
b = 'stage_file(vfs, task, STD_MAIN_PATH, REAL_MUSL_HELLO)?;'
assert a in s, "STD_MAIN_PATH staging line not found"
s = s.replace(a, b)
open(p, 'w', encoding='utf-8').write(s)
PY

sed 's/if \[ "$fails" -ne 0 \]; then/if true; then/' \
    tests/linux_exec_probe_check.sh > "$KEEP_PROBE"
chmod +x "$KEEP_PROBE"

echo "[musl-live] rebuilding boot image and ISO with real musl staged"
if ! (make selfhost-bootimage && make x86-iso) >"$WORK/build.log" 2>&1; then
    tail -40 "$WORK/build.log" >&2
    echo "FAIL: boot image or ISO build failed" >&2
    exit 1
fi

echo "[musl-live] running live probe; boot log: $LOG"
set +e
E7EX_LOG="$LOG" bash "$KEEP_PROBE" | tee "$WORK/probe.out"
status=${PIPESTATUS[0]}
set -e
if [ "$status" -ne 0 ]; then
    echo "FAIL: live probe exited $status" >&2
    exit "$status"
fi

for marker in MUSL-HELLO-OK E7STD-INTERP-OK E7STD-MAIN-OK E7STD-WAIT-OK E7EX-OK; do
    if ! tr -d '\r' < "$LOG" | grep -aqF "$marker"; then
        echo "FAIL: $marker is missing from $LOG" >&2
        exit 1
    fi
done
if tr -d '\r' < "$LOG" | grep -aqF 'E7STD-EXEC-FAIL'; then
    echo "FAIL: E7STD-EXEC-FAIL is present in $LOG" >&2
    exit 1
fi

echo "[musl-live] ok: real musl ld.so and hello ran through /lib/ld-musl-x86_64.so.1"
