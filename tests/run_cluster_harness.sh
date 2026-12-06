#!/usr/bin/env bash
# run_cluster_harness.sh — exercises run-cluster.sh against stub tooling.
#
# ─── Why a harness rather than a real run ─────────────────────────────────
# run-two-nodes.sh shipped for months carrying "has never actually been
# run", and when it finally was it failed three ways at once -- the worst
# being that it printed "Both instances launched" with two PIDs for a node
# that had already exited. This launcher is strictly more machinery: N
# nodes, N ISOs, N ports, teardown. Shipping it unexercised would be
# repeating the mistake with more surface.
#
# So: stub `qemu-system-x86_64`, `grub-mkrescue`, `make` and `qemu-img` on
# PATH, and drive the real script. The two properties worth the most here
# are the ones a casual read would not catch:
#
#   - each node's ISO carries ITS OWN node= id     (scenario 3)
#   - a partial failure tears down what came up    (scenario 5)
#
# The second is the one that bites in practice. Node 4 of 4 failing must
# not leave three orphaned QEMUs holding console ports.
#
# Run:  bash tests/run_cluster_harness.sh
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# A `python3` that actually runs: on Windows, PATH's python3 is the Store
# alias (exit 49), and the three port-holding scenarios below would then be
# skipped by their own `command -v python3` gate -- a PASS over fewer cases.
. "$ROOT/tests/usable_python.sh" || exit 2
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin" "$T/net"
cp "$ROOT/run-cluster.sh" "$T/"
chmod +x "$T/run-cluster.sh"
# The script reads the node cap out of this header rather than hardcoding
# it; give it a real one to read.
cp "$ROOT/net/consensus.h" "$T/net/"

passed=0; failed=0
check() {
    if [ "$1" = "yes" ]; then echo "ok:   $2"; passed=$((passed+1))
    else echo "FAIL: $2"; failed=$((failed+1)); fi
}
has()   { case "$2" in *"$1"*) echo yes;; *) echo no;; esac; }
hasnt() { case "$2" in *"$1"*) echo no;; *) echo yes;; esac; }
# All of the given needles present. `$(has a "$x")$(has b "$x")` looked like
# an AND and is actually string concatenation -- "yesyes" is not "yes", so
# such a check can only ever fail. Found by this harness's own first run.
hasall() {
    local hay="$1"; shift
    for n in "$@"; do case "$hay" in *"$n"*) ;; *) echo no; return;; esac; done
    echo yes
}

cat > "$T/bin/make" <<'EOF'
#!/bin/bash
touch my_sls_kernel.bin
EOF
cat > "$T/bin/qemu-img" <<'EOF'
#!/bin/bash
touch "$3" 2>/dev/null || true
EOF
# Records the grub.cfg it was handed, so the per-node identity can be
# checked -- that generated file is the entire Phase 1 linkage.
cat > "$T/bin/grub-mkrescue" <<'EOF'
#!/bin/bash
out=""; stage=""
while [ $# -gt 0 ]; do
  case "$1" in
    -o) out="$2"; shift 2 ;;
    --modules=*) shift ;;
    *) stage="$1"; shift ;;
  esac
done
[ -n "$stage" ] && cat "$stage/boot/grub/grub.cfg" >> "${STUB_GRUB_LOG:-/dev/null}"
touch "$out"
EOF
# Appends its argv, one line per invocation, so per-node differences are
# visible. Fails on -display gtk exactly as a headless host does.
cat > "$T/bin/qemu-system-x86_64" <<'EOF'
#!/bin/bash
if [ "${1:-}" = "-display" ] && [ "${2:-}" = "help" ]; then
  printf 'Available display backend types:\nnone\ngtk\nvnc\n'; exit 0
fi
for a in "$@"; do
  [ "$a" = "gtk" ] && { echo "gtk initialization failed" >&2; exit 1; }
done
echo "$@" >> "${STUB_ARGV_LOG:-/dev/null}"
# STUB_FAIL_NODE: this node id refuses to start, to exercise partial failure.
if [ -n "${STUB_FAIL_NODE:-}" ]; then
  for a in "$@"; do
    case "$a" in
      *"node${STUB_FAIL_NODE}.iso") echo "simulated failure on node ${STUB_FAIL_NODE}" >&2; exit 1 ;;
    esac
  done
fi
# exec, not a plain call: without it the stub shell forks `sleep` and dies
# on kill while the orphaned sleep lives on -- still holding the stdout pipe
# a command substitution is waiting to close, which hangs the caller for the
# full 300s. Real QEMU is one process and is killable; this makes the stub
# behave the same way. (Found by this harness hanging on scenario 5.)
exec sleep 300
EOF
chmod +x "$T/bin"/*
export PATH="$T/bin:$PATH"
# The launcher settles once for all nodes rather than once per node, so a
# short settle here is faithful, not a shortcut -- the stub QEMU either
# execs and sleeps, or exits immediately.
export AEROSLS_SETTLE=1

# Model a host with room to spare. Scenarios 1-7 test the launcher's
# MECHANICS -- ports, ISOs, teardown -- and would otherwise be gated by
# whatever machine happens to run this suite. (They were, the first time
# capacity checking landed: this sandbox has ~2.5 GiB available, so every
# multi-node scenario was correctly refused.) Scenario 8 overrides these
# per-case to test the sizing itself.
export AEROSLS_HOST_CORES=8
export AEROSLS_HOST_MEM_MB=32000
export AEROSLS_HOST_DISK_MB=200000

# ─── the console-log symlink, on a host that has no symlinks ───────────────
# start_node() stages each console log off the repo filesystem and leaves
# cluster/nodeN.log as a symlink to it (a 9p logfile costs the guest 2.7x its
# heartbeat). On MSYS there is no symlink to make: with no Developer Mode,
# `ln -s` is a COPY fallback -- `ln -s` of an existing file leaves a plain
# 0-byte regular file, and of a file that does not exist yet it fails with
# `No such file or directory`. QEMU has not created the staged log when the
# link is made, so the launcher dies there, before writing cluster.pids, and
# every launch check below reports "nodes do not come up" for a reason that
# has nothing to do with launching. Pre-creating the staged targets lets the
# SAME `ln -s` succeed as that copy, so the launcher's own path is driven
# unchanged; no check here reads log bytes.
export AEROSLS_LOG_STAGING="$T/logs"
mkdir -p "$AEROSLS_LOG_STAGING"
for _n in $(seq 1 8); do   # CLUSTER_NODE_MAX: no launch is refused below it
    : > "$AEROSLS_LOG_STAGING/node$_n.log"
done

run() { (cd "$T" && env -u DISPLAY -u WAYLAND_DISPLAY "$@" 2>&1); }

# Starts the launcher in the BACKGROUND and waits for it to report N nodes.
#
# Running it under `timeout` in the foreground does not work: the launcher
# ends in `wait`, so timeout's TERM lands on it, fires the teardown trap and
# removes the pid file -- correct behaviour, and it destroys exactly the
# state the next checks want to look at. A real operator starts it and
# leaves it running, which is what this does.
LAUNCH_PID=""
launch_bg() {
    local want="$1"; shift
    local up=0
    : > "$T/launch.out"
    ( cd "$T" && env -u DISPLAY -u WAYLAND_DISPLAY ./run-cluster.sh "$@" \
        >"$T/launch.out" 2>&1 ) &
    LAUNCH_PID=$!
    # Phase 1: the launcher has recorded all N nodes.
    for _ in $(seq 1 60); do
        if [ -f "$T/cluster/cluster.pids" ] && \
           [ "$(wc -l < "$T/cluster/cluster.pids" 2>/dev/null || echo 0)" -ge "$want" ]; then
            up=1; break
        fi
        kill -0 "$LAUNCH_PID" 2>/dev/null || return 1   # it exited early
        sleep 0.5
    done
    [ "$up" -eq 1 ] || return 1

    # Phase 2: the launcher's own "N nodes up and confirmed running" banner.
    #
    # The pid file is written BEFORE the banner is printed, so returning as
    # soon as the pid file has N lines hands the caller an output file the
    # banner may not have reached yet. That is not hypothetical: the first CI
    # run that failed here failed clause 11's "3 nodes come up" on the text
    # alone, while every argv/grub assertion from that same launch passed --
    # so the cluster really was up and only the capture was early. Wait for
    # the launcher's evidence rather than for a fixed settle (the same shape
    # as the signal probe's fixed-settle fix). Bounded, and still fails fast
    # if the launcher itself exits.
    for _ in $(seq 1 150); do
        grep -qF "$want nodes up and confirmed running" "$T/launch.out" 2>/dev/null && return 0
        kill -0 "$LAUNCH_PID" 2>/dev/null || return 1
        sleep 0.2
    done
    return 1
}

# The banner is NOT the end of the launcher's output. It goes on to list the
# consoles, the dashboard handover (the exact AEROSLS_NODES line scenario 11b
# asserts) and finally the Ctrl-C hint -- all before its own `wait`. Returning
# at the banner handed one capture a file that stopped mid-trailer, which is
# how 11b failed with the line present moments later (measured: 1 run in 3 on
# this host, whose writes land in bursts). Waiting for that last line is the
# same discipline as waiting for the banner instead of a fixed settle: it is
# the launcher's own "I have finished printing" evidence.
finish_printing() {
    for _ in $(seq 1 100); do
        grep -qF 'Ctrl-C stops the cluster' "$T/launch.out" 2>/dev/null && return 0
        kill -0 "$LAUNCH_PID" 2>/dev/null || return 1
        sleep 0.1
    done
    return 1
}
launch_wait_exit() {
    for _ in $(seq 1 60); do
        kill -0 "$LAUNCH_PID" 2>/dev/null || return 0
        sleep 0.5
    done
    return 1
}

echo "=== run-cluster.sh against stub tooling ==="
echo

# ═══ 1: --dry-run builds and launches nothing ════════════════════════════
echo "-- 1: --dry-run --"
export STUB_ARGV_LOG="$T/argv1.txt"; : > "$STUB_ARGV_LOG"
OUT="$(run timeout 20 ./run-cluster.sh --nodes 3 --dry-run)"
check "$(has 'nodes            3' "$OUT")" "the plan states the node count"
check "$(has 'shared, all nodes' "$OUT")" "...and that the segment is shared"
check "$(hasall "$OUT" 'node=1' 'node=2' 'node=3')" \
      "each node's identity is shown"
check "$(has '12341' "$OUT")" "console ports are shown"
check "$([ ! -s "$STUB_ARGV_LOG" ] && echo yes || echo no)" \
      "*** --dry-run launches nothing ***"
check "$([ ! -d "$T/cluster" ] && echo yes || echo no)" \
      "*** ...and builds nothing -- no ISOs for a run that will not happen ***"

# ═══ 2: the node cap is read from the source, not hardcoded ══════════════
echo
echo "-- 2: the CLUSTER_NODE_MAX cap --"
OUT="$(run timeout 20 ./run-cluster.sh --nodes 9 --dry-run)"; RC=$?
check "$(has 'out of range' "$OUT")" "*** 9 nodes is refused (cap is 8) ***"
check "$(has 'CLUSTER_NODE_MAX' "$OUT")" "...naming where the cap comes from"
check "$(has 'never join' "$OUT")" \
      "*** ...and why it matters: cluster_init() would refuse the id and the "\
"node would boot STANDALONE, looking fine ***"
check "$(has 'protocol limit, not this host' "$OUT")" \
      "*** ...distinguished from a host limit -- no machine holds 9 ***"
check "$([ "$RC" -ne 0 ] && echo yes || echo no)" "exits non-zero"

OUT="$(run timeout 20 ./run-cluster.sh --nodes 0 --dry-run)"
check "$(has 'out of range' "$OUT")" "zero nodes is refused"
OUT="$(run timeout 20 ./run-cluster.sh --nodes two --dry-run)"
check "$(has 'whole number' "$OUT")" "a non-numeric count is refused"

# Raising the cap in the header raises the launcher's, with no edit here.
sed -i 's/#define CLUSTER_NODE_MAX 8/#define CLUSTER_NODE_MAX 16/' "$T/net/consensus.h"
OUT="$(run timeout 20 ./run-cluster.sh --nodes 9 --dry-run)"
check "$(hasnt 'out of range' "$OUT")" \
      "*** raising the cap in consensus.h raises the launcher's, unedited ***"
sed -i 's/#define CLUSTER_NODE_MAX 16/#define CLUSTER_NODE_MAX 8/' "$T/net/consensus.h"

# ═══ 3: every node gets its own identity ═════════════════════════════════
echo
echo "-- 3: per-node boot media --"
export STUB_ARGV_LOG="$T/argv3.txt"; : > "$STUB_ARGV_LOG"
export STUB_GRUB_LOG="$T/grub3.txt"; : > "$STUB_GRUB_LOG"
launch_bg 3 --nodes 3
OUT="$(cat "$T/launch.out")"
check "$(has '3 nodes up and confirmed running' "$OUT")" "3 nodes come up"

GRUB="$(cat "$T/grub3.txt" 2>/dev/null)"
check "$(hasall "$GRUB" 'node=1' 'node=2' 'node=3')" \
      "*** the generated grub.cfg carries node=1, node=2 and node=3 ***"
check "$([ "$(grep -c 'multiboot2 /boot/my_sls_kernel.bin node=' "$T/grub3.txt")" = 3 ] && echo yes || echo no)" \
      "*** exactly three distinct boot lines -- one ISO cannot say two things ***"
check "$(hasnt 'node=4' "$GRUB")" "...and no fourth"

ARGV="$(cat "$T/argv3.txt")"
check "$([ "$(grep -c 'mcast=239' "$T/argv3.txt")" = 3 ] && echo yes || echo no)" \
      "*** all three join the SAME segment ***"
check "$([ "$(grep -oE 'mac=52:54:00:AE:51:[0-9a-f]{2}' "$T/argv3.txt" | sort -u | wc -l)" = 3 ] && echo yes || echo no)" \
      "*** each node gets a DISTINCT MAC -- the self-echo guard keys on it ***"
check "$([ "$(grep -oE 'port=1234[0-9]' "$T/argv3.txt" | sort -u | wc -l)" = 3 ] && echo yes || echo no)" \
      "...and a distinct console port"
check "$(has 'smp 1' "$ARGV")" "one vCPU per node by default"
check "$(has 'telnet=on' "$ARGV")" "the console is interactive, not write-only"
check "$(has 'host=127.0.0.1' "$ARGV")" "...bound to loopback only"

check "$([ -f "$T/cluster/cluster.pids" ] && echo yes || echo no)" "a pid file is written"
check "$([ "$(wc -l < "$T/cluster/cluster.pids")" = 3 ] && echo yes || echo no)" \
      "...with one line per node"

# ═══ 4: --stop tears it down ═════════════════════════════════════════════
echo
echo "-- 4: --stop --"
OUT="$(run timeout 20 ./run-cluster.sh --stop)"
check "$(has 'stopped 3' "$OUT")" "*** --stop stops all three ***"
check "$([ ! -f "$T/cluster/cluster.pids" ] && echo yes || echo no)" \
      "...and clears the pid file"
check "$(launch_wait_exit && echo yes || echo no)" \
      "*** ...and the launcher itself returns rather than hanging in wait ***"
OUT="$(run timeout 20 ./run-cluster.sh --stop)"
check "$(has 'no cluster to stop' "$OUT")" "a second --stop is a clean no-op"

# ═══ 5: a partial failure must not orphan the survivors ══════════════════
echo
echo "-- 5: node 3 of 4 fails --"
export STUB_ARGV_LOG="$T/argv5.txt"; : > "$STUB_ARGV_LOG"
export STUB_FAIL_NODE=3
OUT="$(run timeout 25 ./run-cluster.sh --nodes 4)"; RC=$?
unset STUB_FAIL_NODE
check "$(has 'node 3 failed to start' "$OUT")" "*** the failing node is named ***"
check "$(has 'simulated failure on node 3' "$OUT")" \
      "*** QEMU's own stderr is shown, so the cause is visible ***"
check "$(has 'tearing down the 3 node' "$OUT")" \
      "*** the 3 nodes that DID come up are torn down, not orphaned ***"
check "$(has '1 of 4 node' "$OUT")" \
      "...and the count of failures is stated up front"
check "$(hasnt 'nodes up and confirmed running' "$OUT")" \
      "*** success is NOT claimed ***"
check "$([ "$RC" -ne 0 ] && echo yes || echo no)" "exits non-zero"
check "$([ ! -f "$T/cluster/cluster.pids" ] && echo yes || echo no)" \
      "...and leaves no pid file pointing at dead processes"

# ═══ 6: a live cluster is not double-started ═════════════════════════════
echo
echo "-- 6: refusing to start on top of a running cluster --"
export STUB_ARGV_LOG="$T/argv6.txt"; : > "$STUB_ARGV_LOG"
launch_bg 2 --nodes 2
OUT="$(run timeout 20 ./run-cluster.sh --nodes 2)"; RC=$?
check "$(has 'still up' "$OUT")" "*** a second launch is refused while nodes run ***"
check "$(has -- '--stop' "$OUT")" "...and says how to clear it"
check "$([ "$RC" -ne 0 ] && echo yes || echo no)" "exits non-zero"
run timeout 20 ./run-cluster.sh --stop >/dev/null; launch_wait_exit

# ═══ 7: headless, and a busy console port ════════════════════════════════
echo
echo "-- 7: environment --"
OUT="$(run timeout 20 ./run-cluster.sh --nodes 2 --dry-run)"
check "$(has 'display          none' "$OUT")" \
      "*** headless picks -display none, not the gtk that fails ***"

if command -v python3 >/dev/null 2>&1; then
    python3 -c "
import socket,time
s=socket.socket(); s.setsockopt(socket.SOL_SOCKET,socket.SO_REUSEADDR,1)
s.bind(('127.0.0.1',12342)); s.listen(1); time.sleep(6)" 2>/dev/null &
    HOLDER=$!
    sleep 1
    OUT="$(run timeout 20 ./run-cluster.sh --nodes 3)"
    kill "$HOLDER" 2>/dev/null || true
    check "$(has 'console port 12342' "$OUT")" "a held console port is named"
    check "$(has 'node 2' "$OUT")" "...along with whose it is"
    check "$(hasnt 'Building the kernel' "$OUT")" \
          "*** ...and caught BEFORE building anything ***"
fi

# ═══ 8: capacity sizing ══════════════════════════════════════════════════
# Pure arithmetic over detected inputs, which is exactly why it is testable
# without a big machine: the detection is overridable, so a 4-core/15 GiB
# server can be modelled here.
echo
echo "-- 8: host capacity and --nodes auto --"
SERVER="AEROSLS_HOST_CORES=4 AEROSLS_HOST_MEM_MB=15000 AEROSLS_HOST_DISK_MB=109000"

OUT="$(cd "$T" && env -u DISPLAY -u WAYLAND_DISPLAY AEROSLS_HOST_CORES=4 \
      AEROSLS_HOST_MEM_MB=15000 AEROSLS_HOST_DISK_MB=109000 \
      timeout 20 ./run-cluster.sh --nodes auto --dry-run 2>&1)"
check "$(has 'auto -> 8' "$OUT")"       "*** a 4-core/15 GiB host sizes to 8 nodes ***"
check "$(has 'bound by the roster cap' "$OUT")"       "*** ...bound by CLUSTER_NODE_MAX, not by the hardware ***"
check "$(has 'by memory          12' "$OUT")" "the memory bound is shown (12)"
check "$(has 'CPU (advisory)' "$OUT")"       "*** CPU is ADVISORY, not a hard bound -- idle nodes halt ***"
check "$(has '3 busy nodes' "$OUT")"       "...and says how many could be busy at once, which is the real risk"

# Memory binding rather than the roster cap.
OUT="$(cd "$T" && env -u DISPLAY -u WAYLAND_DISPLAY AEROSLS_HOST_CORES=8 \
      AEROSLS_HOST_MEM_MB=6000 AEROSLS_HOST_DISK_MB=109000 \
      timeout 20 ./run-cluster.sh --nodes auto --dry-run 2>&1)"
check "$(has 'auto -> 3' "$OUT")" "a 6 GiB host sizes to 3 at 1 GiB each"
check "$(has 'bound by memory' "$OUT")" "...and names memory as the binding constraint"

# Disk binding -- the one an operator would not guess.
OUT="$(cd "$T" && env -u DISPLAY -u WAYLAND_DISPLAY AEROSLS_HOST_CORES=8 \
      AEROSLS_HOST_MEM_MB=64000 AEROSLS_HOST_DISK_MB=25000 \
      timeout 20 ./run-cluster.sh --nodes auto --dry-run 2>&1)"
check "$(has 'auto -> 2' "$OUT")" "plenty of RAM but little disk sizes to 2"
check "$(has 'bound by free disk' "$OUT")" "...and names disk"

# An explicit count over capacity is refused, not clamped.
OUT="$(cd "$T" && env -u DISPLAY -u WAYLAND_DISPLAY AEROSLS_HOST_CORES=8 \
      AEROSLS_HOST_MEM_MB=6000 AEROSLS_HOST_DISK_MB=109000 \
      timeout 20 ./run-cluster.sh --nodes 8 --dry-run 2>&1)"; RC=$?
check "$(has 'exceeds this host' "$OUT")"       "*** an explicit 8 on a 3-node host is REFUSED ***"
check "$(hasnt 'nodes            8' "$OUT")"       "*** ...not silently clamped to 3, which would waste an afternoon ***"
check "$([ "$RC" -ne 0 ] && echo yes || echo no)" "exits non-zero"

OUT="$(cd "$T" && env -u DISPLAY -u WAYLAND_DISPLAY AEROSLS_HOST_CORES=8 \
      AEROSLS_HOST_MEM_MB=6000 AEROSLS_HOST_DISK_MB=109000 \
      timeout 20 ./run-cluster.sh --nodes 8 --force --dry-run 2>&1)"
check "$(has 'nodes            8' "$OUT")" "--force proceeds anyway"

# A host too small for even one node must blame the host, not the roster.
OUT="$(cd "$T" && env -u DISPLAY -u WAYLAND_DISPLAY AEROSLS_HOST_MEM_MB=2500 \
      AEROSLS_HOST_DISK_MB=109000 timeout 20 ./run-cluster.sh --nodes auto --dry-run 2>&1)"
check "$(has 'room for 0 nodes' "$OUT")" "a host too small says so plainly"
check "$(hasnt 'CLUSTER_NODE_MAX' "$OUT")"       "*** ...and does NOT blame the roster cap, which would send you to the ""wrong file ***"
check "$(has 'would fit at --ram 452M' "$OUT")"       "*** ...it computes a size that WOULD work ***"

# ...and that suggestion has to be true.
OUT="$(cd "$T" && env -u DISPLAY -u WAYLAND_DISPLAY AEROSLS_HOST_MEM_MB=2500 \
      AEROSLS_HOST_DISK_MB=109000 timeout 20 ./run-cluster.sh --nodes auto --ram 452M --dry-run 2>&1)"
check "$(has 'auto -> 1' "$OUT")"       "*** ...and taking the suggestion actually works ***"

# ═══ 8b: detection itself, not just the arithmetic over it ═══════════════
# The overrides above short-circuit detect_mem_mb() entirely, so without
# this the one line that must read MemAvailable rather than MemTotal was
# never executed -- and a mutation swapping them survived the whole suite.
echo
echo "-- 8b: reading the host's real figures --"
cat > "$T/meminfo.fake" <<'MEMEOF'
MemTotal:       32000000 kB
MemFree:          500000 kB
MemAvailable:    6000000 kB
Buffers:          100000 kB
MEMEOF
OUT="$(cd "$T" && env -u DISPLAY -u WAYLAND_DISPLAY -u AEROSLS_HOST_MEM_MB \
      AEROSLS_MEMINFO="$T/meminfo.fake" AEROSLS_HOST_CORES=8 \
      AEROSLS_HOST_DISK_MB=200000 timeout 20 ./run-cluster.sh --nodes auto --dry-run 2>&1)"
check "$(has 'memory available   5859' "$OUT")"       "*** MemAvailable is read, not MemTotal -- 5859 MiB, not 30517 ***"
check "$(has 'auto -> 3' "$OUT")"       "*** ...so it sizes to 3, not the 29 MemTotal would have allowed ***"

# The reserve is subtracted, not ignored.
OUT="$(cd "$T" && env -u DISPLAY -u WAYLAND_DISPLAY -u AEROSLS_HOST_MEM_MB \
      AEROSLS_MEMINFO="$T/meminfo.fake" AEROSLS_HOST_CORES=8 \
      AEROSLS_HOST_DISK_MB=200000 AEROSLS_HOST_RESERVE_MB=0 \
      timeout 20 ./run-cluster.sh --nodes auto --dry-run 2>&1)"
check "$(has 'auto -> 5' "$OUT")"       "*** dropping the host reserve to 0 raises it 3 -> 5, so it IS subtracted ***"

# ═══ 9: --ram parsing and the floor ══════════════════════════════════════
echo
echo "-- 9: --ram --"
OUT="$(run timeout 20 ./run-cluster.sh --nodes 1 --ram 200M --dry-run)"
check "$(has 'below the 256M floor' "$OUT")"       "*** below the floor is refused -- the kernel image alone is ~120 MiB ***"
check "$(has '_kernel_image_end' "$OUT")" "...naming where the floor comes from"
OUT="$(run timeout 20 ./run-cluster.sh --nodes 1 --ram 1.5G --dry-run)"
check "$(has 'not a size I understand' "$OUT")"       "a size that cannot be parsed is refused, not guessed at"
OUT="$(cd "$T" && env -u DISPLAY -u WAYLAND_DISPLAY AEROSLS_HOST_MEM_MB=64000 \
      AEROSLS_HOST_DISK_MB=109000 timeout 20 ./run-cluster.sh --nodes 1 --ram 2G --dry-run 2>&1)"
check "$(has '2048 MiB / 1 vCPU' "$OUT")" "2G is read as 2048 MiB"

# ═══ 9b: the sidecar boot image must fit in guest RAM ═══════════════════
# The span is read from the real archive's boot/layout, so the arm uses the
# actual boundary rather than a number that would rot when a binary grows.
# Below it, the copies land in unbacked physical memory and init faults at
# ring-3 entry; at it, the same dry-run proceeds.
echo
echo "-- 9b: the sidecar window --"
cp "$ROOT/sidecars.cpio" "$T/sidecars.cpio"
mkdir -p "$T/tools"
cp "$ROOT/tools/sidecar_boot_span.sh" "$T/tools/"
# bash, not the shebang: a 644 checkout must still read the archive.
SPAN="$(bash "$T/tools/sidecar_boot_span.sh" "$T/sidecars.cpio")"
span_base="${SPAN%% *}"; span_end="${SPAN##* }"
FLOOR_MB=$(( (span_end + 1048575) / 1048576 ))

OUT="$(run timeout 20 ./run-cluster.sh --nodes 1 --ram $((FLOOR_MB - 1))M --dry-run)"; RC=$?
check "$(has 'below the sidecar boot image' "$OUT")" \
      "*** a --ram ending inside the sidecar span is REFUSED ***"
check "$(has 'unbacked physical memory' "$OUT")" \
      "...and says where the images would land"
check "$(has 'boot loop, not a build error' "$OUT")" \
      "*** ...distinguishing it from a code fault ***"
check "$(has "Use --ram ${FLOOR_MB}M" "$OUT")" \
      "...naming the smallest size that works"
check "$([ "$RC" -ne 0 ] && echo yes || echo no)" "exits non-zero"

OUT="$(run timeout 20 ./run-cluster.sh --nodes 1 --ram ${FLOOR_MB}M --dry-run)"; RC=$?
check "$(has 'nodes            1' "$OUT")" \
      "*** the computed floor itself is accepted ***"
check "$([ "$RC" -eq 0 ] && echo yes || echo no)" "exits zero"

# Valid archive, missing helper; the helper is restored below so the archive
# case still runs.
rm -f "$T/tools/sidecar_boot_span.sh"
OUT="$(run timeout 20 ./run-cluster.sh --nodes 1 --ram 1G --dry-run)"; RC=$?
check "$(has 'tools/sidecar_boot_span.sh is missing or unreadable' "$OUT")" \
      "*** a missing span helper names the helper ***"
check "$(hasnt 'cannot read the sidecar boot image' "$OUT")" \
      "...and does not blame the archive's layout"
check "$([ "$RC" -ne 0 ] && echo yes || echo no)" "exits non-zero"
cp "$ROOT/tools/sidecar_boot_span.sh" "$T/tools/"

# Fail closed: an archive without a readable layout must not be sized by
# guesswork. This is the same shape as a truncated hand-edited archive.
printf 'not a newc archive' > "$T/sidecars.cpio"
OUT="$(run timeout 20 ./run-cluster.sh --nodes 1 --ram 1G --dry-run)"; RC=$?
check "$(has "cannot read the sidecar boot image" "$OUT")" \
      "*** an archive without boot/layout is refused, not guessed at ***"
check "$([ "$RC" -ne 0 ] && echo yes || echo no)" "exits non-zero"
rm -f "$T/sidecars.cpio"; rm -rf "$T/tools"

# ═══ 10: inherited from run_two_nodes_harness.sh ═════════════════════════
# That harness is retired (run-two-nodes.sh with it), so its checks that
# had no equivalent here move rather than disappear. Retiring a script by
# dropping its tests is how a regression gets in quietly.
echo
echo "-- 10: carried over from the retired two-node harness --"

# The failure originally reported from the server: gtk forced on a host
# with no display. Scenario 5 covers partial failure via STUB_FAIL_NODE;
# this covers the real-world cause, where EVERY node dies of the same thing.
OUT="$(cd "$T" && env -u DISPLAY -u WAYLAND_DISPLAY AEROSLS_DISPLAY=gtk \
      timeout 25 ./run-cluster.sh --nodes 3 2>&1)"; RC=$?
check "$(has 'gtk initialization failed' "$OUT")"       "*** the originally reported failure: QEMU's own stderr is surfaced ***"
check "$(has '3 of 3 node' "$OUT")"       "*** ...and ALL three are reported, not just the first ***"
check "$(hasnt 'nodes up and confirmed running' "$OUT")" "success is not claimed"
check "$([ "$RC" -ne 0 ] && echo yes || echo no)" "exits non-zero"

# An explicit backend beats autodetection, even where one would be found.
OUT="$(cd "$T" && DISPLAY=:0 AEROSLS_DISPLAY=none timeout 20 \
      ./run-cluster.sh --nodes 2 --dry-run 2>&1)"
check "$(has 'display          none' "$OUT")"       "AEROSLS_DISPLAY overrides autodetection even when DISPLAY is set"

# The segment port is bound by EVERY node on purpose -- that shared bind is
# the segment. Treating it as a clash would refuse a launch that is working
# exactly as designed.
if command -v python3 >/dev/null 2>&1; then
    python3 -c "
import socket,time
s=socket.socket(socket.AF_INET,socket.SOCK_DGRAM)
s.setsockopt(socket.SOL_SOCKET,socket.SO_REUSEADDR,1)
s.bind(('',12340)); time.sleep(8)" 2>/dev/null &
    HOLDER=$!
    sleep 1
    launch_bg 2 --nodes 2
    OUT="$(cat "$T/launch.out")"
    kill "$HOLDER" 2>/dev/null || true
    check "$(hasnt 'already in use' "$OUT")"           "*** something already on the segment port does NOT block a launch ***"
    check "$(has '2 nodes up and confirmed running' "$OUT")" "...the cluster forms"
    run timeout 20 ./run-cluster.sh --stop >/dev/null; launch_wait_exit
fi

# ═══ 11: two NICs per node (Multi-NIC Phase 5) ═══════════════════════════
echo
echo "-- 11: management NIC + per-node URL --"
export STUB_ARGV_LOG="$T/argv11.txt"; : > "$STUB_ARGV_LOG"
export STUB_GRUB_LOG="$T/grub11.txt"; : > "$STUB_GRUB_LOG"
launch_bg 3 --nodes 3
OUT="$(cat "$T/launch.out")"
ARGV="$(cat "$T/argv11.txt")"
GRUB="$(cat "$T/grub11.txt")"

check "$(has '3 nodes up and confirmed running' "$OUT")" "3 nodes come up"
check "$([ "$(grep -oE 'e1000,netdev=' "$T/argv11.txt" | wc -l)" = 6 ] && echo yes || echo no)"       "*** each of the 3 nodes gets TWO e1000s ***"
check "$([ "$(grep -oE 'hostfwd=tcp:127\.0\.0\.1:300[0-9]' "$T/argv11.txt" | sort -u | wc -l)" = 3 ] && echo yes || echo no)"       "*** three DISTINCT host ports -- node i is reachable at 3000+i ***"
check "$(has 'hostfwd=tcp:127.0.0.1:3003-:3000' "$ARGV")"       "*** node 3's URL is localhost:3003, forwarding to the guest's 3000 ***"
check "$(has '127.0.0.1:300' "$ARGV")"       "*** the forward binds loopback, not 0.0.0.0 ***"

# The kernel is told which card is which; the PCI slots are pinned so that
# instruction matches reality.
check "$(hasall "$GRUB" 'nic0=mgmt' 'nic1=cluster')"       "*** each node's grub.cfg names the roles explicitly ***"
check "$(hasall "$ARGV" 'netdev=mgmt0' 'addr=0x4' 'netdev=net0' 'addr=0x5')"       "*** ...and both cards pin a PCI slot, so nic0 really is the mgmt one ***"

# Distinct MACs across BOTH cards of all three nodes -- 6 in total. The
# self-echo guard keys on these, so a collision would drop real traffic.
check "$([ "$(grep -oE 'mac=52:54:00:AE:5[12]:[0-9a-f]{2}' "$T/argv11.txt" | sort -u | wc -l)" = 6 ] && echo yes || echo no)"       "*** all 6 interfaces have distinct MACs ***"

check "$(has 'REST API         http://localhost:3001..3003' "$OUT")"       "the plan states the URLs"
run timeout 20 ./run-cluster.sh --stop >/dev/null; launch_wait_exit

# ═══ 11b: the launcher hands over the dashboard's address book ═══════════
# A hand-typed AEROSLS_NODES with one wrong port shows another node's data
# under the wrong heading, so the launcher emits it rather than describing
# it. The ports here must match the hostfwd ports above.
# The handover is the last thing printed, so wait for the launcher to finish
# printing before this capture is read (see finish_printing).
finish_printing
OUT="$(cat "$T/launch.out")"
check "$(has 'export AEROSLS_NODES="1=http://localhost:3001,2=http://localhost:3002,3=http://localhost:3003"' "$OUT")"       "*** the exact AEROSLS_NODES string is printed, ready to paste ***"

# ═══ 12: an HTTP port in use is caught, and named as such ════════════════
echo
echo "-- 12: a busy REST port --"
if command -v python3 >/dev/null 2>&1; then
    python3 -c "
import socket,time
s=socket.socket(); s.setsockopt(socket.SOL_SOCKET,socket.SO_REUSEADDR,1)
s.bind(('127.0.0.1',3002)); s.listen(1); time.sleep(6)" 2>/dev/null &
    HOLDER=$!
    sleep 1
    OUT="$(run timeout 20 ./run-cluster.sh --nodes 3)"
    kill "$HOLDER" 2>/dev/null || true
    check "$(has 'REST API port 3002' "$OUT")"           "*** a held REST port is refused and named ***"
    check "$(has 'node 2' "$OUT")" "...along with whose it is"
    check "$(has 'make x86-run' "$OUT")"           "*** ...and warns about the collision an operator will actually hit ***"
    check "$(hasnt 'Building the kernel' "$OUT")" "caught before building"
fi

echo
echo "=========================================="
echo "passed=$passed failed=$failed"
[ "$failed" -eq 0 ]
