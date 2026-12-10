/*
 * app_bundle_install.c — A2's import path (see the header).
 *
 * The order is the install order, and each claim has a matching release on
 * every later refusal. The store is LAST: a record in the table is the only
 * fact this path cannot take back cheaply, and a bundle the gate refuses never
 * reaches it.
 *
 * This module is the seam where A2's three units meet — the gate, the re-key
 * and the slot claims — so it is the one place that can say, in one call,
 * "nothing was stored". Everything it decides is a NAMED code.
 */

#include "app_bundle_install.h"

#include "app_bundle_admit.h"
#include "app_bundle_rekey.h"
#include "env_payload.h"
#include "env_payload_slots.h"
#include "env_storage.h"
#include "kernel_io.h"

#include <stddef.h>

static struct AppBundleRefusal ab_install_last;

static uint32_t ai_refuse(uint32_t code, uint32_t a, uint32_t b) {
    ab_install_last.code = code;
    ab_install_last.a    = a;
    ab_install_last.b    = b;
    return code;
}

static void ai_copy(uint8_t* dst, const uint8_t* src, uint32_t len) {
    for (uint32_t i = 0; i < len; i++) dst[i] = src[i];
}

uint32_t app_bundle_install(const struct AppBundleInstallRequest* req,
                            struct AppBundleInstallResult* out) {
    if (req == (const struct AppBundleInstallRequest*)0 ||
        req->record == (const uint8_t*)0 ||
        req->record_len != (uint32_t)sizeof(struct EnvCkptRecord))
        return ai_refuse(AB_INSTALL_ARGS, 0u, 0u);

    struct EnvCkptRecord rec;
    ai_copy((uint8_t*)&rec, req->record, (uint32_t)sizeof rec);

    struct AppBundleAdmission in;
    for (uint32_t i = 0; i < (uint32_t)sizeof in; i++) ((uint8_t*)&in)[i] = 0u;
    in.record = &rec;
    for (uint32_t i = 0; i < ENV_CKPT_MAX_REGIONS; i++) {
        in.landed_base[i]   = req->landed_base[i];
        in.landed_frames[i] = req->landed_frames[i];
    }
    in.local_sequence = req->local_sequence;

    /* ── 1. Admit ──────────────────────────────────────────────────────────
     * Nothing has been claimed yet, so this refusal costs nothing — the whole
     * reason the gate runs before the first claim. */
    int rc = app_bundle_admit(&in, (struct AppBundleRefusal*)0);
    if (rc != AB_ADMIT_OK) {
        struct AppBundleRefusal why = app_bundle_admit_refusal();
        kernel_serial_printf("[BUNDLE] install refused: AB_INSTALL_ADMIT (%s a=%u b=%u)\n",
                             app_bundle_admit_refusal_name(rc),
                             (unsigned)why.a, (unsigned)why.b);
        return ai_refuse(AB_INSTALL_ADMIT, (uint32_t)rc, why.a);
    }

    /* ── 2. Claim the payload slot ─────────────────────────────────────────
     * The directory's VALID slots are the ones this boot already has blobs
     * for; a claimed slot is one an import is holding for a blob that does
     * not exist yet. Both are taken. */
    uint32_t used[ENV_PAYLOAD_MAX];
    for (uint32_t i = 0; i < ENV_PAYLOAD_MAX; i++) used[i] = 0u;
    int used_n = env_payload_used_slots(used, ENV_PAYLOAD_MAX);
    if (used_n < 0) used_n = 0;   /* no readable directory: nothing is named */
    uint32_t slot = env_payload_slot_claim_free(used, (uint32_t)used_n);
    if (slot >= ENV_PAYLOAD_MAX) {
        kernel_serial_printf(
            "[BUNDLE] install refused: AB_INSTALL_SLOT (%u of %u payload slots in use or claimed)\n",
            (unsigned)used_n, (unsigned)ENV_PAYLOAD_MAX);
        return ai_refuse(AB_INSTALL_SLOT, (uint32_t)used_n, ENV_PAYLOAD_MAX);
    }

    /* ── 3. Claim the extent ───────────────────────────────────────────────
     * A store exists only if the partition can pay for it; a quota refusal
     * here gives the slot back and stores nothing. An app with no storage
     * (both fields 0) skips the claim and keeps the captured extent zeroed,
     * which the record already said. */
    int extent_attached = 0;
    struct AppBundleFresh fresh;
    for (uint32_t i = 0; i < (uint32_t)sizeof fresh; i++) ((uint8_t*)&fresh)[i] = 0u;
    fresh.slot = slot;
    for (uint32_t i = 0; i < ENV_CKPT_MAX_CHANS; i++) fresh.chans[i] = req->chans[i];

    if (req->region_base != 0ull || req->region_bytes != 0ull) {
        /* A store this environment ALREADY owns is not this import's to take.
         * env_storage_attach() would re-attach over it, and the rollback below
         * would then hand back an extent the environment has data in — the
         * release cannot tell "an extent this call made" from "an extent that
         * was already there". So the existence is asked FIRST, before the
         * attach and before any release can be reached. */
        uint64_t had_lba = 0ull, had_sectors = 0ull;
        uint32_t had_bytes = 0u;
        if (env_storage_extent_of(req->partition_id, req->index,
                                  &had_lba, &had_sectors, &had_bytes) == 0) {
            env_payload_slot_release(slot);
            kernel_serial_printf(
                "[BUNDLE] install refused: AB_INSTALL_EXTENT (partition=%u index=%u already owns an extent of %u bytes; this import will not take it)\n",
                (unsigned)req->partition_id, (unsigned)req->index,
                (unsigned)had_bytes);
            return ai_refuse(AB_INSTALL_EXTENT, had_bytes, 2u);
        }

        uint64_t st = env_storage_attach(req->partition_id, req->index,
                                         req->region_base, req->region_bytes);
        if (st != ENV_STORAGE_OK) {
            env_payload_slot_release(slot);
            kernel_serial_printf(
                "[BUNDLE] install refused: AB_INSTALL_EXTENT (attach returned ENV_STORAGE status %u)\n",
                (unsigned)st);
            return ai_refuse(AB_INSTALL_EXTENT, (uint32_t)st, 0u);
        }
        extent_attached = 1;

        uint64_t lba = 0ull, sectors = 0ull;
        uint32_t bytes = 0u;
        /* env_storage.h: 0 when the region is attached and durable, 1 when
         * there is nothing to name. A store with no extent to name cannot be
         * written into a record, so it is a refusal and the claims go back. */
        if (env_storage_extent_of(req->partition_id, req->index,
                                  &lba, &sectors, &bytes) != 0) {
            env_storage_release(req->region_base);
            env_payload_slot_release(slot);
            kernel_serial_printf(
                "[BUNDLE] install refused: AB_INSTALL_EXTENT (the attached store names no extent)\n");
            return ai_refuse(AB_INSTALL_EXTENT, 0u, 1u);
        }
        fresh.state_lba     = lba;
        fresh.state_sectors = sectors;
        fresh.state_bytes   = bytes;
    }

    /* ── 4. Re-key ─────────────────────────────────────────────────────────
     * The re-key asks the gate again (it is the same input), so this call is
     * the second place the gate runs — deliberately: a caller cannot reach a
     * re-key that skipped it. */
    struct AppBundleRekeyed keyed;
    rc = app_bundle_rekey(&in, &fresh, &keyed);
    if (rc != AB_REKEY_OK) {
        struct AppBundleRefusal why = app_bundle_rekey_refusal();
        if (extent_attached) env_storage_release(req->region_base);
        env_payload_slot_release(slot);
        kernel_serial_printf("[BUNDLE] install refused: AB_INSTALL_ADMIT (%s a=%u b=%u)\n",
                             app_bundle_rekey_refusal_name(rc),
                             (unsigned)why.a, (unsigned)why.b);
        return ai_refuse(AB_INSTALL_ADMIT, (uint32_t)rc, why.a);
    }

    /* ── 5. Name the created environment ───────────────────────────────────
     * The record described the exporting node's environment. The one this
     * node created has its own partition, index, handle and console binding,
     * and those are the facts the record must carry from here on. */
    keyed.record.partition_id = req->partition_id;
    keyed.record.index        = req->index;
    keyed.record.env_id       = req->env_id;
    keyed.record.console_id   = req->console_id;

    int v = env_ckpt_valid(&keyed.record);
    if (v != ENV_CKPT_REFUSE_NONE) {
        if (extent_attached) env_storage_release(req->region_base);
        env_payload_slot_release(slot);
        kernel_serial_printf(
            "[BUNDLE] install refused: AB_INSTALL_RECORD (the named record fails the record layer: %d)\n",
            v);
        return ai_refuse(AB_INSTALL_RECORD, 1u, (uint32_t)v);
    }

    /* ── 6. Store, last ────────────────────────────────────────────────────
     * The one step that cannot be undone quietly. A refusal here releases
     * everything this call claimed, so the table, the extent band and the
     * slot claims are all as they were. */
    rc = env_ckpt_record(&keyed.record);
    if (rc != ENV_CKPT_REFUSE_NONE) {
        if (extent_attached) env_storage_release(req->region_base);
        env_payload_slot_release(slot);
        kernel_serial_printf(
            "[BUNDLE] install refused: AB_INSTALL_STORE (env_ckpt_record returned %d)\n", rc);
        return ai_refuse(AB_INSTALL_STORE, (uint32_t)rc, 0u);
    }

    if (out != (struct AppBundleInstallResult*)0) {
        out->slot      = keyed.slot;
        out->sequence  = keyed.record.sequence;
        out->state_lba = keyed.record.state_lba;
        out->env_id    = keyed.record.env_id;
    }
    kernel_serial_printf(
        "[BUNDLE] installed partition=%u index=%u env=%u slot=%u seq=%u extent=%llu sectors=%llu\n",
        (unsigned)req->partition_id, (unsigned)req->index,
        (unsigned)req->env_id, (unsigned)slot,
        (unsigned)keyed.record.sequence,
        (unsigned long long)keyed.record.state_lba,
        (unsigned long long)keyed.record.state_sectors);
    return ai_refuse(AB_INSTALL_OK, 0u, 0u);
}

struct AppBundleRefusal app_bundle_install_refusal(void) { return ab_install_last; }

const char* app_bundle_install_refusal_name(uint32_t code) {
    switch (code) {
    case AB_INSTALL_OK:     return "EP_REFUSE_NONE";
    case AB_INSTALL_ARGS:   return "AB_INSTALL_ARGS";
    case AB_INSTALL_ADMIT:  return "AB_INSTALL_ADMIT";
    case AB_INSTALL_RECORD: return "AB_INSTALL_RECORD";
    case AB_INSTALL_SLOT:   return "AB_INSTALL_SLOT";
    case AB_INSTALL_EXTENT: return "AB_INSTALL_EXTENT";
    case AB_INSTALL_STORE:  return "AB_INSTALL_STORE";
    case AB_INSTALL_BUNDLE: return "AB_INSTALL_BUNDLE";
    default:                return "AB_INSTALL_<unknown>";
    }
}
