/*
 * app_bundle_rekey.c — A2's re-key (see kernel/app_bundle_rekey.h).
 *
 * Freestanding, and a function over its inputs: no libc, no allocation, no
 * device call, no table write. The only state is the last-refusal fact.
 *
 * Order is: the gate's answer, then the slot, then the extent, then the
 * channels, then the build, then the record layer's own validator on what was
 * built. The validator runs LAST on purpose — it is the answer to "is this the
 * record a store would accept", and asking it earlier would let a stamp this
 * module wrote go unchecked.
 */

#include "app_bundle_rekey.h"

static struct AppBundleRefusal ab_rekey_last;

static int rk_refuse(int code, uint32_t a, uint32_t b,
                     struct AppBundleRefusal* out) {
    ab_rekey_last.code = (uint32_t)code;
    ab_rekey_last.a    = a;
    ab_rekey_last.b    = b;
    if (out != (struct AppBundleRefusal*)0) *out = ab_rekey_last;
    return code;
}

static int rk_overlaps(uint64_t lba, uint64_t sectors,
                       uint64_t other_lba, uint64_t other_sectors) {
    if (other_sectors == 0ull) return 0;
    if (sectors == 0ull)      return 0;
    return lba < other_lba + other_sectors && other_lba < lba + sectors;
}

int app_bundle_rekey(const struct AppBundleAdmission* in,
                     const struct AppBundleFresh* fresh,
                     struct AppBundleRekeyed* out) {
    if (in == (const struct AppBundleAdmission*)0 ||
        in->record == (const struct EnvCkptRecord*)0 ||
        fresh == (const struct AppBundleFresh*)0 ||
        out == (struct AppBundleRekeyed*)0)
        return rk_refuse(AB_REKEY_OUT, 0u, 0u, (struct AppBundleRefusal*)0);

    /* ── 0. The gate, called here so no caller can skip it ─────────────── */
    int rc = app_bundle_admit(in, (struct AppBundleRefusal*)0);
    if (rc != AB_ADMIT_OK) {
        struct AppBundleRefusal gate = app_bundle_admit_refusal();
        return rk_refuse(AB_REKEY_GATE, (uint32_t)rc, gate.a,
                         (struct AppBundleRefusal*)0);
    }

    const struct EnvCkptRecord* rec = in->record;

    /* ── 1. The payload slot ───────────────────────────────────────────────
     * Range only: this module does not own the directory, so it cannot know
     * which slots are taken. What it CAN say is that a number outside the
     * band is not a slot at all. */
    if (fresh->slot >= ENV_PAYLOAD_MAX)
        return rk_refuse(AB_REKEY_SLOT, fresh->slot, ENV_PAYLOAD_MAX,
                         (struct AppBundleRefusal*)0);

    /* ── 2. The extent ─────────────────────────────────────────────────────
     * A fresh extent must be a real one, must fit its own sector count, and
     * must not overlap the captured range. The last rule is the nasty one: on
     * the importing node the captured LBA is a number that means nothing, but
     * an overlap means the caller computed the new extent from the old one —
     * and the first record written there would overwrite the extent the
     * bundle's own storage was read from. */
    if (fresh->state_lba == 0ull)
        return rk_refuse(AB_REKEY_EXTENT, (uint32_t)fresh->state_lba, 1u,
                         (struct AppBundleRefusal*)0);
    if (fresh->state_sectors == 0ull)
        return rk_refuse(AB_REKEY_EXTENT, (uint32_t)fresh->state_lba, 2u,
                         (struct AppBundleRefusal*)0);
    if (fresh->state_bytes == 0u)
        return rk_refuse(AB_REKEY_EXTENT, (uint32_t)fresh->state_lba, 3u,
                         (struct AppBundleRefusal*)0);
    if ((uint64_t)fresh->state_bytes > fresh->state_sectors * 512ull)
        return rk_refuse(AB_REKEY_EXTENT, (uint32_t)fresh->state_lba, 4u,
                         (struct AppBundleRefusal*)0);
    if (rk_overlaps(fresh->state_lba, fresh->state_sectors,
                    rec->state_lba, rec->state_sectors))
        return rk_refuse(AB_REKEY_EXTENT, (uint32_t)fresh->state_lba, 5u,
                         (struct AppBundleRefusal*)0);

    /* ── 3. The channels ───────────────────────────────────────────────────
     * A channel is a handle this boot minted. Zero names nothing, a duplicate
     * names one endpoint twice, and a captured handle names an endpoint that
     * this boot's table does not have. */
    for (uint32_t i = 0; i < rec->n_chans && i < ENV_CKPT_MAX_CHANS; i++) {
        if (fresh->chans[i] == 0u)
            return rk_refuse(AB_REKEY_CHANS, i, 1u,
                             (struct AppBundleRefusal*)0);
        for (uint32_t j = 0; j < i; j++)
            if (fresh->chans[j] == fresh->chans[i])
                return rk_refuse(AB_REKEY_CHANS, i, 2u,
                                 (struct AppBundleRefusal*)0);
        for (uint32_t j = 0; j < rec->n_chans && j < ENV_CKPT_MAX_CHANS; j++)
            if (fresh->chans[i] == rec->chans[j])
                return rk_refuse(AB_REKEY_CHANS, i, 3u,
                                 (struct AppBundleRefusal*)0);
    }

    /* ── 4. The build ──────────────────────────────────────────────────────
     * Nothing above wrote to the caller's record; this local copy is the only
     * thing stamped until the record layer accepts it. */
    struct EnvCkptRecord fresh_rec = *rec;
    fresh_rec.flags |= ENV_CKPT_FLAG_FROM_BUNDLE;
    fresh_rec.sequence = in->local_sequence;
    for (uint32_t i = 0; i < ENV_CKPT_MAX_CHANS; i++)
        fresh_rec.chans[i] = (i < rec->n_chans) ? fresh->chans[i] : 0u;
    fresh_rec.state_lba     = fresh->state_lba;
    fresh_rec.state_sectors = fresh->state_sectors;
    fresh_rec.state_bytes   = fresh->state_bytes;

    /* ── 5. The record layer's own answer ──────────────────────────────────
     * A stamp this module got wrong (a count past its array, a flag bit this
     * build does not know) is refused HERE, before a byte reaches the table,
     * and the validator's code travels so an operator reads which part. */
    rc = env_ckpt_valid(&fresh_rec);
    if (rc != ENV_CKPT_REFUSE_NONE)
        return rk_refuse(AB_REKEY_OUT, 1u, (uint32_t)rc,
                         (struct AppBundleRefusal*)0);

    out->record = fresh_rec;
    out->slot   = fresh->slot;
    return rk_refuse(AB_REKEY_OK, 0u, 0u, (struct AppBundleRefusal*)0);
}

struct AppBundleRefusal app_bundle_rekey_refusal(void) { return ab_rekey_last; }

const char* app_bundle_rekey_refusal_name(int code) {
    switch (code) {
    case AB_REKEY_OK:     return "EP_REFUSE_NONE";
    case AB_REKEY_GATE:   return "AB_REKEY_GATE";
    case AB_REKEY_OUT:    return "AB_REKEY_OUT";
    case AB_REKEY_SLOT:   return "AB_REKEY_SLOT";
    case AB_REKEY_EXTENT: return "AB_REKEY_EXTENT";
    case AB_REKEY_CHANS:  return "AB_REKEY_CHANS";
    default:              return "AB_REKEY_<unknown>";
    }
}
