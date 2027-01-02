#!/usr/bin/env bash
# build_busybox_minimal.sh — reproduce fixtures/busybox_minimal.elf.
#
# Builds pinned BusyBox 1.36.1 against pinned musl 1.2.4 as a static,
# non-PIE ET_EXEC linked at 0x40000000, with only the applets the Linux
# shim boot check exercises. The checked-in fixture is this script's
# output. Needs curl, tar, make, a C compiler and network access (or set
# MUSL_TARBALL and BUSYBOX_TARBALL to local copies).
#
# Run from anywhere:
#   bash user/sidecar/fixtures/build_busybox_minimal.sh
#   bash user/sidecar/fixtures/build_busybox_minimal.sh /tmp/busybox.elf
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
OUT="${1:-$HERE/busybox_minimal.elf}"
MUSL_URL="http://archive.ubuntu.com/ubuntu/pool/universe/m/musl/musl_1.2.4.orig.tar.gz"
MUSL_SHA="7a35eae33d5372a7c0da1188de798726f68825513b7ae3ebe97aaaa52114f039"
BUSYBOX_URL="https://busybox.net/downloads/busybox-1.36.1.tar.bz2"
BUSYBOX_SHA="b8cc24c9574d809e7279c3be349795c5d5ceb6fdf19ca709f80cde50e47de314"
# BusyBox embeds its configure timestamp in the banner; pin it and the
# timezone so the rebuilt fixture matches the checked-in bytes.
export TZ=UTC
export SOURCE_DATE_EPOCH=1798221881

W="$(mktemp -d "${TMPDIR:-/tmp}/busybox_minimal.XXXXXX")"
trap 'rm -rf "$W"' EXIT

fetch() {
    local url="$1" out="$2" want="$3" have
    if [ -n "${4:-}" ] && [ -f "$4" ]; then
        cp "$4" "$out"
    else
        curl -fsSL "$url" -o "$out"
    fi
    have="$(sha256sum "$out" | awk '{ print $1 }')"
    [ "$have" = "$want" ] || {
        echo "build_busybox_minimal: sha256 mismatch for $out ($have, want $want)" >&2
        exit 1
    }
}

fetch "$MUSL_URL" "$W/musl.tar.gz" "$MUSL_SHA" "${MUSL_TARBALL:-}"
fetch "$BUSYBOX_URL" "$W/busybox.tar.bz2" "$BUSYBOX_SHA" "${BUSYBOX_TARBALL:-}"

tar -xzf "$W/musl.tar.gz" -C "$W"
tar -xjf "$W/busybox.tar.bz2" -C "$W"

cd "$W/musl-1.2.4"
./configure --prefix="$W/musl-install" --disable-shared >/dev/null
make -j"${JOBS:-$(nproc)}" >/dev/null
make install >/dev/null

awk 'BEGIN { for (i = 0; i < 2000; i++) print "" }' > "$W/answers.txt"
cd "$W/busybox-1.36.1"
make allnoconfig < "$W/answers.txt" >/dev/null 2>&1
for k in STATIC PRINTF ECHO CAT LS WC HEAD TAIL SEQ TRUE FALSE ASH ASH_ECHO \
         GREP SED AWK SORT CUT TR UNIQ TEE \
         MKDIR RMDIR RM CP MV BASENAME DIRNAME \
         ENV SLEEP YES UNAME DATE PWD \
         FIND XARGS CMP MKTEMP STAT REALPATH HOSTNAME \
         TOUCH CHMOD LN TEST TEST1 WHOAMI ID WHICH \
         FEATURE_FIND_MAXDEPTH FEATURE_STAT_FORMAT; do
    sed -i "s/^# CONFIG_$k is not set/CONFIG_$k=y/" .config
    grep -q "^CONFIG_$k=y" .config || echo "CONFIG_$k=y" >> .config
done
make oldconfig < "$W/answers.txt" >/dev/null 2>&1
make -j"${JOBS:-$(nproc)}" \
    CC="$W/musl-install/bin/musl-gcc" \
    LDFLAGS="-no-pie -Wl,-Ttext-segment=0x40000000" >/dev/null
cp busybox "$OUT"
chmod 0644 "$OUT"
echo "built: $OUT ($(wc -c < "$OUT") bytes)"
