#!/usr/bin/env bash
# tools/busybox_live_host_test.sh — run the BusyBox applet boot check on a
# live host without touching its running cluster or checkout.
#
# Build the two scratch ISOs elsewhere first:
#   make x86-iso-busybox BUSYBOX_SET=1 BUSYBOX_ISO=/path/busybox_1.iso
#   make x86-iso-busybox BUSYBOX_SET=2 BUSYBOX_ISO=/path/busybox_2.iso
#
# On the live host:
#   tools/busybox_live_host_test.sh \
#       --iso1 /path/busybox_1.iso --iso2 /path/busybox_2.iso
#
# The script exports the chosen commit with `git archive` into a temp
# checkout, runs tests/busybox_applets_check.sh with BUSYBOX_SKIP_BUILD=1,
# caps the QEMU run with a transient systemd scope, and removes the temp
# checkout on exit. It never runs deploy.sh, pm2, or run-cluster.sh.
set -u
set -o pipefail

usage() {
    cat <<'EOF'
usage: tools/busybox_live_host_test.sh --iso1 PATH --iso2 PATH [options]

required:
  --iso1 PATH             Prebuilt BusyBox set-1 scratch ISO
  --iso2 PATH             Prebuilt BusyBox set-2 scratch ISO

options:
  --commit REF            Commit to export to the temp checkout (default: HEAD)
  --repo PATH             Git repository root (default: parent of this script)
  --results-dir DIR       Directory for the check log and health snapshots
                          (default: new temp dir under TMPDIR; kept after exit)
  --memory-max SIZE       systemd MemoryMax cap (default: 5G)
  --cpu-quota PERCENT     systemd CPUQuota cap (default: 150%)
  --cpus LIST             systemd AllowedCPUs list, e.g. 6,7 (default: all)
  --nice N                nice value for the scope (default: 10)
  --timeout SECONDS       Wall-clock timeout for the whole check (default: 1500)
  --boot-wait SECONDS     BUSYBOX_WAIT per ISO boot (default: 600)
  --health-url URL        Optional live health URL checked before and after
  --dry-run               Validate inputs, create the temp checkout, and stop
  -h, --help              Show this help

Resource caps are mandatory. The script uses `systemd-run --scope` as root,
or `systemd-run --user --scope` as a normal user, and exits if neither works.
EOF
}

die() {
    printf 'ERROR: %s\n' "$*" >&2
    exit 2
}

say() {
    printf '[busybox-live] %s\n' "$*"
}

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
ISO1=""
ISO2=""
COMMIT_REF="HEAD"
RESULTS_DIR=""
MEMORY_MAX="${AEROSLS_BUSYBOX_MEMORY_MAX:-5G}"
CPU_QUOTA="${AEROSLS_BUSYBOX_CPU_QUOTA:-150%}"
CPUS=""
NICE_VALUE=10
RUN_TIMEOUT=1500
BOOT_WAIT=600
HEALTH_URL=""
DRY_RUN=0

while [ $# -gt 0 ]; do
    case "$1" in
        --iso1) ISO1="${2:-}"; shift 2 ;;
        --iso2) ISO2="${2:-}"; shift 2 ;;
        --commit) COMMIT_REF="${2:-}"; shift 2 ;;
        --repo) REPO_ROOT="${2:-}"; shift 2 ;;
        --results-dir) RESULTS_DIR="${2:-}"; shift 2 ;;
        --memory-max) MEMORY_MAX="${2:-}"; shift 2 ;;
        --cpu-quota) CPU_QUOTA="${2:-}"; shift 2 ;;
        --cpus) CPUS="${2:-}"; shift 2 ;;
        --nice) NICE_VALUE="${2:-}"; shift 2 ;;
        --timeout) RUN_TIMEOUT="${2:-}"; shift 2 ;;
        --boot-wait) BOOT_WAIT="${2:-}"; shift 2 ;;
        --health-url) HEALTH_URL="${2:-}"; shift 2 ;;
        --dry-run) DRY_RUN=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) usage >&2; die "unknown option: $1" ;;
    esac
done

[ -n "$ISO1" ] || die "--iso1 is required"
[ -n "$ISO2" ] || die "--iso2 is required"
[ -d "$REPO_ROOT/.git" ] || [ -f "$REPO_ROOT/.git" ] || die "not a git worktree: $REPO_ROOT"
[ -f "$ISO1" ] && [ -r "$ISO1" ] && [ -s "$ISO1" ] || die "ISO 1 is missing, unreadable, or empty: $ISO1"
[ -f "$ISO2" ] && [ -r "$ISO2" ] && [ -s "$ISO2" ] || die "ISO 2 is missing, unreadable, or empty: $ISO2"
if [ "$ISO1" = "$ISO2" ] || [ "$(readlink -f "$ISO1")" = "$(readlink -f "$ISO2")" ]; then
    die "--iso1 and --iso2 must be different files (set 1 and set 2 are different profiles)"
fi
[[ "$MEMORY_MAX" =~ ^[0-9]+[KMGTP]?$ ]] || die "invalid --memory-max: $MEMORY_MAX"
[[ "$CPU_QUOTA" =~ ^[0-9]+%$ ]] || die "invalid --cpu-quota: $CPU_QUOTA"
[ "$NICE_VALUE" -ge 0 ] 2>/dev/null && [ "$NICE_VALUE" -le 19 ] 2>/dev/null || die "--nice must be 0..19"
[ "$RUN_TIMEOUT" -gt 0 ] 2>/dev/null || die "--timeout must be a positive integer"
[ "$BOOT_WAIT" -gt 0 ] 2>/dev/null || die "--boot-wait must be a positive integer"
if [ -n "$CPUS" ]; then
    [[ "$CPUS" =~ ^[0-9]+([,-][0-9]+)*$ ]] || die "invalid --cpus list: $CPUS"
fi

for tool in git tar sha256sum qemu-system-x86_64 qemu-img timeout; do
    command -v "$tool" >/dev/null 2>&1 || die "required tool not found: $tool"
done
if [ -n "$HEALTH_URL" ]; then
    command -v curl >/dev/null 2>&1 || die "--health-url requires curl"
fi

COMMIT_SHA="$(git -C "$REPO_ROOT" rev-parse --verify "${COMMIT_REF}^{commit}" 2>/dev/null)" ||
    die "cannot resolve commit: $COMMIT_REF"
ISO1_ABS="$(readlink -f "$ISO1")"
ISO2_ABS="$(readlink -f "$ISO2")"
ISO1_SHA="$(sha256sum "$ISO1_ABS" | awk '{print $1}')"
ISO2_SHA="$(sha256sum "$ISO2_ABS" | awk '{print $1}')"

if [ -z "$RESULTS_DIR" ]; then
    RESULTS_DIR="$(mktemp -d "${TMPDIR:-/tmp}/aerosls-busybox-live-results.XXXXXX")" ||
        die "cannot create results directory"
else
    mkdir -p "$RESULTS_DIR" || die "cannot create results directory: $RESULTS_DIR"
fi
RESULTS_DIR="$(readlink -f "$RESULTS_DIR")"
LOG_FILE="$RESULTS_DIR/busybox_applets_check.log"

REPO_ROOT="$(readlink -f "$REPO_ROOT")"
WORK_DIR=""
CHILD_PID=""
TAIL_PID=""
SCOPE_UNIT=""
SCOPE_READY=0
QEMU_BASELINE_FILE=""

# List QEMU processes booting one of the two scratch ISOs passed to this run.
# Live cluster nodes use their own cluster/node*.iso paths, so they do not match.
scratch_qemu_pids() {
    local line pid args
    while IFS= read -r line; do
        read -r pid args <<< "$line" || continue
        [ -n "$pid" ] && [ -n "$args" ] || continue
        case "$args" in
            *qemu-system-x86_64*"-cdrom $ISO1_ABS"*|*qemu-system-x86_64*"-cdrom $ISO2_ABS"*)
                printf '%s\n' "$pid" ;;
        esac
    done < <(ps -eww -o pid=,args= 2>/dev/null)
}

# Exclude QEMU processes that were already running before this test started.
scratch_qemu_new_pids() {
    local pid
    while IFS= read -r pid; do
        [ -n "$pid" ] || continue
        grep -qxF "$pid" "$QEMU_BASELINE_FILE" 2>/dev/null || printf '%s\n' "$pid"
    done < <(scratch_qemu_pids)
}

has_scratch_qemu() {
    [ -n "$(scratch_qemu_new_pids)" ]
}

signal_scratch_qemu() {
    local sig="$1" pid
    while IFS= read -r pid; do
        [ -n "$pid" ] || continue
        kill "-$sig" "$pid" 2>/dev/null || true
    done < <(scratch_qemu_new_pids)
}

scope_loaded() {
    [ "$SCOPE_READY" -eq 1 ] || return 1
    local state
    state="$("${SCOPE_CTL[@]}" show --property=LoadState --value "$SCOPE_UNIT" 2>/dev/null)" || return 1
    [ "$state" = "loaded" ]
}

scope_active() {
    [ "$SCOPE_READY" -eq 1 ] || return 1
    "${SCOPE_CTL[@]}" is-active --quiet "$SCOPE_UNIT" 2>/dev/null
}

signal_scope() {
    local sig="$1"
    scope_loaded || return 0
    "${SCOPE_CTL[@]}" kill --kill-whom=all --signal="$sig" "$SCOPE_UNIT" 2>/dev/null || true
}

cleanup() {
    local rc=$?
    local i alive
    trap - EXIT INT TERM
    if [ -n "${TAIL_PID:-}" ] && kill -0 "$TAIL_PID" 2>/dev/null; then
        kill "$TAIL_PID" 2>/dev/null || true
        wait "$TAIL_PID" 2>/dev/null || true
    fi
    say "cleanup: stopping scope ${SCOPE_UNIT:-none} and scratch QEMU children"
    if [ -n "${CHILD_PID:-}" ] && kill -0 "$CHILD_PID" 2>/dev/null; then
        kill -TERM "$CHILD_PID" 2>/dev/null || true
    fi
    signal_scope TERM
    signal_scratch_qemu TERM
    for i in 1 2 3 4 5 6 7 8 9 10 11 12; do
        alive=0
        if [ -n "${CHILD_PID:-}" ] && kill -0 "$CHILD_PID" 2>/dev/null; then alive=1; fi
        if scope_active; then alive=1; fi
        if has_scratch_qemu; then alive=1; fi
        [ "$alive" -eq 0 ] && break
        sleep 1
    done
    if [ -n "${CHILD_PID:-}" ] && kill -0 "$CHILD_PID" 2>/dev/null; then
        kill -KILL "$CHILD_PID" 2>/dev/null || true
    fi
    signal_scope KILL
    signal_scratch_qemu KILL
    if [ "$SCOPE_READY" -eq 1 ] && scope_loaded; then
        "${SCOPE_CTL[@]}" stop "$SCOPE_UNIT" 2>/dev/null || true
    fi
    if [ -n "${CHILD_PID:-}" ]; then
        wait "$CHILD_PID" 2>/dev/null || true
    fi
    if scope_active; then
        say "WARNING: capped scope still active after cleanup: $SCOPE_UNIT"
    fi
    if has_scratch_qemu; then
        say "WARNING: scratch QEMU still present after cleanup: $(scratch_qemu_new_pids | tr '\n' ' ')"
    fi
    if [ -n "${WORK_DIR:-}" ] && [ -d "$WORK_DIR" ]; then
        rm -rf "$WORK_DIR"
    fi
    exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

UNIT_NAME="aerosls-busybox-live-$$-$(date +%s)"
SCOPE_UNIT="${UNIT_NAME}.scope"
SCOPE_CTL=()
CAP_PREFIX=()
if [ "$DRY_RUN" -eq 1 ]; then
    CAP_PREFIX=(systemd-run --scope --quiet --unit="$SCOPE_UNIT")
    SCOPE_CTL=(systemctl --user)
else
    command -v systemd-run >/dev/null 2>&1 ||
        die "systemd-run is required for the mandatory resource caps"
    command -v systemctl >/dev/null 2>&1 ||
        die "systemctl is required to stop the capped scope"
    if [ "$(id -u)" -eq 0 ]; then
        if timeout 10s systemd-run --scope --quiet true >/dev/null 2>&1; then
            CAP_PREFIX=(systemd-run --scope --quiet --unit="$SCOPE_UNIT")
            SCOPE_CTL=(systemctl)
            SCOPE_READY=1
        else
            die "cannot create a capped systemd scope as root; systemd must be running"
        fi
    elif timeout 10s systemd-run --user --scope --quiet true >/dev/null 2>&1; then
        CAP_PREFIX=(systemd-run --user --scope --quiet --unit="$SCOPE_UNIT")
        SCOPE_CTL=(systemctl --user)
        SCOPE_READY=1
    else
        die "cannot create a capped systemd scope; enable systemd --user or run as root"
    fi
fi
CAP_ARGS=("${CAP_PREFIX[@]}" -p "MemoryMax=$MEMORY_MAX" -p "CPUQuota=$CPU_QUOTA")
if [ -n "$CPUS" ]; then
    CAP_ARGS+=(-p "AllowedCPUs=$CPUS")
fi
if [ "$DRY_RUN" -eq 0 ] && scope_loaded; then
    die "scope unit already exists before starting: $SCOPE_UNIT"
fi

say "commit=${COMMIT_SHA} repo=${REPO_ROOT}"
say "iso1=${ISO1_ABS} sha256=${ISO1_SHA}"
say "iso2=${ISO2_ABS} sha256=${ISO2_SHA}"
say "scope=${SCOPE_UNIT}"
say "caps=MemoryMax:${MEMORY_MAX} CPUQuota:${CPU_QUOTA} Nice:${NICE_VALUE}${CPUS:+ AllowedCPUs:${CPUS}}"
say "results=${RESULTS_DIR}"

check_health() {
    local label="$1"
    [ -n "$HEALTH_URL" ] || return 0
    local code
    code="$(curl -sS -m 15 -o "$RESULTS_DIR/health_${label}.json" -w '%{http_code}' "$HEALTH_URL" 2>/dev/null || echo 000)"
    say "live health [${label}]: HTTP ${code}"
    [ "$code" = "200" ]
}

if [ "$DRY_RUN" -eq 0 ] && [ -n "$HEALTH_URL" ]; then
    check_health before || die "live health check failed before the test: $HEALTH_URL"
fi

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/aerosls-busybox-live.XXXXXX")" ||
    die "cannot create temp checkout"
say "checkout=${WORK_DIR}"
if ! git -C "$REPO_ROOT" archive --format=tar "$COMMIT_SHA" | tar -xf - -C "$WORK_DIR"; then
    die "git archive failed for $COMMIT_SHA"
fi
[ -f "$WORK_DIR/tests/busybox_applets_check.sh" ] ||
    die "temp checkout lacks tests/busybox_applets_check.sh"

{
    echo "date_utc=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    echo "commit=$COMMIT_SHA"
    echo "iso1=$ISO1_ABS"
    echo "iso1_sha256=$ISO1_SHA"
    echo "iso2=$ISO2_ABS"
    echo "iso2_sha256=$ISO2_SHA"
    echo "scope=$SCOPE_UNIT"
    echo "memory_max=$MEMORY_MAX"
    echo "cpu_quota=$CPU_QUOTA"
    echo "allowed_cpus=${CPUS:-all}"
    echo "nice=$NICE_VALUE"
    echo "timeout=$RUN_TIMEOUT"
    echo "boot_wait=$BOOT_WAIT"
} > "$RESULTS_DIR/run-info.txt"

QEMU_BASELINE_FILE="$RESULTS_DIR/qemu_baseline_pids"
: > "$QEMU_BASELINE_FILE"
scratch_qemu_pids > "$QEMU_BASELINE_FILE" || true

RUN_CMD=("${CAP_ARGS[@]}" env
    BUSYBOX_SKIP_BUILD=1
    "BUSYBOX_ISO_1=$ISO1_ABS"
    "BUSYBOX_ISO_2=$ISO2_ABS"
    "BUSYBOX_WAIT=$BOOT_WAIT"
    nice -n "$NICE_VALUE"
    timeout --foreground -k 30s "$RUN_TIMEOUT"
    bash tests/busybox_applets_check.sh)

if [ "$DRY_RUN" -eq 1 ]; then
    say "dry-run: temp checkout extracted and removed; would run in ${WORK_DIR}:"
    printf '  %s\n' "${RUN_CMD[*]}"
    say "dry-run complete"
    exit 0
fi

say "starting capped BusyBox boot check"
(
    cd "$WORK_DIR" || exit 2
    exec "${RUN_CMD[@]}"
) > "$LOG_FILE" 2>&1 &
CHILD_PID=$!
say "scope_pid=${CHILD_PID}"
tail -n +1 -f "$LOG_FILE" &
TAIL_PID=$!
wait "$CHILD_PID"
RUN_RC=$?
CHILD_PID=""
if [ -n "$TAIL_PID" ]; then
    kill "$TAIL_PID" 2>/dev/null || true
    wait "$TAIL_PID" 2>/dev/null || true
    TAIL_PID=""
fi

say "check exit=${RUN_RC}"
say "log=${LOG_FILE}"
POST_HEALTH_RC=0
if [ -n "$HEALTH_URL" ]; then
    check_health after || POST_HEALTH_RC=1
fi

if [ "$RUN_RC" -ne 0 ]; then
    exit "$RUN_RC"
fi
if [ "$POST_HEALTH_RC" -ne 0 ]; then
    say "ERROR: live health check failed after the test"
    exit 1
fi
say "PASS: BusyBox applet boot check passed"
