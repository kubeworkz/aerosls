#ifndef SLS_APP_BUNDLE_H
#define SLS_APP_BUNDLE_H

/*
 * app_bundle.h — increment A1a of docs/AeroSLS-App-Bundle-Plan-v0.1.md:
 * the KERNEL reader for the app-bundle format that tools/app_bundle.py
 * writes (increment A0).
 *
 * ─── Why this file exists ─────────────────────────────────────────────────
 * A0 landed the format as a host-side Python writer and reader. Nothing in
 * the kernel could read `SLSAB001`, so an install verb had nothing to parse
 * (gap G2: "no path today accepts an app's bytes"). This is that reader.
 * A1a is deliberately source-only plus a host test — the same shape A0 took —
 * because the format is verifiable by feeding it the writer's own bytes, and
 * a boot gate for the import verb comes with A1b.
 *
 * ─── The format, exactly as A0 pins it ────────────────────────────────────
 *
 *     header (512 bytes) | record (EnvCkptRecord, 784) | payload | extent
 *
 * Little-endian, fixed field order, no padding. tools/app_bundle.py is the
 * authority for the layout; every offset below is copied from it and the
 * host test (tests/app_bundle_kernel_check.sh) refuses a disagreement by
 * feeding the Python writer's own bytes to this reader.
 *
 * ─── The refusals are named, not just non-zero ────────────────────────────
 * Every code below is the SAME string the Python tool prints, so an import
 * can refuse the part that is wrong and a test can require the right code
 * rather than "something failed". A refusal never half-accepts: this reader
 * fills the caller's view only on AB_OK.
 */

#include <stdint.h>

#define AB_MAGIC          "SLSAB001"
#define AB_MAGIC_LEN      8
#define AB_VERSION        1
#define AB_HEADER_SIZE    512
#define AB_DIGEST_LEN     32
#define AB_NAME_MAX       64
#define AB_APP_VERSION_MAX 32
#define AB_ARCH_MAX       16
#define AB_RESERVED_LEN   208

/* Header field offsets — the order the header is laid down. */
#define AB_OFF_MAGIC              0
#define AB_OFF_VERSION            8
#define AB_OFF_HEADER_SIZE        12
#define AB_OFF_DIGEST             16
#define AB_OFF_RECORD_DIGEST      48
#define AB_OFF_PAYLOAD_DIGEST     80
#define AB_OFF_EXTENT_DIGEST      112
#define AB_OFF_RECORD_LEN         144
#define AB_OFF_PAYLOAD_LEN        152
#define AB_OFF_EXTENT_LEN         160
#define AB_OFF_RECORD_VERSION     168
#define AB_OFF_RECORD_SIZE        172
#define AB_OFF_CAPTURED_PARTITION 176
#define AB_OFF_CAPTURED_INDEX     180
#define AB_OFF_FLAGS              184
#define AB_OFF_NAME_LEN           188
#define AB_OFF_NAME               192
#define AB_OFF_APP_VERSION        256
#define AB_OFF_ARCH               288
#define AB_OFF_RESERVED           304
#define AB_OFF_MANIFEST_LEN       304   /* u64, head of the reserved run */
#define AB_MANIFEST_ZONE          312   /* bytes here..end must be zero */

/* ─── A1b: the cold class, as a LENGTH ─────────────────────────────────────
 * A cold bundle carries a packed 310 sidecar manifest AND the app's image
 * bytes, because octet_create_sidecar() runs from a manifest and there is no
 * execve. The layout rides only the head of the reserved run, so no header
 * field moves:
 *
 *   reserved[0..8]   =>  manifest_len (u64); zero means a plain bundle
 *   nonzero          =>  payload = manifest || image
 *
 * One fact, one field: there is no flag to disagree with the length. An A0
 * bundle writes the whole reserved run zero, so it stays byte-identical and
 * reads as plain. The flags word defines no bits yet, so ANY nonzero value is
 * refused by name: a newer bundle that claims one cannot be mis-split here. */
#define AB_KNOWN_FLAGS            0x0u

/* The record the header must describe, from kernel/env_ckpt.h. A1a reads the
 * record as bytes; it does not interpret fields beyond these, because the
 * import must refuse a layout it does not know rather than guess at one. */
#define AB_RECORD_SIZE     784
#define AB_RECORD_MAGIC    0x534C53454E564B31ULL  /* "SLSENVK1" */
#define AB_RECORD_VERSION  2
#define AB_REC_OFF_MAGIC   0
#define AB_REC_OFF_VERSION 8
#define AB_REC_OFF_SIZE    12

/* The placement facts §4 re-keys at import, as (offset, length) runs into the
 * record. The identity digest is taken over the record with these zeroed, so
 * an imported bundle digests the same as the exported one. Copied from
 * tools/app_bundle.py PLACEMENT_RUNS; the host test pins the two. */
#define AB_PLACEMENT_RUNS  6
struct AppBundleRun { uint32_t off; uint32_t len; };

/* Refusal codes. The strings are the A0 tool's own codes. */
#define AB_OK                    0
#define AB_REFUSE_TRUNCATED      1
#define AB_REFUSE_MAGIC          2
#define AB_REFUSE_HEADER_SIZE    3
#define AB_REFUSE_VERSION        4
#define AB_REFUSE_RESERVED       5
#define AB_REFUSE_LENGTH         6
#define AB_REFUSE_RECORD_MAGIC   7
#define AB_REFUSE_RECORD_VERSION 8
#define AB_REFUSE_RECORD_SIZE    9
#define AB_REFUSE_RECORD_DIGEST  10
#define AB_REFUSE_PAYLOAD_DIGEST 11
#define AB_REFUSE_EXTENT_DIGEST  12
#define AB_REFUSE_DIGEST         13
#define AB_REFUSE_ARGS           14   /* no buffer, or no view to fill */
#define AB_REFUSE_FLAGS          15   /* a flags bit this format does not define */
#define AB_REFUSE_MANIFEST       16   /* the cold split does not add up */
#define AB_REFUSE_CAP            17   /* import destination not in a caller MEM cap */
#define AB_REFUSE_QUOTA          18   /* the store's extent cannot be charged */
#define AB_REFUSE_STORE          19   /* no store: bad partition, slot or identity */

/* A verified bundle, split into its parts. The pointers address the caller's
 * buffer; nothing is copied except the fixed-size text fields. */
struct AppBundleView {
    const uint8_t* record;
    uint32_t       record_len;
    const uint8_t* payload;
    uint32_t       payload_len;
    const uint8_t* manifest;      /* cold class: payload[0..manifest_len) */
    uint32_t       manifest_len;
    const uint8_t* image;         /* cold class: payload[manifest_len..)  */
    uint32_t       image_len;
    const uint8_t* extent;
    uint32_t       extent_len;
    uint32_t       captured_partition;   /* provenance, not identity */
    uint32_t       captured_index;
    uint32_t       flags;
    uint8_t        digest[AB_DIGEST_LEN]; /* the identity digest as verified */
    char           name[AB_NAME_MAX + 1];
    char           app_version[AB_APP_VERSION_MAX + 1];
    char           arch[AB_ARCH_MAX + 1];
};

/* Verify and split one bundle. Returns AB_OK and fills `out`, or a named
 * AB_REFUSE_* code and leaves `out` zeroed. `len` is the whole file. */
int app_bundle_read(const void* raw, uint32_t len, struct AppBundleView* out);

/* ─── The bundle this boot bound ───────────────────────────────────────────
 * The initrd path finds boot/app.bundle and binds its bytes here; a host gate
 * that already has the bundle file binds it directly. One binding serves both
 * import verbs: the cold one (330, kernel/app_import.c) and the warm one (331,
 * kernel/app_bundle_entry.c) read the SAME bytes, so neither can be handed a
 * bundle the other would parse differently. */
int app_bundle_bind(const uint8_t* raw, uint32_t len);

/* 1 and the bound bytes when one is bound, 0 otherwise. */
int app_bundle_bound(const uint8_t** raw, uint32_t* len);

/* The code's name, for a log line or a test's expected-code comparison. */
const char* app_bundle_refusal_name(int code);

#endif /* SLS_APP_BUNDLE_H */
