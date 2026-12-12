#ifndef SLS_APP_BUNDLE_INSTALL_H
#define SLS_APP_BUNDLE_INSTALL_H

/*
 * app_bundle_install.h — increment A2's third step
 * (docs/AeroSLS-App-Bundle-Plan-v0.1.md §4): the import path itself.
 *
 * ─── The order, and why each step is where it is ──────────────────────────
 * app_bundle_install() runs §4's install order for a WARM bundle, and stops
 * after the record is stored. Nothing it touches can be undone for free, so
 * every refusal happens before the first claim, or rolls its claims back:
 *
 *   1. READ the record out of the bundle into a local EnvCkptRecord.
 *   2. ADMIT it (kernel/app_bundle_admit.c): the record's own validity, the
 *      placement this node would give it, the sequence, the bundle mark.
 *   3. CLAIM a fresh payload slot (kernel/env_payload_slots.c). A capture
 *      skips a claimed slot, so the slot cannot be reused before the blob
 *      that will live there exists.
 *   4. CLAIM a fresh extent through env_storage_attach(), which also charges
 *      the partition's quota and zeroes the extent. The extent the record
 *      will name is then the one this node just gave it.
 *   5. RE-KEY (kernel/app_bundle_rekey.c): the fresh slot, the fresh extent,
 *      the freshly minted channels, this boot's sequence.
 *   6. NAME the environment: partition, index, env_id and console binding are
 *      the created environment's, not the exporting node's. This is the one
 *      place a bundle record's identity changes, and it changes to facts the
 *      caller created — never to values this module invents.
 *   7. STORE the record, last, through env_ckpt_record(). From here the record
 *      is in the table and its bundle mark keeps the crash-replay path away.
 *
 * A refusal at 2 leaves no claim at all — the "a refused bundle stores
 * nothing" clause. A refusal at 3..7 releases the claims this call made, in
 * reverse order, and still stores nothing. A refusal is a NAMED code; the
 * gate asserts the name, not a printout.
 *
 * ─── Why the extent claim asks first ──────────────────────────────────────
 * Releasing is only safe for an extent this call attached. If the environment
 * already owns a store (a re-import, or an environment that attached at its
 * create), env_storage_attach() would succeed over it and a later rollback
 * would release somebody's data. So the store's existence is asked BEFORE the
 * attach: an environment that already has one is refused (AB_INSTALL_EXTENT,
 * b=2) and nothing is touched. A pre-existing store therefore survives every
 * refused install, which is its own clause.
 *
 * ─── What this step does NOT do ───────────────────────────────────────────
 * It writes no payload blob and no payload directory entry: the app's bytes
 * are A3's capture, and the slot is held for them. It does not create the
 * environment — the caller has, and passes the facts. It does not write the
 * extent's contents. And the store's release on a rollback assumes the
 * caller attached the store for a NEW environment; a rollback over a store
 * that already had data would give back somebody else's extent, which is why
 * this is a new-environment path and says so.
 */

#include <stdint.h>

#include "app_bundle_admit.h"   /* struct AppBundleRefusal */
#include "env_ckpt.h"

/* The bundle's record bytes, and the environment this node created for it. */
struct AppBundleInstallRequest {
    const uint8_t* record;       /* the bundle's EnvCkptRecord bytes */
    uint32_t       record_len;

    /* The create's facts. */
    uint32_t partition_id;
    uint32_t index;
    uint32_t env_id;
    uint32_t console_id;
    uint64_t local_sequence;     /* this boot's checkpoint sequence */

    /* The placement the create landed, in the record's region order. */
    uint64_t landed_base[ENV_CKPT_MAX_REGIONS];
    uint32_t landed_frames[ENV_CKPT_MAX_REGIONS];

    /* The store region the create allocated (env_storage_attach's arguments).
     * Both 0 when the app has no storage: then no extent is claimed. */
    uint64_t region_base;
    uint64_t region_bytes;

    /* The channels minted for the created environment, in the record's order. */
    uint32_t chans[ENV_CKPT_MAX_CHANS];
};

/* What a successful install leaves the caller holding. */
struct AppBundleInstallResult {
    uint32_t slot;        /* the payload slot now claimed for this import */
    uint64_t sequence;    /* the sequence the stored record carries */
    uint64_t state_lba;   /* the extent the stored record names */
    uint32_t env_id;
};

/* The answers. Names below are the contract, as in app_bundle_admit.h. */
#define AB_INSTALL_OK      0u   /* "EP_REFUSE_NONE"                    */
#define AB_INSTALL_ARGS    1u   /* "AB_INSTALL_ARGS"                   */
#define AB_INSTALL_ADMIT   2u   /* a=gate code, b=its a                 */
#define AB_INSTALL_RECORD  3u   /* a=0 bad length, 1 validator code in b */
#define AB_INSTALL_SLOT    4u   /* a=used count, b=ENV_PAYLOAD_MAX      */
#define AB_INSTALL_EXTENT  5u   /* a=ENV_STORAGE_* status, b=0 attach,
                                 * b=1 the extent could not be named,
                                 * b=2 the environment ALREADY owns a
                                 * store — refused before the attach, so
                                 * no rollback can release it       */
#define AB_INSTALL_STORE   6u   /* a=env_ckpt_record's ENV_CKPT_REFUSE_* */
#define AB_INSTALL_BUNDLE  7u   /* the entry point's own code: a=0 no
                                 * bundle bound, 1 the A1a reader's code,
                                 * 2 the bundle carries no record (it is
                                 * a plain/cold bundle, not a warm one)  */

/* AB_INSTALL_OK, or a code above. `out` may be NULL. On any refusal nothing
 * is left claimed and nothing is stored. */
uint32_t app_bundle_install(const struct AppBundleInstallRequest* req,
                            struct AppBundleInstallResult* out);

/* The last answer and its name. */
struct AppBundleRefusal app_bundle_install_refusal(void);
const char* app_bundle_install_refusal_name(uint32_t code);

#endif /* SLS_APP_BUNDLE_INSTALL_H */
