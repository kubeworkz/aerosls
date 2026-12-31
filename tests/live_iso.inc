# tests/live_iso.inc — shared live-ISO refresh for probe guards.
#
# A tracked sls_operating_system.iso can be older than the kernel, sidecar or
# Makefile sources in the checkout.  These guards must not boot that stale
# image: ensure_fresh_iso() rebuilds it from the current tree with
# `make x86-iso` and caches the result with a fingerprint of the build inputs,
# so the first live guard in a run pays for the refresh and later guards reuse
# the fresh image.  The stamp lives outside the tree (in the system temp dir)
# so guards leave no untracked files behind.

_live_iso_fingerprint() {
    local root="$1"
    (
        cd "$root" || exit 1
        {
            if git rev-parse --git-dir >/dev/null 2>&1; then
                git rev-parse HEAD 2>/dev/null || true
                git status --porcelain -- kernel arch drivers net user Makefile \
                    grub.cfg sidecars.cpio sidecars.cpio.digest \
                    sidecars.cpio.sha256 sidecars.cpio.stamps 2>/dev/null || true
                git diff --name-only HEAD -- kernel arch drivers net user \
                    Makefile grub.cfg sidecars.cpio sidecars.cpio.digest \
                    sidecars.cpio.sha256 sidecars.cpio.stamps 2>/dev/null |
                    LC_ALL=C sort |
                    while IFS= read -r f; do
                        [ -f "$f" ] && sha256sum -- "$f"
                    done
                git ls-files --others --exclude-standard -- kernel arch drivers \
                    net user Makefile grub.cfg sidecars.cpio \
                    sidecars.cpio.digest sidecars.cpio.sha256 \
                    sidecars.cpio.stamps 2>/dev/null |
                    LC_ALL=C sort |
                    while IFS= read -r f; do
                        [ -f "$f" ] && sha256sum -- "$f"
                    done
            else
                find kernel arch drivers net user Makefile grub.cfg \
                    sidecars.cpio sidecars.cpio.digest sidecars.cpio.sha256 \
                    sidecars.cpio.stamps -type f -not -path 'user/target/*' \
                    -not -name '*.o' -not -name '*.d' -print 2>/dev/null |
                    LC_ALL=C sort |
                    while IFS= read -r f; do
                        sha256sum -- "$f"
                    done
            fi
            for f in Makefile grub.cfg sidecars.cpio sidecars.cpio.digest \
                     sidecars.cpio.sha256 sidecars.cpio.stamps; do
                [ -f "$f" ] && sha256sum -- "$f"
            done
            if git -C ../qemu rev-parse --git-dir >/dev/null 2>&1; then
                git -C ../qemu rev-parse HEAD 2>/dev/null || true
            fi
        } | sha256sum | cut -d' ' -f1
    )
}

ensure_fresh_iso() {
    local root="${1:-.}"
    local iso="$root/sls_operating_system.iso"
    local tmp="${TMPDIR:-/tmp}"
    local key stamp fp iso_sha cc ld log stored_fp stored_iso

    if ! command -v make >/dev/null 2>&1; then
        echo "ABORT: cannot refresh $iso — make not found." >&2
        return 2
    fi
    if ! command -v grub-mkrescue >/dev/null 2>&1; then
        echo "ABORT: cannot refresh $iso — grub-mkrescue not found." >&2
        return 2
    fi
    if [ ! -d "$root/../qemu" ]; then
        echo "ABORT: cannot refresh $iso — ../qemu checkout not found." >&2
        return 2
    fi

    key="$(printf '%s' "$root" | sha256sum | cut -c1-16)"
    stamp="$tmp/aerosls-live-iso-$key.stamp"
    fp="$(_live_iso_fingerprint "$root")" || {
        echo "ABORT: cannot fingerprint live ISO inputs for $root." >&2
        return 2
    }
    if [ -s "$iso" ] && [ -r "$stamp" ]; then
        read -r stored_fp stored_iso < "$stamp" || true
        if [ "${stored_fp:-}" = "$fp" ] && [ -n "${stored_iso:-}" ] && \
           [ "$(sha256sum -- "$iso" | cut -d' ' -f1)" = "$stored_iso" ]; then
            return 0
        fi
    fi

    cc="${X86_CC:-}"
    ld="${X86_LD:-}"
    if [ -z "$cc" ] || [ -z "$ld" ]; then
        if command -v gcc >/dev/null 2>&1 && command -v ld >/dev/null 2>&1; then
            cc="${cc:-gcc}"
            ld="${ld:-ld}"
        else
            cc="${cc:-x86_64-elf-gcc}"
            ld="${ld:-x86_64-elf-ld}"
        fi
    fi
    if ! command -v "$cc" >/dev/null 2>&1 || ! command -v "$ld" >/dev/null 2>&1; then
        echo "ABORT: cannot refresh $iso — compiler $cc/$ld not found." >&2
        return 2
    fi

    log="$(mktemp "$tmp/aerosls-live-iso.XXXXXX.log")"
    echo "[live-iso] refreshing sls_operating_system.iso with make X86_CC=$cc X86_LD=$ld x86-iso"
    if ! make -C "$root" X86_CC="$cc" X86_LD="$ld" x86-iso >"$log" 2>&1; then
        echo "FAIL: make x86-iso failed while refreshing $iso:" >&2
        tail -40 "$log" >&2
        echo "      build log kept at $log" >&2
        return 1
    fi
    rm -f "$log"
    if [ ! -s "$iso" ]; then
        echo "FAIL: make x86-iso did not produce $iso" >&2
        return 1
    fi
    iso_sha="$(sha256sum -- "$iso" | cut -d' ' -f1)"
    printf '%s %s\n' "$fp" "$iso_sha" > "$stamp" 2>/dev/null || true
    return 0
}

# One shared default-ISO boot for every live probe/fault guard.
#
# These guards all read serial markers from the same default QEMU command line
# (`-cdrom sls_operating_system.iso ... -smp 4`). Booting that ISO once and
# reusing the serial log removes twelve redundant multi-minute boots from the
# kernel-guards job. The cache is keyed by the ISO's sha256 and lives in the
# system temp dir so guards leave no untracked files behind.
_live_probe_markers() {
    printf '%s
'         E7AR-END E7EP-OK E7EX-OK E7FX-OK E7OA-OK E7TG-LIMIT-OK E7VD-CLOCK-OK         SIGHAND-OK SIGRET-OK XSTDQ-WAIT-OK E7CHLD-FUTEX-WAIT-OK         E7AB-ARM E7AB-LEAP E7AB-OK E7FR-ARM E7FR-OK E7RV-ARM E7RV-OK         E7FH-ARM E7FH-OK E7TD-FAULT-ARM E7TD-GROUP-ARM
}

live_probe_boot() {
    local dest="${1:?live_probe_boot needs a destination log path}"
    local iso="sls_operating_system.iso"
    local tmp="${TMPDIR:-/tmp}"
    local sha cache log qerr img accel pid timeout waited missing marker
    [ -s "$iso" ] || {
        echo "ABORT: $iso missing — cannot boot the live probe set." >&2
        return 2
    }
    sha="$(sha256sum -- "$iso" | cut -d' ' -f1)"
    cache="$tmp/aerosls-live-probe-$sha"
    log="$cache/boot.log"
    qerr="$cache/qemu.err"
    img="$cache/disk.img"
    if [ -s "$log" ] && [ -f "$cache/done" ]; then
        cp "$log" "$dest"
        echo "[live-probe] reusing shared boot log $log"
        return 0
    fi
    command -v qemu-system-x86_64 >/dev/null 2>&1 || {
        echo "ABORT: qemu-system-x86_64 not found — the live half cannot run here." >&2
        return 2
    }
    rm -rf "$cache"
    mkdir -p "$cache" || return 1
    qemu-img create -f raw "$img" 10G >/dev/null 2>&1 || {
        echo "FAIL: qemu-img create failed for the shared probe boot" >&2
        return 1
    }
    accel="${QEMU_ACCEL:-}"
    if [ -z "$accel" ]; then
        if [ -e /dev/kvm ] && [ -r /dev/kvm ]; then
            accel="-accel kvm"
        else
            accel="-accel tcg,thread=multi"
        fi
    fi
    timeout="${LIVE_PROBE_BOOT_TIMEOUT:-1200}"
    echo "[live-probe] booting $iso once for all probe guards (wait up to ${timeout}s)"
    qemu-system-x86_64 -cdrom "$iso"         -drive id=disk,file="$img",if=none,format=raw         -device nvme,drive=disk,serial=slsdev0         -netdev user,id=net0         -device e1000,netdev=net0,mac=52:54:00:12:34:01         -display none -m 4G -smp 4 -boot d -no-reboot         $accel         -serial file:"$log" 2>"$qerr" &
    pid=$!
    waited=0
    while [ "$waited" -lt "$timeout" ]; do
        missing=0
        while IFS= read -r marker; do
            if ! grep -aqF "$marker" "$log" 2>/dev/null; then
                missing=$((missing + 1))
                break
            fi
        done <<EOF_MARKERS
$(_live_probe_markers)
EOF_MARKERS
        [ "$missing" -eq 0 ] && break
        kill -0 "$pid" 2>/dev/null || break
        sleep 1
        waited=$((waited + 1))
    done
    missing=0
    while IFS= read -r marker; do
        grep -aqF "$marker" "$log" 2>/dev/null || missing=$((missing + 1))
    done <<EOF_MARKERS
$(_live_probe_markers)
EOF_MARKERS
    if [ "$missing" -eq 0 ]; then
        echo "[live-probe] shared boot log complete after ${waited}s"
    else
        echo "[live-probe] shared boot log incomplete after ${waited}s: ${missing} marker(s) missing (kept at $log)" >&2
        [ -s "$qerr" ] && sed 's/^/      qemu: /' "$qerr" >&2
        tail -20 "$log" 2>/dev/null | sed 's/^/      /' >&2
    fi
    kill "$pid" 2>/dev/null
    wait "$pid" 2>/dev/null || true
    rm -f "$img" "$qerr"
    [ -s "$log" ] && cp "$log" "$dest"
    printf '%s %s
' "$waited" "$missing" > "$cache/done"
    return 0
}
