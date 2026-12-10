#ifndef ENV_PAYLOAD_SLOTS_H
#define ENV_PAYLOAD_SLOTS_H

#include <stdint.h>

#include "env_payload.h"

/*
 * env_payload_slots.h — boot-local payload slot reservations (A2's import).
 *
 * ─── Why a reservation, and not the directory ─────────────────────────────
 * A capture takes a slot by writing the payload blob and then a directory
 * entry that names it; until the entry exists, the slot looks free. An import
 * is the opposite order: it must pick and keep a slot BEFORE the blob exists
 * (the app's bytes arrive from A3's capture later), and if a capture ran in
 * between, the two would take the same slot and one blob would overwrite the
 * other — silently, because the later directory entry would simply disagree
 * with the earlier blob.
 *
 * So a slot an import holds is claimed HERE, in a boot-local table that
 * env_payload_capture_all() consults when it picks a free slot. The table is
 * not persisted: it is this boot's fact about a blob that is not on the medium
 * yet, exactly as the restore's pending set is.
 *
 * A claim is released on every failure path of the import (the module that
 * claims also releases), and by env_payload_slots_reset() at boot. Nothing
 * else may release a claim: a claim held by a live import must not be freed by
 * a capture that happens to pass by.
 */

/* Lowest slot that is neither in `used[0..n_used)` (the directory's VALID
 * slots) nor claimed, and CLAIM it. Returns the slot, or ENV_PAYLOAD_MAX when
 * every slot is taken. `used` may be NULL with n_used 0. */
uint32_t env_payload_slot_claim_free(const uint32_t* used, uint32_t n_used);

/* Claim one named slot. 1 when it was free and is now claimed, 0 when it was
 * out of range or already claimed. */
int env_payload_slot_claim(uint32_t slot);

/* Give a claim back. Safe for an out-of-range or unclaimed slot. */
void env_payload_slot_release(uint32_t slot);

/* 1 when this boot holds a claim on `slot`. */
int env_payload_slot_claimed(uint32_t slot);

/* Drop every claim (boot, and host tests between phases). */
void env_payload_slots_reset(void);

#endif /* ENV_PAYLOAD_SLOTS_H */
