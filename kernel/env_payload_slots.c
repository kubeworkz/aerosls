/*
 * env_payload_slots.c — boot-local payload slot claims (see the header).
 *
 * Freestanding and a table of one byte per slot: no libc, no I/O, no device.
 * The claim is a fact about this boot, so it lives in BSS and is gone at the
 * next reset — which is the right lifetime for "a blob is about to be written
 * to this slot".
 */

#include "env_payload_slots.h"

static uint8_t ep_slot_claimed[ENV_PAYLOAD_MAX];

uint32_t env_payload_slot_claim_free(const uint32_t* used, uint32_t n_used) {
    for (uint32_t s = 0; s < ENV_PAYLOAD_MAX; s++) {
        int taken = ep_slot_claimed[s] != 0u;
        for (uint32_t i = 0; i < n_used && !taken; i++)
            if (used != (const uint32_t*)0 && used[i] == s) taken = 1;
        if (taken) continue;
        ep_slot_claimed[s] = 1u;
        return s;
    }
    return ENV_PAYLOAD_MAX;
}

int env_payload_slot_claim(uint32_t slot) {
    if (slot >= ENV_PAYLOAD_MAX) return 0;
    if (ep_slot_claimed[slot]) return 0;
    ep_slot_claimed[slot] = 1u;
    return 1;
}

void env_payload_slot_release(uint32_t slot) {
    if (slot >= ENV_PAYLOAD_MAX) return;
    ep_slot_claimed[slot] = 0u;
}

int env_payload_slot_claimed(uint32_t slot) {
    if (slot >= ENV_PAYLOAD_MAX) return 0;
    return ep_slot_claimed[slot] != 0u;
}

void env_payload_slots_reset(void) {
    for (uint32_t s = 0; s < ENV_PAYLOAD_MAX; s++) ep_slot_claimed[s] = 0u;
}
