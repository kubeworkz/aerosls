#!/usr/bin/env bash
# run-cluster.sh — boot an N-node AeroSLS cluster on one host.
#
#   ./run-cluster.sh --nodes 4
#   ./run-cluster.sh --nodes 3 --ram 1G --dry-run
#   ./run-cluster.sh --stop
#
# Supersedes run-two-nodes.sh, which was capped at exactly two by its
# point-to-point netdev. See docs/AeroSLS-N-Node-Launcher-Plan-v0.1.md.
#
# ─── Each node needs its own boot media, and why ───────────────────────
# A node takes its cluster identity from the kernel command line
# (`node=<n>`, kernel/boot_params.c). One ISO can only say one thing, so
# this builds one per node -- a second or so each.
#
# That is not a workaround for laziness, it is the only route available.
# QEMU's `-append` requires `-kernel`, whose x86 loader implements
# Multiboot v1 only, and arch/x86/boot.asm declares a Multiboot2 header
# (0xe85250d6) with no v1 header beside it. Deriving the id from the MAC
# instead would need no per-node media and does not work either:
# partition_init() stamps PARTITION_SYSTEM's owner from
# cluster_local_node_id() early in boot, while net_my_mac does not exist
# until e1000_init() far below it.
#
# ─── Two NICs per node, and why their PCI slots are pinned ─────────────
# nic0 is management (slirp NAT + hostfwd, so the node has a URL); nic1 is
# the cluster segment. The kernel is told which is which explicitly, via
# `nic0=mgmt nic1=cluster` on its command line -- but "nic0" there means
# "the first e1000 the PCI scan finds", i.e. the lowest slot. QEMU does not
# promise that -device order equals slot order, so both cards carry an
# explicit addr=. Without it a bus reordering would silently put DSPP on
# the NAT and HTTP on the cluster wire -- both would "work" in the sense of
# not erroring, and nothing would reach anything.
#
# ─── One shared L2 segment ─────────────────────────────────────────────
# Every node joins the same `-netdev socket,mcast=` group. No host
# privileges, no bridge, and unlike the old listen/connect pair there is
# no launch ordering: nothing waits for a listener to bind.
#
# QEMU forces IP_MULTICAST_LOOP on for that mode -- deliberately, so
# several instances on one host hear each other -- so every node also
# hears ITSELF. net_rx_dispatch() drops frames bearing our own source MAC
# before any protocol handler sees them; without it each node would
# process its own gratuitous ARP for 10.0.2.15, an address they all share.
#
# ─── Driving a node ────────────────────────────────────────────────────
# Attach to a node's console and you get a shell prompt. That took work:
# kernel.c enters http_server_run() and never returns when a NIC is
# present, so sls_shell_loop() is unreachable on a networked boot -- the
# HTTP loop now polls the serial port between sweeps instead
# (kernel/console.c). There is still no aeroslsctl here: each node has one
# NIC, spent on the segment above, and net/e1000.c binds a single NIC, so
# no host port forward is possible.
#
# ─── Security ──────────────────────────────────────────────────────────
# Consoles bind 127.0.0.1 only. Treat each as a root login should a prompt
# ever appear on it; tunnel over SSH rather than opening the firewall.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$REPO_ROOT"

QEMU="qemu-system-x86_64"
X86_BIN="my_sls_kernel.bin"            # must match the Makefile's own $(X86_BIN)
# A caller that needs an isolated cluster (a live test that must not disturb
# the operator's cluster) can point this at a private directory. Relative
# paths remain relative to REPO_ROOT, where this script cd's above.
CLUSTER_DIR="${AEROSLS_CLUSTER_DIR:-cluster}"
PID_FILE="$CLUSTER_DIR/cluster.pids"

MCAST_GROUP="${AEROSLS_MCAST:-239.192.152.40}"
MCAST_PORT="${AEROSLS_MCAST_PORT:-12340}"
CON_BASE="${AEROSLS_CON_BASE:-12340}"   # node i's console is CON_BASE + i
HTTP_BASE="${AEROSLS_HTTP_BASE:-3000}"  # node i's REST API is HTTP_BASE + i
# node i's TLS listener is HTTPS_BASE + i. A separate base rather than an
# offset off HTTP_BASE so the two can be moved independently when one of them
# collides -- which HTTP_BASE already does with `make x86-run`, see the port
# check below.
HTTPS_BASE="${AEROSLS_HTTPS_BASE:-8443}"
MAC_PREFIX="52:54:00:AE:51"             # cluster NIC:    ...:51:0<i>
MGMT_MAC_PREFIX="52:54:00:AE:52"        # management NIC: ...:52:0<i>

NODES=2
NODES_GIVEN=0
FORCE=0
RAM="${AEROSLS_RAM:-1G}"
SMP="${AEROSLS_SMP:-1}"
DRY_RUN=0
DO_STOP=0

# ─── The cap is read from the source, not hardcoded ────────────────────
# cluster_init() refuses an id above CLUSTER_NODE_MAX and the node stays
# STANDALONE, so a launcher that allowed more would produce nodes that
# boot and silently never join. Reading the header keeps the two in step.
NODE_MAX="$(sed -n 's/^#define CLUSTER_NODE_MAX[[:space:]]\+\([0-9]\+\).*/\1/p' \
            net/consensus.h 2>/dev/null | head -1)"
if [ -z "$NODE_MAX" ]; then
    echo "warning: could not read CLUSTER_NODE_MAX from net/consensus.h;" >&2
    echo "         assuming 8. If the header moved, this cap may be wrong." >&2
    NODE_MAX=8
fi

usage() {
    cat <<EOF
usage: run-cluster.sh [options]

  --nodes N     number of nodes, 1..$NODE_MAX (default $NODES)
  --nodes auto  as many as this host can hold, with the reasoning printed
  --force       launch an explicit --nodes even if it exceeds capacity
  --ram SIZE    RAM per node, QEMU syntax (default $RAM)
  --smp N       vCPUs per node (default $SMP)
  --dry-run     print the plan and each node's QEMU argv; build and launch nothing
  --stop        stop a cluster started earlier, then exit
  -h, --help    this

environment: AEROSLS_MCAST, AEROSLS_MCAST_PORT, AEROSLS_CON_BASE,
             AEROSLS_RAM, AEROSLS_SMP, AEROSLS_DISPLAY, AEROSLS_SETTLE,
             AEROSLS_CLUSTER_DIR

capacity overrides (also how the sizing is tested):
             AEROSLS_HOST_CORES, AEROSLS_HOST_MEM_MB, AEROSLS_HOST_DISK_MB,
             AEROSLS_HOST_RESERVE_MB (default 2048, left for the host)
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --nodes)   NODES="${2:-}"; NODES_GIVEN=1; shift 2 ;;
        --force)   FORCE=1; shift ;;
        --ram)     RAM="${2:-}";   shift 2 ;;
        --smp)     SMP="${2:-}";   shift 2 ;;
        --dry-run) DRY_RUN=1; shift ;;
        --stop)    DO_STOP=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) echo "error: unknown option '$1'" >&2; usage >&2; exit 1 ;;
    esac
done

# ─── --stop ────────────────────────────────────────────────────────────
# Reads the pid file rather than pattern-matching `ps`, so it cannot
# mistake somebody else's qemu for one of ours.
#
# This used to send SIGTERM and report success on the strength of `kill`
# returning 0 -- which only means the signal was DELIVERED, not that anything
# died -- and then rm'd the pid file unconditionally, including for pids it had
# failed to kill. On a box where pm2 supervises the kernel, that combination is
# actively misleading: pm2 respawns the node a moment after SIGTERM, --stop
# prints "stopped 3", and the pid file that named the survivors is gone, so a
# second --stop answers "no cluster to stop" while three nodes are still up.
#
# So: signal, wait, verify the pid is actually gone, escalate to SIGKILL, and
# keep the pid file if anything survives. A stop command that cannot fail out
# loud is not a stop command.
if [ "$DO_STOP" -eq 1 ]; then
    if [ ! -f "$PID_FILE" ]; then
        echo "no cluster to stop (no $PID_FILE)."
        exit 0
    fi

    # kill -0 tests for existence without signalling. It fails on a pid we do
    # not own as well as on one that does not exist, which is the right answer
    # either way: a pid we cannot signal is a pid we cannot stop.
    alive() { kill -0 "$1" 2>/dev/null; }

    # Waits up to $2 tenths of a second for $1 to disappear. Polls rather than
    # `wait`, which only works for children of this shell -- and --stop is
    # normally run from a different shell than the one that launched.
    reap() {
        local pid="$1" tenths="$2"
        while [ "$tenths" -gt 0 ]; do
            alive "$pid" || return 0
            sleep 0.1
            tenths=$((tenths - 1))
        done
        ! alive "$pid"
    }

    # Connects and immediately closes. Used only to WARN after a stop, never to
    # decide what to kill -- the pid file remains the sole authority for that.
    # /dev/tcp is a bash builtin, so this adds no dependency on curl or nc.
    #
    # The connect MUST be bounded. On a host whose loopback connect() to a
    # closed port does not refuse promptly -- observed on WSL2 with
    # networkingMode=mirrored, where a connect to a closed port hangs in
    # SYN retransmission instead of getting ECONNREFUSED -- an unbounded
    # probe turns --stop into a multi-minute-per-node hang AFTER the stop
    # has already succeeded. timeout bounds each probe to 2s, far above a
    # healthy refusal (<1ms); a timeout counts as "not answering".
    port_open() {
        timeout 2 bash -c 'exec 3<>"/dev/tcp/127.0.0.1/$1"' _ "$1" 2>/dev/null
    }

    stopped=0; gone=0; killed=0
    survivors=""
    settled=""          # node ids we believe we stopped, to re-check below
    while read -r nid pid; do
        [ -z "${pid:-}" ] && continue
        if ! alive "$pid"; then
            echo "  node $nid (pid $pid) was not running"; gone=$((gone+1))
            continue
        fi

        kill -TERM "$pid" 2>/dev/null || true
        if reap "$pid" 50; then                      # 5s for a clean exit
            echo "  stopped node $nid (pid $pid)"; stopped=$((stopped+1))
            settled="$settled $nid"
            continue
        fi

        echo "  node $nid (pid $pid) ignored SIGTERM after 5s -- sending SIGKILL"
        kill -KILL "$pid" 2>/dev/null || true
        if reap "$pid" 30; then                      # 3s; SIGKILL is not refusable
            echo "  killed node $nid (pid $pid)"; killed=$((killed+1))
            settled="$settled $nid"
            continue
        fi

        # Survived SIGKILL. Either it is unkillable (uninterruptible sleep) or
        # it is not ours to kill. Naming both is more useful than a bare pid.
        echo "  FAILED to stop node $nid (pid $pid) -- still alive after SIGKILL"
        survivors="${survivors}${nid} ${pid}"$'\n'
    done < "$PID_FILE"

    if [ -n "$survivors" ]; then
        # Keep the pid file, holding ONLY the survivors, so a second --stop
        # retries exactly those and the operator can see which they are.
        printf '%s' "$survivors" > "$PID_FILE"
        echo "==> stopped $stopped, killed $killed, already gone $gone," \
             "SURVIVED $(printf '%s' "$survivors" | grep -c .)."
        echo
        echo "    Pids left in $PID_FILE, so a second --stop retries exactly"
        echo "    these. Surviving SIGKILL means the process is either wedged"
        echo "    in uninterruptible sleep (usually blocked I/O -- check its"
        echo "    disk image) or is not ours to signal. It does NOT mean a"
        echo "    supervisor respawned it: a respawn comes back under a new"
        echo "    pid, which this loop would have scored as a clean stop. The"
        echo "    port check below is what catches that."
        exit 1
    fi

    rm -f "$PID_FILE"
    echo "==> stopped $stopped, killed $killed, already gone $gone."

    # ─── Did anything put them back? ───────────────────────────────────
    # Every pid above is confirmed dead, which is NOT the same as the cluster
    # being down. A supervisor -- pm2 on the deploy host -- respawns the node
    # under a fresh pid, and a fresh pid is invisible to a loop that only knows
    # the old ones. The stop looks perfect and the node never goes away.
    #
    # Ports are the honest test, because they are what a respawn has to
    # reacquire. Checked a beat later: the old process has to release the
    # listener and the new one has to bind it, and probing in between would
    # report all-clear for the wrong reason.
    if [ -n "$settled" ]; then
        sleep 2
        respawned=""
        for nid in $settled; do
            if port_open "$((HTTP_BASE + nid))"; then respawned="$respawned $nid"; fi
        done
        if [ -n "$respawned" ]; then
            echo
            echo "==> WARNING: node(s)$respawned are answering on their HTTP"
            echo "    port again, seconds after being stopped. Every pid this"
            echo "    script knew about is dead, so something respawned them"
            echo "    under new pids -- a supervisor, most likely pm2."
            echo
            echo "    Stop it at the supervisor instead:"
            echo "        pm2 list                # find the app name"
            echo "        pm2 stop <app>          # or: pm2 delete <app>"
            echo
            echo "    This script kills processes. Putting them back is exactly"
            echo "    what a supervisor is for, and it will win every time."
            exit 1
        fi
    fi
    exit 0
fi

# A hard prerequisite, checked before anything is computed: a capacity
# report is not useful to someone who cannot launch anything.
command -v "$QEMU" >/dev/null 2>&1 || { echo "error: $QEMU not found." >&2; exit 1; }

# ─── Host capacity ─────────────────────────────────────────────────────
# Every figure below is DETECTED, and every one can be overridden -- both
# because that is how the arithmetic gets tested without a big machine, and
# because an operator on a shared box has better information than df does.
RESERVE_MB="${AEROSLS_HOST_RESERVE_MB:-2048}"
# Overridable so the DETECTION can be tested, not just the arithmetic around
# it. nproc and df are already stubbable through PATH; this file is not, and
# leaving it hardcoded meant the one line that has to say MemAvailable rather
# than MemTotal was never exercised.
MEMINFO="${AEROSLS_MEMINFO:-/proc/meminfo}"

detect_cores() {
    if [ -n "${AEROSLS_HOST_CORES:-}" ]; then echo "$AEROSLS_HOST_CORES"; return; fi
    nproc 2>/dev/null || getconf _NPROCESSORS_ONLN 2>/dev/null || echo ""
}
detect_mem_mb() {
    if [ -n "${AEROSLS_HOST_MEM_MB:-}" ]; then echo "$AEROSLS_HOST_MEM_MB"; return; fi
    # MemAvailable, not MemTotal: the host is already using some of it, and
    # sizing against the total is how you end up swapping.
    local kb
    kb="$(sed -n 's/^MemAvailable:[[:space:]]*\([0-9]\+\) kB/\1/p' "$MEMINFO" 2>/dev/null | head -1)"
    [ -n "$kb" ] && echo $(( kb / 1024 )) || echo ""
}
detect_disk_mb() {
    if [ -n "${AEROSLS_HOST_DISK_MB:-}" ]; then echo "$AEROSLS_HOST_DISK_MB"; return; fi
    local kb; kb="$(df -Pk . 2>/dev/null | awk 'NR==2 {print $4}')"
    [ -n "$kb" ] && echo $(( kb / 1024 )) || echo ""
}

# "1G", "512M", "2048" (bare = MiB) -> MiB. Rejects anything else rather
# than guessing, because a misread size silently changes the node count.
size_to_mb() {
    local n
    case "$1" in
        *[Gg]) n="${1%[Gg]}"
               # Validate BEFORE the arithmetic: "1.5G" would otherwise reach
               # $(( 1.5 * 1024 )), which is a bash error, not a size.
               case "$n" in ''|*[!0-9]*) echo ""; return ;; esac
               echo $(( n * 1024 )) ;;
        *[Mm]) n="${1%[Mm]}"
               case "$n" in ''|*[!0-9]*) echo ""; return ;; esac
               echo "$n" ;;
        ''|*[!0-9]*) echo "" ;;
        *) echo "$1" ;;
    esac
}

HOST_CORES="$(detect_cores)"
HOST_MEM_MB="$(detect_mem_mb)"
HOST_DISK_MB="$(detect_disk_mb)"
RAM_MB="$(size_to_mb "$RAM")"

if [ -z "$RAM_MB" ] || [ "$RAM_MB" -lt 1 ] 2>/dev/null; then
    echo "error: --ram '$RAM' is not a size I understand (try 1G, 512M, 2048)." >&2
    exit 1
fi

# The kernel image ends around 119.5 MiB (_kernel_image_end), so below a
# couple of hundred the frame pool has almost nothing above it. Refuse
# rather than let a node boot into an allocator with no free frames.
RAM_FLOOR_MB=256
if [ "$RAM_MB" -lt "$RAM_FLOOR_MB" ]; then
    echo "error: --ram ${RAM_MB}M is below the ${RAM_FLOOR_MB}M floor." >&2
    echo "       The kernel image alone ends near 120 MiB (_kernel_image_end)," >&2
    echo "       so the frame pool would have almost nothing above it." >&2
    exit 1
fi

# ─── The sidecar window is part of the guest's RAM ─────────────────────
# kernel/boot_image.c does not relocate the sidecars: it reserves the span
# [base, base + total) and copies every image to the physical address baked
# into the archive's manifests. The base is 512 MiB (BOOT_IMAGE_BASE_PHYS),
# so a guest whose RAM ends inside the span copies the sidecars into
# unbacked physical memory. That does not fail cleanly: init starts at an
# address no page backs and faults at ring-3 entry, and the kernel answers
# by restarting the boot — a reboot loop that reads as a code bug. Measured
# 2026-11-09: `--nodes 3 --ram 512M` gave 27 init deaths per node and no
# HTTP server; 768M booted the same archive.
#
# The span is a property of the ARCHIVE (binary sizes move it), so read it
# from boot/layout rather than guessing. A missing table is refused: this
# check must not pass by not looking.
if [ -s sidecars.cpio ]; then
    # Name a missing helper, not the archive: a healthy sidecars.cpio would
    # otherwise be blamed. This must not skip the check either way.
    if [ ! -f tools/sidecar_boot_span.sh ] || [ ! -r tools/sidecar_boot_span.sh ]; then
        echo "error: tools/sidecar_boot_span.sh is missing or unreadable." >&2
        echo "       sidecars.cpio is present, so its span cannot be checked without it." >&2
        exit 1
    fi
    # Through bash, not the shebang: a Windows checkout can drop the
    # executable bit, and this check must run rather than skip.
    if ! span="$(bash tools/sidecar_boot_span.sh sidecars.cpio)"; then
        echo "error: cannot read the sidecar boot image's span from sidecars.cpio." >&2
        echo "       The archive is present but has no readable boot/layout, so the" >&2
        echo "       guest RAM that must back the sidecar region cannot be checked." >&2
        echo "       Re-pack it from this tree, then retry:" >&2
        echo "           make selfhost-bootimage && make x86-iso" >&2
        exit 1
    fi
    span_base="${span%% *}"
    span_end="${span##* }"
    span_floor_mb=$(( (span_end + 1048575) / 1048576 ))
    if [ "$RAM_MB" -lt "$span_floor_mb" ]; then
        printf 'error: --ram %sM is below the sidecar boot image.\n' "$RAM_MB" >&2
        printf '       The archive reserves [0x%x, 0x%x), so a %sM guest ends at 0x%x.\n' \
               "$span_base" "$span_end" "$RAM_MB" "$((RAM_MB * 1048576))" >&2
        echo "       The images would be copied into unbacked physical memory and init" >&2
        echo "       would die at ring-3 entry: a boot loop, not a build error." >&2
        echo "       Use --ram ${span_floor_mb}M or more." >&2
        exit 1
    fi
fi

# ─── The bounds ────────────────────────────────────────────────────────
# RAM, disk and the roster cap are HARD. CPU is ADVISORY, and that
# distinction is the whole point of the model.
#
# An idle node costs almost no CPU: with -smp 1 there is no application
# processor, and the AP's loop was the one that never idled -- it spun in
# kernel_sleep_ticks() rather than halting (kernel/smp.h). The BSP's HTTP
# loop yields through net_event_hlt_wait(). So a mostly-idle cluster is
# bounded by memory, not cores. A node under real load still wants a core,
# which is what the advisory number is for.
N_RAM=""; N_DISK=""; N_CPU_BUSY=""
[ -n "$HOST_MEM_MB" ]  && N_RAM="$(( (HOST_MEM_MB - RESERVE_MB) / RAM_MB ))"
[ -n "$N_RAM" ] && [ "$N_RAM" -lt 0 ] && N_RAM=0
# Disk is budgeted on the 10 G VIRTUAL size, not observed growth. The images
# are sparse and start near zero, so this is pessimistic on purpose: running
# a host out of disk underneath a live cluster is worse than launching one
# node fewer.
DISK_PER_NODE_MB=10240
[ -n "$HOST_DISK_MB" ] && N_DISK="$(( (HOST_DISK_MB - 2048) / DISK_PER_NODE_MB ))"
[ -n "$N_DISK" ] && [ "$N_DISK" -lt 0 ] && N_DISK=0
[ -n "$HOST_CORES" ] && N_CPU_BUSY="$(( HOST_CORES - 1 ))"
[ -n "$N_CPU_BUSY" ] && [ "$N_CPU_BUSY" -lt 1 ] && N_CPU_BUSY=1

CAPACITY="$NODE_MAX"; BINDING="the roster cap (CLUSTER_NODE_MAX)"
if [ -n "$N_RAM" ]  && [ "$N_RAM"  -lt "$CAPACITY" ]; then CAPACITY="$N_RAM";  BINDING="memory"; fi
if [ -n "$N_DISK" ] && [ "$N_DISK" -lt "$CAPACITY" ]; then CAPACITY="$N_DISK"; BINDING="free disk"; fi

fmt() { [ -n "$1" ] && echo "$1" || echo "unknown"; }
echo "==> Host capacity"
echo "      cores              $(fmt "$HOST_CORES")"
echo "      memory available   $(fmt "$HOST_MEM_MB") MiB   (reserving $RESERVE_MB for the host)"
echo "      free disk          $(fmt "$HOST_DISK_MB") MiB"
if [ -w /dev/kvm ] 2>/dev/null; then
    echo "      KVM                yes"
else
    echo "      KVM                NO -- QEMU will emulate, roughly an order of"
    echo "                         magnitude slower. Node count is not the limit here."
fi
echo "==> Fits at ${RAM_MB} MiB / ${SMP} vCPU per node"
echo "      by memory          $(fmt "$N_RAM")"
echo "      by free disk       $(fmt "$N_DISK")   (10 GiB virtual each; sparse, so pessimistic)"
echo "      roster cap         $NODE_MAX"
echo "      => capacity $CAPACITY, bound by $BINDING"
if [ -n "$N_CPU_BUSY" ]; then
    echo "      CPU (advisory)     $N_CPU_BUSY busy nodes at once; idle nodes halt and cost"
    echo "                         almost nothing, so this is not a hard limit"
fi

if [ "$NODES" = "auto" ]; then
    if [ -z "$HOST_MEM_MB" ] && [ -z "$HOST_DISK_MB" ]; then
        echo "error: --nodes auto needs host figures, and none could be detected." >&2
        echo "       /proc/meminfo and df both came back empty (non-Linux host?)." >&2
        echo "       Give an explicit --nodes, or set AEROSLS_HOST_MEM_MB." >&2
        exit 1
    fi
    if [ "$CAPACITY" -lt 1 ]; then
        # Reporting this as "out of range 1..8" would blame the roster cap
        # for what is actually a small host, and send the reader to the
        # wrong file.
        echo >&2
        echo "error: this host has room for 0 nodes at ${RAM_MB} MiB each ($BINDING)." >&2
        if [ -n "$HOST_MEM_MB" ]; then
            largest=$(( HOST_MEM_MB - RESERVE_MB ))
            [ "$largest" -lt 0 ] && largest=0
            echo "       ${HOST_MEM_MB} MiB available, less ${RESERVE_MB} reserved for the host," >&2
            echo "       leaves ${largest} MiB -- not one node's worth." >&2
            if [ "$largest" -ge "$RAM_FLOOR_MB" ]; then
                echo "       A single node would fit at --ram ${largest}M." >&2
            else
                echo "       Even the ${RAM_FLOOR_MB}M floor does not fit; free memory," >&2
                echo "       or lower AEROSLS_HOST_RESERVE_MB if $RESERVE_MB is too cautious." >&2
            fi
        fi
        exit 1
    fi
    NODES="$CAPACITY"
    echo "==> --nodes auto -> $NODES"
fi

case "$NODES" in
    ''|*[!0-9]*) echo "error: --nodes must be a whole number or 'auto', got '$NODES'" >&2; exit 1 ;;
esac

# The ABSOLUTE limit first. CLUSTER_NODE_MAX is a protocol constant, not a
# property of this machine -- 9 nodes is impossible everywhere, and calling
# that "capacity" would send someone looking for a bigger host. --force does
# not apply: the roster genuinely has no ninth slot.
if [ "$NODES" -lt 1 ] || [ "$NODES" -gt "$NODE_MAX" ]; then
    echo "error: --nodes $NODES is out of range 1..$NODE_MAX." >&2
    echo "       The cap is CLUSTER_NODE_MAX in net/consensus.h: cluster_init()" >&2
    echo "       refuses a higher id, so those nodes would boot and never join." >&2
    echo "       This is a protocol limit, not this host's -- no machine holds more." >&2
    exit 1
fi

# THEN the host limit. Refused, not quietly clamped: asking for 8 and
# silently getting 3 is the outcome that wastes an afternoon.
if [ "$NODES_GIVEN" -eq 1 ] && [ "$NODES" -gt "$CAPACITY" ] && [ "$FORCE" -eq 0 ]; then
    echo "error: --nodes $NODES exceeds this host's capacity of $CAPACITY ($BINDING)." >&2
    echo "       Lower --nodes or --ram, or pass --force to try anyway." >&2
    exit 1
fi

if [ -f "$PID_FILE" ]; then
    live=0
    while read -r _ pid; do
        [ -n "${pid:-}" ] && kill -0 "$pid" 2>/dev/null && live=$((live+1))
    done < "$PID_FILE"
    if [ "$live" -gt 0 ]; then
        echo "error: $live node(s) from a previous run are still up." >&2
        echo "       Run './run-cluster.sh --stop' first." >&2
        exit 1
    fi
    rm -f "$PID_FILE"
fi

# ─── Display backend ───────────────────────────────────────────────────
# A headless server has neither DISPLAY nor WAYLAND_DISPLAY, and its QEMU
# may not have gtk compiled in -- check both, because a build can advertise
# gtk via `-display help` and still fail to open one at runtime.
if [ -n "${AEROSLS_DISPLAY:-}" ]; then
    DISPLAY_BACKEND="$AEROSLS_DISPLAY"
elif [ -z "${DISPLAY:-}${WAYLAND_DISPLAY:-}" ]; then
    DISPLAY_BACKEND="none"
elif "$QEMU" -display help 2>/dev/null | grep -qw gtk; then
    DISPLAY_BACKEND="gtk"
else
    DISPLAY_BACKEND="none"
fi

node_mac()      { printf '%s:%02x' "$MAC_PREFIX" "$1"; }
node_mgmt_mac() { printf '%s:%02x' "$MGMT_MAC_PREFIX" "$1"; }
node_con()      { echo $(( CON_BASE + $1 )); }
node_http()     { echo $(( HTTP_BASE + $1 )); }
node_https()    { echo $(( HTTPS_BASE + $1 )); }
node_iso()  { echo "$CLUSTER_DIR/node$1.iso"; }
node_img()  { echo "$CLUSTER_DIR/node$1.img"; }
node_log()  { echo "$CLUSTER_DIR/node$1.log"; }

# ─── Where the BYTES of that log go, and why it is not cluster/ ────────────
# QEMU's chardev logfile= is written SYNCHRONOUSLY, on the vCPU thread, once
# per serial byte the guest emits: a guest that prints N bytes pays N writes
# out of its OWN execution time. When cluster/ sits on the repo's filesystem
# and that filesystem is 9p (WSL2's /mnt/c), every one of those writes is a
# 9p round trip the guest waits for.
#
# Measured 2026-10-25 -- same ISO, same QEMU argv, only the logfile path
# changed, quiet host (load ~1.3, 3-node cluster stopped):
#
#     logfile=cluster/node1.log on /mnt/c   2.94 init beats/s
#                                           273 ms median gap (283 mean)
#     logfile=/tmp/node1.log    on ext4     9.61 init beats/s
#                                           100 ms median gap (104 mean)
#                                           9.97 beats per 100 ticks
#
# init's heartbeat period is 100 ms (user/init/src/demo.rs HEARTBEAT_NS), so
# the console's own storage path was stretching every guest deadline by 2.7x
# -- and on a loaded host the same writes produced multi-second freezes in
# which the guest made no progress at all: the reported "stops beating for
# 1.4-3 s while the host sits idle". That shape is SEPARATE from the clock
# bug kernel/timer.c fixes (a guessed 62.5 Hz LAPIC period plus a counter
# that only counted serviced interrupts); both are load-bearing, and a
# correct 100 Hz clock cannot help a guest whose serial line blocks it.
#
# The bytes go to a local filesystem; the PATH stays exactly where every
# tool and guard reads it -- cluster/nodeN.log becomes a symlink, so grep,
# `cp cluster/node*.log ...` and `rm -f cluster/node*.log` behave as before.
LOG_STAGING_DIR="${AEROSLS_LOG_STAGING:-${TMPDIR:-/tmp}/aerosls-cluster-logs}"

stage_console_log() {   # $1 = node id
    local link="$CLUSTER_DIR/node$1.log"
    local target="$LOG_STAGING_DIR/node$1.log"
    mkdir -p "$LOG_STAGING_DIR"
    # A real file written by an older launcher (or by tools that rm the path
    # and let it come back) keeps its bytes: move it once rather than
    # abandoning history in place and writing new bytes slowly beside it.
    if [ -f "$link" ] && [ ! -L "$link" ]; then
        mv -f "$link" "$target"
    fi
    # -n is load-bearing: without it ln dereferences an existing symlink and
    # writes the link INTO its own target -- a self-referential file in /tmp
    # and a cluster/ path that never becomes a symlink.
    ln -sfn "$target" "$link"
}

# Prints the full QEMU argv for node $1, one argument per line, so both the
# launcher and --dry-run render exactly the same command. Two code paths
# that build the argv separately would be two things to keep in step.
node_argv() {
    local i="$1"
    local -a a=()

    a+=("$QEMU")
    a+=(-cdrom "$(node_iso "$i")")
    a+=(-drive "id=disk,file=$(node_img "$i"),if=none,format=raw")
    a+=(-device "nvme,drive=disk,serial=slsdev$i")

    # nic0 -- MANAGEMENT. Its own isolated slirp NAT, so the guest address
    # never meets a peer, plus a host port forward that gives this node a
    # URL. slirp also runs a DHCP server, which is why net/dhcp.c finally
    # gets a lease here instead of timing out to the compiled-in default.
    # Two forwards: the REST API and the TLS listener (net/net.h's
    # NET_HTTPS_PORT). Without the second, the guest listens on 8443 and
    # nothing outside QEMU can reach it -- 10.0.2.15 is slirp's own address
    # and is not routable from the host, which is exactly how the first
    # attempt at a handshake failed: `curl https://10.0.2.15:8443` left the
    # box and timed out against the internet.
    a+=(-netdev "user,id=mgmt0,hostfwd=tcp:127.0.0.1:$(node_http "$i")-:3000,hostfwd=tcp:127.0.0.1:$(node_https "$i")-:8443")
    a+=(-device "e1000,netdev=mgmt0,mac=$(node_mgmt_mac "$i"),addr=0x4")

    # nic1 -- CLUSTER. The shared multicast L2 segment carrying DSPP.
    a+=(-netdev "socket,id=net0,mcast=$MCAST_GROUP:$MCAST_PORT,localaddr=127.0.0.1")
    a+=(-device "e1000,netdev=net0,mac=$(node_mac "$i"),addr=0x5")

    a+=(-vga std -display "$DISPLAY_BACKEND" -monitor none)
    a+=(-chardev "socket,id=con0,host=127.0.0.1,port=$(node_con "$i"),server=on,wait=off,telnet=on,logfile=$(node_log "$i")")
    a+=(-serial chardev:con0)
    a+=(-m "$RAM" -smp "$SMP" -boot d)

    printf '%s\n' "${a[@]}"
}

echo "==> Cluster plan"
echo "      nodes            $NODES  (cap $NODE_MAX, CLUSTER_NODE_MAX)"
echo "      per node         $RAM RAM, $SMP vCPU"
echo "      segment          $MCAST_GROUP:$MCAST_PORT (shared, all nodes)"
echo "      display          $DISPLAY_BACKEND"
echo "      consoles         $(node_con 1)..$(node_con "$NODES") on 127.0.0.1"
echo "      REST API         http://localhost:$(node_http 1)..$(node_http "$NODES")"
echo "      TLS              https://localhost:$(node_https 1)..$(node_https "$NODES")"

# Only CONSOLE ports are checked. The segment port is bound by every node
# on purpose -- that shared bind IS the segment -- so treating it as a
# clash would refuse a launch working exactly as designed.
#
# `ss` is the fast path, not the guard itself. Requiring it meant the whole
# check disappeared wherever it was absent (a Windows/MSYS host, a minimal
# container): the launch then raced whatever held the port and failed later,
# in QEMU, naming neither the port nor its holder.
#
# netstat is the second rung because it IS the listener inventory on those
# hosts (Windows ships it; MSYS exposes it). A connect is only the last
# resort: on a host where connecting to a CLOSED loopback port hangs instead
# of refusing -- MSYS and WSL2's mirrored networking both do this -- every
# free port costs the full timeout, and 3*N of them run before each launch.
# Asking the OS what is listening answers in one call either way.
listening_ports() {   # one locally-listening TCP port per line; empty = no tool
    if command -v ss >/dev/null 2>&1; then
        ss -ltn 2>/dev/null | awk 'NR > 1 { print $4 }' | sed 's/.*://'
    elif command -v netstat >/dev/null 2>&1; then
        netstat -an 2>/dev/null | awk '/LISTEN/ { print $2 }' | \
            sed 's/.*://; s/\r$//'
    fi
}
port_answers() {   # $1 = port; true when a connect to it succeeds
    if command -v timeout >/dev/null 2>&1; then
        timeout 2 bash -c 'exec 3<>"/dev/tcp/127.0.0.1/$1"' _ "$1" 2>/dev/null
    else
        bash -c 'exec 3<>"/dev/tcp/127.0.0.1/$1"' _ "$1" 2>/dev/null
    fi
}
LISTENING="$(listening_ports)"
for i in $(seq 1 "$NODES"); do
    for spec in "console:$(node_con "$i"):AEROSLS_CON_BASE" \
                "REST API:$(node_http "$i"):AEROSLS_HTTP_BASE" \
                "TLS:$(node_https "$i"):AEROSLS_HTTPS_BASE"; do
        what="${spec%%:*}"; rest="${spec#*:}"; p="${rest%%:*}"; var="${rest#*:}"
        if [ -n "$LISTENING" ]; then
            in_use=$([ "$(printf '%s\n' "$LISTENING" | grep -cx "$p")" -gt 0 ] && echo 1 || echo 0)
        else
            in_use=$(port_answers "$p" && echo 1 || echo 0)
        fi
        if [ "$in_use" = "1" ]; then
            echo "error: $what port $p (node $i) is already in use." >&2
            echo "       Set $var, or stop whatever holds it." >&2
            echo "       Note: 'make x86-run' forwards host 3001, which collides" >&2
            echo "       with node 1's REST port by default." >&2
            exit 1
        fi
    done
done

if [ "$DRY_RUN" -eq 1 ]; then
    echo
    echo "==> --dry-run: nothing will be built or launched."
    for i in $(seq 1 "$NODES"); do
        echo
        echo "  node $i  (id from '$(node_iso "$i")' carrying node=$i)"
        node_argv "$i" | sed 's/^/      /'
    done
    exit 0
fi

mkdir -p "$CLUSTER_DIR"

echo
# ─── Say which kernel this is ──────────────────────────────────────────
# This script rebuilds, so it decides what the cluster runs. It used to say
# only "building the kernel" -- and after `make x86-iso SLS_SOFTMMU=on`, a
# plain run here silently rebuilt the OFF kernel and the A/B measured the
# wrong side. (Before the Makefile grew configuration stamps it was worse in
# the other direction: this make was a no-op that left whatever was on disk,
# so the cluster ran a kernel nobody had asked for either way.)
#
# SLS_SOFTMMU is honoured from the environment because the Makefile declares
# it with ?=, so `SLS_SOFTMMU=on ./run-cluster.sh --nodes 4` builds the ON
# side without this script needing an option of its own. What it does need is
# to print the answer, so the configuration is never inferred from memory.
SLS_SOFTMMU="${SLS_SOFTMMU:-off}"
case "$SLS_SOFTMMU" in
    on)  echo "==> Building the kernel once (make $X86_BIN)  [softmmu=ON -- QEMU software TLB, the A/B comparison side]" ;;
    off) echo "==> Building the kernel once (make $X86_BIN)  [softmmu=off -- shadow PT, the shipping default]" ;;
    *)   echo "error: SLS_SOFTMMU must be 'on' or 'off', got '$SLS_SOFTMMU'" >&2; exit 1 ;;
esac
export SLS_SOFTMMU
make "$X86_BIN"

# ─── Per-node ISO ──────────────────────────────────────────────────────
# Same recipe as the Makefile's x86-iso target, with a generated grub.cfg
# carrying this node's identity.
#
# ─── The sidecars initrd, and why the cluster boots UNIFIED ─────────
# make x86-iso ships sidecars.cpio so its unified menu entry can load it
# as a Multiboot2 module: init plus the sidecar world — the environment
# manager the shell's `env create`/`env destroy` round-trip to, the
# console registry, the storage and network drivers. Without it a cluster
# node boots kernel-only: every HTTP route answers, and the environment
# manager simply does not exist (`env create` -> "no reply from the
# environment manager"), which stayed invisible until a live
# env-migration confirmation check needed one. `unified=1` is what makes
# the kernel CREATE the init sidecar and return into the Ring-0 control
# plane (the same entry tests/env_create_boot_check.sh boots); the NIC
# role tokens are read by the same e1000_assign_roles either way.
# The sources-digest refusal from the x86-iso recipe guards the
# inclusion here too — a stale archive must not look like a kernel bug
# at boot time.
SIDECAR_SRC=""
if [ -s sidecars.cpio ]; then
    sc_want="$(tools/sidecar_source_digest.sh)"
    sc_have="$(cat sidecars.cpio.digest 2>/dev/null || true)"
    if [ "$sc_want" != "$sc_have" ]; then
        echo "error: sidecars.cpio was NOT packed from the user/ sources in this tree." >&2
        echo "       sidecars.cpio.digest records ${sc_have:-nothing}; the sources are $sc_want." >&2
        echo "       Re-pack with: make selfhost-bootimage && make x86-iso" >&2
        exit 1
    fi
    SIDECAR_SRC="sidecars.cpio"
fi
build_node_iso() {
    local i="$1" iso; iso="$(node_iso "$i")"
    local staging; staging="$(mktemp -d)"
    mkdir -p "$staging/boot/grub"
    cp "$X86_BIN" "$staging/boot/"
    local mod_line=""
    if [ -n "$SIDECAR_SRC" ]; then
        cp "$SIDECAR_SRC" "$staging/boot/sidecars.cpio"
        mod_line="    module2 /boot/sidecars.cpio sidecars.cpio"
    fi
    cat > "$staging/boot/grub/grub.cfg" <<EOF
set timeout=0
set default=0
menuentry "AeroSLS — cluster node $i" {
    insmod multiboot2
    multiboot2 /boot/$X86_BIN node=$i unified=1 nic0=mgmt nic1=cluster
$mod_line
    boot
}
EOF
    if ! grub-mkrescue --modules="normal multiboot2 iso9660 gfxterm font" \
                       -o "$iso" "$staging" >/dev/null 2>"$CLUSTER_DIR/mkrescue$i.err"; then
        echo "error: building $iso failed:" >&2
        sed 's/^/  /' "$CLUSTER_DIR/mkrescue$i.err" >&2
        rm -rf "$staging"; return 1
    fi
    rm -rf "$staging" "$CLUSTER_DIR/mkrescue$i.err"
}

echo "==> Building $NODES node ISOs (each carries its own node=<id>)..."
for i in $(seq 1 "$NODES"); do
    build_node_iso "$i" || exit 1
    [ -f "$(node_img "$i")" ] || qemu-img create -f raw "$(node_img "$i")" 10G >/dev/null
    echo "      node $i -> $(node_iso "$i")"
done

PIDS=()
IDS=()
cleanup_all() {
    for p in "${PIDS[@]:-}"; do [ -n "${p:-}" ] && kill "$p" 2>/dev/null || true; done
}
trap 'echo; echo "==> Stopping cluster..."; cleanup_all; rm -f "$PID_FILE"; exit 130' INT TERM

# How long to give a node to fail before calling it up. QEMU rejects bad
# arguments in well under a second; this is generous and bounded.
SETTLE_SECS="${AEROSLS_SETTLE:-2}"

echo
# Launch everything FIRST, then check once. The old two-node script waited
# after each launch because its point-to-point netdev required the listener
# to be bound before the other side connected. A multicast segment has no
# such ordering -- every node joins independently -- so serialising the
# waits would cost N x SETTLE_SECS to learn nothing extra.
for i in $(seq 1 "$NODES"); do
    stage_console_log "$i"      # fast-path bytes, unchanged cluster/node$i.log path
    mapfile -t argv < <(node_argv "$i")
    "${argv[@]}" </dev/null 2>"$CLUSTER_DIR/node$i.stderr" &
    PIDS+=("$!"); IDS+=("$i")
done

sleep "$SETTLE_SECS"

# $! is set for a process that has already died, so "launched" must be
# confirmed rather than assumed -- the failure this replaces printed PIDs
# for nodes that had already exited.
dead=()
for idx in "${!PIDS[@]}"; do
    kill -0 "${PIDS[$idx]}" 2>/dev/null || dead+=("$idx")
done

if [ "${#dead[@]}" -gt 0 ]; then
    # Report EVERY failure, not just the first. When several nodes die they
    # usually die of the same thing, and seeing one of five is enough to
    # start fixing the wrong node.
    echo "error: ${#dead[@]} of $NODES node(s) failed to start." >&2
    for idx in "${dead[@]}"; do
        echo "  node ${IDS[$idx]} failed to start. QEMU said:" >&2
        sed 's/^/    /' "$CLUSTER_DIR/node${IDS[$idx]}.stderr" >&2
    done
    alive=$(( NODES - ${#dead[@]} ))
    echo "==> tearing down the $alive node(s) that did come up." >&2
    cleanup_all; rm -f "$PID_FILE"
    exit 1
fi

: > "$PID_FILE"
for idx in "${!PIDS[@]}"; do
    i="${IDS[$idx]}"
    echo "$i ${PIDS[$idx]}" >> "$PID_FILE"
    echo "  node $i up (pid ${PIDS[$idx]}, console $(node_con "$i"))"
    rm -f "$CLUSTER_DIR/node$i.stderr"
done

if command -v telnet >/dev/null 2>&1; then ATTACH="telnet 127.0.0.1"; else ATTACH="nc 127.0.0.1"; fi

# The address book slsos-sim needs, emitted rather than left to be typed --
# a hand-written one with a wrong port silently shows another node's data.
NODES_ENV=""
for i in $(seq 1 "$NODES"); do
    [ -n "$NODES_ENV" ] && NODES_ENV="$NODES_ENV,"
    NODES_ENV="$NODES_ENV$i=http://localhost:$(node_http "$i")"
done

cat <<EOF

==> $NODES nodes up and confirmed running.
    Logs: $CLUSTER_DIR/node<i>.log     PIDs: $PID_FILE

    Each node already knows its identity -- no 'cluster init' needed.
    Attach a console to watch:
EOF
for i in $(seq 1 "$NODES"); do echo "        node $i:  $ATTACH $(node_con "$i")"; done
cat <<EOF

    Each console gives you a shell prompt. Look for
    "[BOOT] node identity <i> taken from the command line" to confirm the
    node came up as itself, then try "cluster status" -- on a formed
    cluster the roster should list every node on the segment.

    Point the dashboard at the cluster by exporting this before
    'npm run dev' in slsos-sim -- the /node/<id> proxy is already there,
    and an id NOT in this list is refused rather than served by node 1:

        export AEROSLS_NODES="$NODES_ENV"

==> Ctrl-C stops the cluster, or run './run-cluster.sh --stop' elsewhere.
EOF

wait
