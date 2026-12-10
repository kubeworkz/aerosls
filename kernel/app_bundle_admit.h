#ifndef SLS_APP_BUNDLE_ADMIT_H
#define SLS_APP_BUNDLE_ADMIT_H

/*
 * app_bundle_admit.h — increment A2's first step
 * (docs/AeroSLS-App-Bundle-Plan-v0.1.md §4, §5): the ADMISSION gate for a
 * warm bundle's import.
 *
 * ─── What this step is, and what it deliberately is not ───────────────────
 * A2 is "import re-keying": a bundle's record and payload carry four facts
 * that only mean something on the node that captured them, and the import has
 * to give them new ones — a fresh payload slot, a fresh extent, freshly
 * minted channels and a renumbered sequence (§4's table). The POSITIVE half of
 * that is not in this file and is not landed. This file is the refusal half,
 * and it lands first for the reason every refusal in this subsystem lands
 * first: the negative gates are what prove the positive path cannot skip a
 * re-key, and they are testable before any path exists to skip it.
 *
 * Three facts are checked, in this order, and each refuses BY NAME:
 *
 *   1. PLACEMENT. Every captured region base and frame count must equal what
 *      the importing partition would give that region kind. The payload's own
 *      placement rule (§4.1, kernel/env_payload.h) is the authority: region
 *      pages are poured at their captured vaddr only when the replay puts the
 *      region at the same base, so a mismatch is refused rather than rebased.
 *      The name is EP_REFUSE_PLACEMENT with the payload's own operands
 *      (a=region kind, b=0 base / b=1 frames).
 *
 *   2. SEQUENCE. A bundle whose sequence number equals this boot's checkpoint
 *      sequence is refused as EP_REFUSE_SEQ: re-keying could not then make it
 *      distinguishable from this node's own crash state, and the record layer
 *      already refuses a payload whose sequence disagrees with its record. The
 *      import renumbers; a record that starts out claiming this boot's batch
 *      is refused rather than renumbered, because the number it carried is
 *      provenance a test can assert on.
 *
 *   3. CRASH-PATH ADOPTION. The record must carry
 *      ENV_CKPT_FLAG_FROM_BUNDLE. Without it, storing the record would hand
 *      the crash-replay path a record it adopts — the plan's invariant that an
 *      imported bundle is never adoptable by crash recovery. The name is
 *      ENV_CKPT_REFUSE_BUNDLE, and the same flag makes
 *      env_ckpt_restore_admissible() refuse it from the other side, so neither
 *      end is load-bearing alone.
 *
 * ─── Why this gate has its own code numbers ───────────────────────────────
 * The record layer's ENV_CKPT_REFUSE_* and the payload's EP_REFUSE_* are two
 * families that OVERLAP numerically (EP_REFUSE_PLACEMENT is 5, and so is
 * ENV_CKPT_REFUSE_BAD_MAGIC; EP_REFUSE_SEQ is 4, and so is
 * ENV_CKPT_REFUSE_EMPTY). One integer therefore cannot carry an answer from
 * both, and a gate that silently picked one family would report a placement
 * mismatch to a caller as a bad magic. So the codes below are THIS gate's own,
 * and the contract is the NAME that app_bundle_admit_refusal_name() returns:
 * the strings are the ones the plan and the two families already use, and a
 * serial line or a gate compares against the string, never against the number.
 *
 * ─── "No byte on any refusal", as a structure and not a promise ───────────
 * app_bundle_admit() is a PREDICATE: it takes const inputs, reads the record
 * layer's own validator, and writes nothing but its last-refusal fact. It does
 * not store a record, allocate a frame, attach a store, write a directory
 * entry or touch a device — there is no such call in its body, and
 * tests/app_bundle_admit_check.sh reads the source to hold that. The host test
 * asserts the observable half: after every refusal the live table is empty and
 * no region is marked dirty.
 *
 * ─── What it does NOT decide ──────────────────────────────────────────────
 * The caller's authority (A5's brokered verb), the bundle's digest (A1a's
 * reader, already done before this gate is reached) and the class (a cold
 * bundle has no record and launches through A1's path — it is not this gate's
 * input at all). A warm bundle only.
 */

#include <stdint.h>

#include "env_ckpt.h"

/* The gate's answers. See "why this gate has its own code numbers" above: the
 * NAME is the contract, the number is local to this gate. */
#define AB_ADMIT_OK          0   /* name "EP_REFUSE_NONE"                */
#define AB_ADMIT_PLACEMENT   1   /* name "EP_REFUSE_PLACEMENT"           */
#define AB_ADMIT_SEQUENCE    2   /* name "EP_REFUSE_SEQ"                 */
#define AB_ADMIT_BUNDLE      3   /* name "ENV_CKPT_REFUSE_BUNDLE"        */
#define AB_ADMIT_BAD_RECORD  4   /* name "ENV_CKPT_REFUSE_BAD_RECORD";
                                  * a = the record layer's own code     */

/* The admission input: the bundle's record EXACTLY as read from the bundle,
 * and the placement this partition would give it, in the record's own region
 * order (POSIX heap, ramdisk heap, ramdisk storage). `local_sequence` is this
 * boot's checkpoint sequence — the crash band's, not the bundle's. */
struct AppBundleAdmission {
    const struct EnvCkptRecord* record;
    uint64_t landed_base[ENV_CKPT_MAX_REGIONS];
    uint32_t landed_frames[ENV_CKPT_MAX_REGIONS];
    uint64_t local_sequence;
};

/* Refusal: the same code-plus-two-operands shape env_ckpt.h and
 * env_payload.h use, for the same reason — a guard asserts on the answer, so
 * wording drift cannot make a failed check pass. */
struct AppBundleRefusal {
    uint32_t code;
    uint32_t a;
    uint32_t b;
};

/* AB_ADMIT_OK when the import may proceed, or one of the codes above.
 * `out` may be NULL; the result is also kept for app_bundle_admit_refusal().
 * Nothing is written on any path, admission included: the storing half is
 * A2's next step, not this one. */
int app_bundle_admit(const struct AppBundleAdmission* in,
                     struct AppBundleRefusal* out);

/* The last answer this gate gave, and its name. The name is the string a
 * serial line and a gate compare against ("EP_REFUSE_PLACEMENT",
 * "EP_REFUSE_SEQ", "ENV_CKPT_REFUSE_BUNDLE"), never a number. */
struct AppBundleRefusal app_bundle_admit_refusal(void);
const char* app_bundle_admit_refusal_name(int code);

#endif /* SLS_APP_BUNDLE_ADMIT_H */
