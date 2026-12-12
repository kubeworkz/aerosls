/*
 * app_bundle.c — the kernel's reader for the A0 bundle format (A1a).
 *
 * The check ORDER is the Python writer's order on purpose. A test that flips
 * one field expects one named code; if this file checked the parts before the
 * header that names them, the same bytes would produce a different code and
 * the two implementations would have silently different contracts. Every
 * refusal below is therefore in tools/app_bundle.py's read_bundle() sequence.
 *
 * The whole-bundle digest is streamed: the header's canonical form and the
 * record's canonical form are hashed first, then the payload and the extent
 * straight from the caller's buffer, so a 9 MiB bundle costs no second copy.
 * Only the 512-byte header and the 784-byte record are copied, because their
 * canonical forms need runs zeroed.
 */

#include "app_bundle.h"
#include "sha256.h"

#include <stddef.h>

/* ─── Little-endian readers (no unaligned loads: bundles are byte streams) ── */
static uint32_t ab_le32(const uint8_t* p) {
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) |
           ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

static uint64_t ab_le64(const uint8_t* p) {
    return (uint64_t)ab_le32(p) | ((uint64_t)ab_le32(p + 4) << 32);
}

static const struct AppBundleRun ab_placement_runs[AB_PLACEMENT_RUNS] = {
    { 16, 8 },   /* sequence */
    { 24, 4 },   /* partition_id */
    { 28, 4 },   /* index */
    { 36, 4 },   /* console_id */
    { 56, 16 },  /* chans[4] */
    { 72, 8 },   /* state_lba */
};

static void ab_zero(uint8_t* p, uint32_t len) {
    for (uint32_t i = 0; i < len; i++) p[i] = 0;
}

static int ab_all_zero(const uint8_t* p, uint32_t len) {
    for (uint32_t i = 0; i < len; i++) {
        if (p[i] != 0) return 0;
    }
    return 1;
}

static void ab_copy_text(char* dst, uint32_t dst_len, const uint8_t* src,
                         uint32_t src_len) {
    uint32_t i = 0;
    if (dst_len == 0) return;
    for (; i + 1 < dst_len && i < src_len && src[i] != 0; i++) dst[i] = (char)src[i];
    dst[i] = 0;
}

static int ab_same(const uint8_t* a, const uint8_t* b, uint32_t len) {
    for (uint32_t i = 0; i < len; i++) {
        if (a[i] != b[i]) return 0;
    }
    return 1;
}

const char* app_bundle_refusal_name(int code) {
    switch (code) {
    case AB_OK:                    return "AB_OK";
    case AB_REFUSE_TRUNCATED:      return "AB_REFUSE_TRUNCATED";
    case AB_REFUSE_MAGIC:          return "AB_REFUSE_MAGIC";
    case AB_REFUSE_HEADER_SIZE:    return "AB_REFUSE_HEADER_SIZE";
    case AB_REFUSE_VERSION:        return "AB_REFUSE_VERSION";
    case AB_REFUSE_RESERVED:       return "AB_REFUSE_RESERVED";
    case AB_REFUSE_LENGTH:         return "AB_REFUSE_LENGTH";
    case AB_REFUSE_RECORD_MAGIC:   return "AB_REFUSE_RECORD_MAGIC";
    case AB_REFUSE_RECORD_VERSION: return "AB_REFUSE_RECORD_VERSION";
    case AB_REFUSE_RECORD_SIZE:    return "AB_REFUSE_RECORD_SIZE";
    case AB_REFUSE_RECORD_DIGEST:  return "AB_REFUSE_RECORD_DIGEST";
    case AB_REFUSE_PAYLOAD_DIGEST: return "AB_REFUSE_PAYLOAD_DIGEST";
    case AB_REFUSE_EXTENT_DIGEST:  return "AB_REFUSE_EXTENT_DIGEST";
    case AB_REFUSE_DIGEST:         return "AB_REFUSE_DIGEST";
    case AB_REFUSE_ARGS:           return "AB_REFUSE_ARGS";
    case AB_REFUSE_FLAGS:          return "AB_REFUSE_FLAGS";
    case AB_REFUSE_MANIFEST:       return "AB_REFUSE_MANIFEST";
    case AB_REFUSE_CAP:            return "AB_REFUSE_CAP";
    case AB_REFUSE_QUOTA:          return "AB_REFUSE_QUOTA";
    case AB_REFUSE_STORE:          return "AB_REFUSE_STORE";
    default:                       return "AB_REFUSE_UNKNOWN";
    }
}

/* The bundle this boot bound (see kernel/app_bundle.h). One binding for both
 * import verbs, in the module that already owns the bundle's bytes. */
static const uint8_t* ab_bound_raw;
static uint32_t       ab_bound_len;

int app_bundle_bind(const uint8_t* raw, uint32_t len) {
    if (!raw || len == 0) return 0;
    ab_bound_raw = raw;
    ab_bound_len = len;
    return 1;
}

int app_bundle_bound(const uint8_t** raw, uint32_t* len) {
    if (!ab_bound_raw || ab_bound_len == 0) return 0;
    if (raw) *raw = ab_bound_raw;
    if (len) *len = ab_bound_len;
    return 1;
}

int app_bundle_read(const void* raw_in, uint32_t len, struct AppBundleView* out) {
    const uint8_t* raw = (const uint8_t*)raw_in;

    if (!raw || !out) return AB_REFUSE_ARGS;
    ab_zero((uint8_t*)out, (uint32_t)sizeof(*out));

    /* ── The header's own identity, in the writer's order ───────────────── */
    if (len < AB_HEADER_SIZE) return AB_REFUSE_TRUNCATED;
    if (!ab_same(raw + AB_OFF_MAGIC, (const uint8_t*)AB_MAGIC, AB_MAGIC_LEN))
        return AB_REFUSE_MAGIC;
    if (ab_le32(raw + AB_OFF_HEADER_SIZE) != AB_HEADER_SIZE)
        return AB_REFUSE_HEADER_SIZE;
    if (ab_le32(raw + AB_OFF_VERSION) != AB_VERSION)
        return AB_REFUSE_VERSION;
    /* The reserved run's head is the cold layout's manifest length; the rest
     * must be zero, or the header is carrying a field this code does not
     * know about. */
    if (!ab_all_zero(raw + AB_MANIFEST_ZONE,
                     AB_RESERVED_LEN - (AB_MANIFEST_ZONE - AB_OFF_RESERVED)))
        return AB_REFUSE_RESERVED;
    uint32_t flags = ab_le32(raw + AB_OFF_FLAGS);
    /* No flag bit is defined yet: the cold class is the manifest length alone. */
    if (flags & ~AB_KNOWN_FLAGS) return AB_REFUSE_FLAGS;
    uint64_t manifest_len = ab_le64(raw + AB_OFF_MANIFEST_LEN);

    /* ── The declared parts must be exactly the file ────────────────────── */
    uint64_t rl = ab_le64(raw + AB_OFF_RECORD_LEN);
    uint64_t pl = ab_le64(raw + AB_OFF_PAYLOAD_LEN);
    uint64_t el = ab_le64(raw + AB_OFF_EXTENT_LEN);
    if (rl > (uint64_t)len || pl > (uint64_t)len || el > (uint64_t)len)
        return AB_REFUSE_LENGTH;
    uint64_t total = (uint64_t)AB_HEADER_SIZE + rl + pl + el;
    if (total != (uint64_t)len) return AB_REFUSE_LENGTH;

    const uint8_t* record  = raw + AB_HEADER_SIZE;
    const uint8_t* payload = record + (uint32_t)rl;
    const uint8_t* extent  = payload + (uint32_t)pl;
    uint32_t rlen = (uint32_t)rl;
    uint32_t plen = (uint32_t)pl;
    uint32_t elen = (uint32_t)el;

    /* ── The record must be the one the header names ────────────────────── */
    if (ab_le32(raw + AB_OFF_RECORD_VERSION) != AB_RECORD_VERSION)
        return AB_REFUSE_RECORD_VERSION;
    if (ab_le32(raw + AB_OFF_RECORD_SIZE) != AB_RECORD_SIZE ||
        rlen != AB_RECORD_SIZE)
        return AB_REFUSE_RECORD_SIZE;
    if (ab_le64(record + AB_REC_OFF_MAGIC) != AB_RECORD_MAGIC)
        return AB_REFUSE_RECORD_MAGIC;
    if (ab_le32(record + AB_REC_OFF_VERSION) !=
        ab_le32(raw + AB_OFF_RECORD_VERSION))
        return AB_REFUSE_RECORD_VERSION;
    if (ab_le32(record + AB_REC_OFF_SIZE) !=
        ab_le32(raw + AB_OFF_RECORD_SIZE))
        return AB_REFUSE_RECORD_SIZE;

    uint32_t name_len = ab_le32(raw + AB_OFF_NAME_LEN);
    if (name_len == 0 || name_len > AB_NAME_MAX) return AB_REFUSE_LENGTH;

    /* ── The canonical record: placement zeroed, content untouched ──────── */
    uint8_t record_canon[AB_RECORD_SIZE];
    for (uint32_t i = 0; i < AB_RECORD_SIZE; i++) record_canon[i] = record[i];
    for (int i = 0; i < AB_PLACEMENT_RUNS; i++) {
        const struct AppBundleRun* r = &ab_placement_runs[i];
        ab_zero(record_canon + r->off, r->len);
    }

    uint8_t want[AB_DIGEST_LEN];
    if (manifest_len != 0) {
        if (manifest_len > (uint64_t)plen) return AB_REFUSE_MANIFEST;
        if ((uint32_t)manifest_len == plen) return AB_REFUSE_MANIFEST;
    }

    sha256(record_canon, AB_RECORD_SIZE, want);
    if (!ab_same(want, raw + AB_OFF_RECORD_DIGEST, AB_DIGEST_LEN))
        return AB_REFUSE_RECORD_DIGEST;

    sha256(payload, plen, want);
    if (!ab_same(want, raw + AB_OFF_PAYLOAD_DIGEST, AB_DIGEST_LEN))
        return AB_REFUSE_PAYLOAD_DIGEST;

    sha256(extent, elen, want);
    if (!ab_same(want, raw + AB_OFF_EXTENT_DIGEST, AB_DIGEST_LEN))
        return AB_REFUSE_EXTENT_DIGEST;

    /* ── The identity digest: canonical header + canonical record + parts ─ */
    uint8_t header_canon[AB_HEADER_SIZE];
    for (uint32_t i = 0; i < AB_HEADER_SIZE; i++) header_canon[i] = raw[i];
    ab_zero(header_canon + AB_OFF_DIGEST, AB_DIGEST_LEN);
    ab_zero(header_canon + AB_OFF_CAPTURED_PARTITION, 4);
    ab_zero(header_canon + AB_OFF_CAPTURED_INDEX, 4);

    sha256_ctx ctx;
    sha256_init(&ctx);
    sha256_update(&ctx, header_canon, AB_HEADER_SIZE);
    sha256_update(&ctx, record_canon, AB_RECORD_SIZE);
    sha256_update(&ctx, payload, plen);
    sha256_update(&ctx, extent, elen);
    sha256_final(&ctx, want);
    if (!ab_same(want, raw + AB_OFF_DIGEST, AB_DIGEST_LEN))
        return AB_REFUSE_DIGEST;

    /* ── Verified: split it, without touching the caller's bytes ────────── */
    out->record         = record;
    out->record_len     = rlen;
    out->payload        = payload;
    out->payload_len    = plen;
    out->extent         = extent;
    out->extent_len     = elen;
    out->captured_partition = ab_le32(raw + AB_OFF_CAPTURED_PARTITION);
    out->captured_index = ab_le32(raw + AB_OFF_CAPTURED_INDEX);
    out->flags          = flags;
    out->manifest_len   = (uint32_t)manifest_len;
    out->manifest       = manifest_len != 0 ? payload : 0;
    out->image          = payload + out->manifest_len;
    out->image_len      = plen - out->manifest_len;
    for (uint32_t i = 0; i < AB_DIGEST_LEN; i++)
        out->digest[i] = raw[AB_OFF_DIGEST + i];
    ab_copy_text(out->name, sizeof(out->name), raw + AB_OFF_NAME, AB_NAME_MAX);
    ab_copy_text(out->app_version, sizeof(out->app_version),
                 raw + AB_OFF_APP_VERSION, AB_APP_VERSION_MAX);
    ab_copy_text(out->arch, sizeof(out->arch), raw + AB_OFF_ARCH, AB_ARCH_MAX);
    return AB_OK;
}
