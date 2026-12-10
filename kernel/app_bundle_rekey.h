#ifndef SLS_APP_BUNDLE_REKEY_H
#define SLS_APP_BUNDLE_REKEY_H

/*
 * app_bundle_rekey.h — increment A2's second step
 * (docs/AeroSLS-App-Bundle-Plan-v0.1.md §4): the POSITIVE half of the
 * import, the re-key itself.
 *
 * ─── The four facts that must change, and why ─────────────────────────────
 * A bundle's record carries facts that only mean something on the node that
 * captured it. §4's table names them, and the import gives each a new one:
 *
 *   payload slot   where the blob will live in THIS node's payload band.
 *                  A slot number from the exporting node names a slot that
 *                  already holds somebody's bytes here.
 *   extent         the environment's durable storage on THIS node's NVMe.
 *                  The captured LBA range is the exporter's band; writing
 *                  there would overwrite this node's own data.
 *   channels       messenger endpoints are handles, minted per boot. A
 *                  captured handle names nothing here — or worse, names
 *                  another tenant's endpoint.
 *   sequence       a checkpoint sequence is this node's batch number. A
 *                  record carrying another node's number would never match a
 *                  capture or a restore of this boot.
 *
 * This module STAMPS the re-keyed record. It does not allocate: the slot and
 * the extent come from the caller, which owns the allocator that can prove
 * they are free, and the channels come from the caller that minted them.
 * Callers that skip that and pass a number equal to the captured one are
 * REFUSED — that is what separates a re-key from a copy.
 *
 * ─── It cannot be reached without the gate ────────────────────────────────
 * app_bundle_rekey() calls app_bundle_admit() itself, on the same input, and
 * returns the gate's answer in its own refusal when the gate says no. So a
 * caller has no way to re-key a record the gate refused, and the ordering
 * (validity, placement, sequence, mark) lives in exactly one place.
 *
 * ─── The bundle mark is stamped here too ──────────────────────────────────
 * The gate already required ENV_CKPT_FLAG_FROM_BUNDLE on its input, so this
 * OR changes nothing today. It is here so that this function's OUTPUT never
 * depends on a caller having consulted the gate first: a re-keyed record is
 * always marked, and the crash-replay path refuses it from the other side.
 *
 * ─── What this step does NOT do, said plainly ─────────────────────────────
 * It writes no byte to NVMe, claims no slot in the payload directory, mints
 * no channel and stores no record. It also does not re-mint the console
 * binding: console_id is assigned by the create that follows the import, the
 * same way every created environment gets one, and re-stamping it here would
 * be a second place that decides a per-boot fact.
 *
 * The caller's next moves (the next increments) use the answers this returns:
 * claim `slot` in the payload directory, write the re-keyed record through
 * env_ckpt_record(), and let the create bind the console.
 *
 * ─── Codes ────────────────────────────────────────────────────────────────
 * This gate's numbers are local, as app_bundle_admit.h's are: the NAME that
 * app_bundle_rekey_refusal_name() returns is the contract, because the
 * record, payload and admission families already overlap numerically.
 */

#include <stdint.h>

#include "app_bundle_admit.h"
#include "env_ckpt.h"
#include "env_payload.h"

/* The re-key's answers. */
#define AB_REKEY_OK        0   /* name "EP_REFUSE_NONE"            */
#define AB_REKEY_GATE      1   /* a=the admission code, b=its a    */
#define AB_REKEY_OUT       2   /* a=0 bad argument, 1 output failed
                                * env_ckpt_valid, b=its code       */
#define AB_REKEY_SLOT      3   /* a=slot, b=ENV_PAYLOAD_MAX        */
#define AB_REKEY_EXTENT    4   /* a=low 32 bits of the new lba,
                                * b=rule: 1 lba 0, 2 sectors 0,
                                * 3 bytes 0, 4 bytes over capacity,
                                * 5 overlaps the captured extent   */
#define AB_REKEY_CHANS     5   /* a=chan index, b=rule: 1 zero,
                                * 2 duplicate, 3 reuses a captured
                                * handle                          */

/* The facts the importing node decides. `chans` is read only up to the
 * record's n_chans; the tail is ignored and stamped zero. */
struct AppBundleFresh {
    uint32_t slot;            /* 0 .. ENV_PAYLOAD_MAX-1 */
    uint64_t state_lba;       /* the fresh extent on this node */
    uint64_t state_sectors;
    uint32_t state_bytes;
    uint32_t chans[ENV_CKPT_MAX_CHANS];
};

/* What a successful re-key produces: the record to store, and the payload
 * slot the caller must now claim for it. */
struct AppBundleRekeyed {
    struct EnvCkptRecord record;
    uint32_t slot;
};

/* AB_REKEY_OK, or one of the codes above. `out` is written ONLY on success, so
 * a refused import leaves the caller's record exactly as it was. */
int app_bundle_rekey(const struct AppBundleAdmission* in,
                     const struct AppBundleFresh* fresh,
                     struct AppBundleRekeyed* out);

/* The last answer, and the name of any answer. The name is what a serial line
 * and a gate compare against. */
struct AppBundleRefusal app_bundle_rekey_refusal(void);
const char* app_bundle_rekey_refusal_name(int code);

#endif /* SLS_APP_BUNDLE_REKEY_H */
