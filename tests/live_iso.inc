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
