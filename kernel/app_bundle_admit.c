/*
 * app_bundle_admit.c — A2's admission gate (see kernel/app_bundle_admit.h).
 *
 * Freestanding and pure, per this codebase's convention for a decision
 * module: no libc, no allocation, no device call, no table write. The only
 * state is the last-refusal fact, kept so a serial line and a host test can
 * read the same answer the caller got.
 *
 * Order is load-bearing and a test holds it: the record's own validity, then
 * placement, then sequence, then the bundle mark. A record with all three of
 * A2's faults must name the first — the placement — because that is the fact
 * an operator can act on, and a gate that reported the last fault it happened
 * to notice would send them to the wrong place.
 */

#include "app_bundle_admit.h"

static struct AppBundleRefusal ab_admit_last;

static int ab_refuse(int code, uint32_t a, uint32_t b,
                     struct AppBundleRefusal* out) {
    ab_admit_last.code = (uint32_t)code;
    ab_admit_last.a    = a;
    ab_admit_last.b    = b;
    if (out != (struct AppBundleRefusal*)0) *out = ab_admit_last;
    return code;
}

int app_bundle_admit(const struct AppBundleAdmission* in,
                     struct AppBundleRefusal* out) {
    if (in == (const struct AppBundleAdmission*)0 ||
        in->record == (const struct EnvCkptRecord*)0)
        return ab_refuse(AB_ADMIT_BAD_RECORD, ENV_CKPT_REFUSE_BAD_IDENTITY, 0, out);

    const struct EnvCkptRecord* rec = in->record;

    /* A record this build cannot read is refused before any of A2's three
     * facts is asked about: a layout this kernel does not know is not a
     * placement problem, and naming it as one would be a wrong reason. The
     * validator is the record layer's own, so the two cannot drift; its code
     * travels in `a` so an operator sees WHICH part of the record is wrong. */
    int rc = env_ckpt_valid(rec);
    if (rc != ENV_CKPT_REFUSE_NONE)
        return ab_refuse(AB_ADMIT_BAD_RECORD, (uint32_t)rc, 0, out);

    /* ── 1. Placement ─────────────────────────────────────────────────────
     * The captured regions must land where they were captured: identity-
     * mapped bases, and the same frame counts (the counts are the
     * environment's shape — a heap that would come back a different size is a
     * different environment). Kind-labelled rather than positional, because
     * the record already carries the kind and a swap is exactly the silent
     * corruption the payload's placement rule exists to stop. */
    for (uint32_t i = 0; i < rec->n_regions; i++) {
        if (rec->regions[i].base != in->landed_base[i])
            return ab_refuse(AB_ADMIT_PLACEMENT, rec->regions[i].kind, 0u, out);
        if (rec->regions[i].frames != in->landed_frames[i])
            return ab_refuse(AB_ADMIT_PLACEMENT, rec->regions[i].kind, 1u, out);
    }

    /* ── 2. Sequence ──────────────────────────────────────────────────────
     * A bundle that already claims this boot's checkpoint sequence would be
     * indistinguishable from local crash state once stored. The import
     * renumbers; it does not accept the collision. Operands are the low 32
     * bits of both numbers, because sequences are small and a 32-bit line is
     * what the serial transcript can carry. */
    if (rec->sequence == in->local_sequence)
        return ab_refuse(AB_ADMIT_SEQUENCE, (uint32_t)rec->sequence,
                         (uint32_t)in->local_sequence, out);

    /* ── 3. Crash-path adoption ───────────────────────────────────────────
     * The mark that makes env_ckpt_restore_admissible() refuse this record.
     * The import sets it while re-keying (the next step); a record reaching
     * this gate without it is refused here rather than stored and left
     * adoptable, which is the plan's invariant taken from the import side. */
    if (!(rec->flags & ENV_CKPT_FLAG_FROM_BUNDLE))
        return ab_refuse(AB_ADMIT_BUNDLE, (uint32_t)rec->index, rec->flags, out);

    /* Admissible. Nothing has been written, and nothing is in this step:
     * the slot, extent, channel and sequence re-keys are A2's next increment. */
    return ab_refuse(AB_ADMIT_OK, 0, 0, out);
}

struct AppBundleRefusal app_bundle_admit_refusal(void) { return ab_admit_last; }

const char* app_bundle_admit_refusal_name(int code) {
    switch (code) {
    case AB_ADMIT_OK:         return "EP_REFUSE_NONE";
    case AB_ADMIT_PLACEMENT:  return "EP_REFUSE_PLACEMENT";
    case AB_ADMIT_SEQUENCE:   return "EP_REFUSE_SEQ";
    case AB_ADMIT_BUNDLE:     return "ENV_CKPT_REFUSE_BUNDLE";
    case AB_ADMIT_BAD_RECORD: return "ENV_CKPT_REFUSE_BAD_RECORD";
    default:                  return "ENV_CKPT_REFUSE_<unknown>";
    }
}
