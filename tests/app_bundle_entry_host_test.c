/*
 * app_bundle_entry_host_test.c — A2's kernel entry point,
 * SYS_SLS_APP_WARM_INSTALL (331).
 *
 * ─── What this drives ─────────────────────────────────────────────────────
 * The REAL kernel/app_bundle_entry.c (the verb), kernel/app_bundle_install.c,
 * kernel/app_bundle_rekey.c, kernel/app_bundle_admit.c,
 * kernel/env_payload_slots.c, kernel/env_ckpt.c and kernel/app_bundle.c's
 * reader. The bundle is the warm one tools/app_bundle.py wrote, passed as the
 * one argument and bound through app_bundle_boot_bind() — the same binding the
 * boot path uses after it finds the entry in the initrd.
 *
 * Doubled, and named here: the caller's identity (process_find_current,
 * cap_current_pid), the partition table, this boot's sequence
 * (checkpoint_last_sequence), the NVMe store (a 3-call counter) and the payload
 * directory (empty). Everything the QUESTION is about — the record table, the
 * extent band, the slot claims — is real, or is modelled so the refusal's
 * silence can be counted.
 *
 * ─── The clauses ──────────────────────────────────────────────────────────
 *   1. no bundle bound -> AB_INSTALL_BUNDLE, and nothing is touched;
 *   2. a caller without sidecar_authority, a caller outside
 *      PARTITION_SYSTEM, a bad request and a dead/paused target are all
 *      AB_INSTALL_ARGS, and none of them reaches the install;
 *   3. a bundle the admission gate refuses (a sequence this boot already
 *      claims, or a placement the caller did not land) is refused by name at
 *      the ENTRY POINT, and leaves the record table empty, the extent band
 *      untouched (zero attach and release calls) and every payload slot free;
 *   4. an admissible bundle installs: one record, under the environment the
 *      caller named, with this boot's sequence and the claimed extent;
 *   5. the vacuity control: after every refusal the same call still succeeds.
 *
 * Build and run (the argument is the warm bundle the tool wrote):
 *   gcc -Wall -Wextra -std=c11 -I . -I kernel -I drivers \
 *       -o /tmp/app_bundle_entry_host_test tests/app_bundle_entry_host_test.c \
 *       kernel/app_bundle_entry.c kernel/app_bundle_install.c \
 *       kernel/app_bundle_rekey.c kernel/app_bundle_admit.c \
 *       kernel/app_bundle.c kernel/sha256.c \
 *       kernel/env_payload_slots.c kernel/env_ckpt.c
 *   /tmp/app_bundle_entry_host_test /tmp/warm/warm.bin
 */
#include "kernel/app_bundle_entry.h"
#include "kernel/app_bundle_install.h"
#include "kernel/app_bundle.h"
#include "kernel/env_ckpt.h"
#include "kernel/env_payload_slots.h"
#include "kernel/checkpoint_delta.h"
#include "kernel/process.h"
#include "tests/partition_host_stubs.h"
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>

/* ─── The caller, stubbed ────────────────────────────────────────────────── */
static struct ProcessDescriptor g_caller;
struct ProcessDescriptor* process_find_current(void) { return &g_caller; }
uint32_t cap_current_pid(void) { return 100u; }

/* ─── This boot's checkpoint sequence, stubbed ───────────────────────────── */
static uint64_t g_boot_sequence = 7ull;
uint64_t checkpoint_last_sequence(void) { return g_boot_sequence; }

/* ─── The serial writer: printed, so a red shows WHY ─────────────────────── */
void kernel_serial_printf(const char* fmt, ...) {
    va_list ap; va_start(ap, fmt); vprintf(fmt, ap); va_end(ap);
}

/* ─── The record layer's one kernel call ─────────────────────────────────── */
void ckpt_mark_dirty(uint32_t region) { (void)region; }

/* ─── The storage double: counts, and models existence ───────────────────── */
static int      g_attach_calls = 0;
static int      g_release_calls = 0;
static int      g_store_exists = 0;
static uint64_t g_extent_lba = 1114112ull;
static uint64_t g_extent_sectors = 2048ull;
static uint32_t g_extent_bytes = 1048576u;

uint64_t env_storage_attach(uint32_t partition_id, uint32_t index,
                            uint64_t region_base, uint64_t region_bytes) {
    (void)partition_id; (void)index; (void)region_base; (void)region_bytes;
    g_attach_calls++;
    g_store_exists = 1;
    return 0u;
}
int env_storage_extent_of(uint32_t partition_id, uint32_t index,
                          uint64_t* out_lba, uint64_t* out_sectors,
                          uint32_t* out_bytes) {
    (void)partition_id; (void)index;
    if (!g_store_exists) return 1;
    *out_lba = g_extent_lba;
    *out_sectors = g_extent_sectors;
    *out_bytes = g_extent_bytes;
    return 0;
}
uint64_t env_storage_release(uint64_t region_base) {
    (void)region_base;
    g_release_calls++;
    g_store_exists = 0;
    return 0u;
}

/* ─── The payload directory: empty, so slot 0 is free ────────────────────── */
int env_payload_used_slots(uint32_t* out, uint32_t cap) {
    (void)out; (void)cap;
    return 0;
}

static int checks_passed = 0;
static int checks_failed = 0;
#define CHECK(cond, msg) do { \
    if (!(cond)) { printf("FAIL: %s\n", msg); checks_failed++; } \
    else         { printf("ok:   %s\n", msg); checks_passed++; } \
} while (0)

#define TARGET_PART 3u
#define TARGET_INDEX 2u
#define TARGET_ENV 555u
#define TARGET_CONSOLE 9u

static struct EnvCkptRecord g_bundle_record;

static uint8_t* read_file(const char* path, uint32_t* out_len) {
    FILE* f = fopen(path, "rb");
    if (!f) return NULL;
    fseek(f, 0, SEEK_END);
    long n = ftell(f);
    fseek(f, 0, SEEK_SET);
    if (n <= 0) { fclose(f); return NULL; }
    uint8_t* buf = (uint8_t*)malloc((size_t)n);
    if (!buf) { fclose(f); return NULL; }
    size_t got = fread(buf, 1, (size_t)n, f);
    fclose(f);
    if (got != (size_t)n) { free(buf); return NULL; }
    *out_len = (uint32_t)n;
    return buf;
}

static void reset_world(void) {
    env_ckpt_reset();
    env_payload_slots_reset();
    g_attach_calls = g_release_calls = 0;
    g_store_exists = 0;
    g_boot_sequence = 7ull;
    g_caller.sidecar_authority = 1;
    g_caller.partition_id = PARTITION_SYSTEM;
    host_partition_stubs_reset();
    host_partition_define(TARGET_PART);
}

static struct SLSAppWarmInstallRequest request(void) {
    struct SLSAppWarmInstallRequest r;
    memset(&r, 0, sizeof r);
    r.partition_id = TARGET_PART;
    r.index = TARGET_INDEX;
    r.env_id = TARGET_ENV;
    r.console_id = TARGET_CONSOLE;
    r.n_regions = g_bundle_record.n_regions;
    for (uint32_t i = 0; i < g_bundle_record.n_regions; i++) {
        r.region_base[i]   = g_bundle_record.regions[i].base;
        r.region_frames[i] = g_bundle_record.regions[i].frames;
    }
    r.n_chans = g_bundle_record.n_chans;
    for (uint32_t i = 0; i < g_bundle_record.n_chans; i++) r.chans[i] = 0x41u + i;
    r.store_region_base = 0x600000ull;
    r.store_region_bytes = 1048576ull;
    return r;
}

/* Nothing was stored, nothing was claimed, the band was not touched. */
static int world_untouched(void) {
    int no_slots = 1;
    for (uint32_t s = 0; s < ENV_PAYLOAD_MAX; s++)
        if (env_payload_slot_claimed(s)) no_slots = 0;
    return env_ckpt_count_live() == 0 && g_attach_calls == 0 &&
           g_release_calls == 0 && no_slots;
}

int main(int argc, char** argv) {
    printf("=== app_bundle_entry: A2's kernel entry point (331) ===\n\n");

    if (argc < 2) {
        printf("FAIL: no bundle path — this test reads the warm bundle the tool\n"
               "      wrote; it does not build one in C.\n");
        return 1;
    }
    uint32_t bundle_len = 0;
    uint8_t* bundle = read_file(argv[1], &bundle_len);
    if (bundle == NULL) {
        printf("FAIL: cannot read %s\n", argv[1]);
        return 1;
    }

    /* The record, read with the SAME reader the verb uses, so the placement
     * this test asks for is the bundle's own and not a restatement of it. */
    struct AppBundleView view;
    if (app_bundle_read(bundle, bundle_len, &view) != AB_OK ||
        view.record_len != (uint32_t)sizeof g_bundle_record) {
        printf("FAIL: the argument is not a warm bundle this build can read\n");
        free(bundle);
        return 1;
    }
    memcpy(&g_bundle_record, view.record, sizeof g_bundle_record);

    reset_world();

    /* ── 0. No bundle bound ──────────────────────────────────────────────── */
    {
        struct SLSAppWarmInstallRequest req = request();
        int64_t rc = (int64_t)sys_sls_app_warm_install(&req);
        CHECK(rc == -(int64_t)AB_INSTALL_BUNDLE,
              "with no bundle bound the verb refuses AB_INSTALL_BUNDLE");
        CHECK(world_untouched() && env_ckpt_find(TARGET_PART, TARGET_INDEX) == NULL,
              "and the refused call left the table, the extent band and the slot claims untouched");
    }

    /* ── 1. The verb's own gates ─────────────────────────────────────────── */
    if (!app_bundle_bind(bundle, bundle_len)) {
        printf("FAIL: could not bind the bundle\n");
        free(bundle);
        return 1;
    }

    {
        struct SLSAppWarmInstallRequest req = request();
        g_caller.sidecar_authority = 0;
        int64_t rc = (int64_t)sys_sls_app_warm_install(&req);
        CHECK(rc == -(int64_t)AB_INSTALL_ARGS,
              "a caller without sidecar_authority is refused AB_INSTALL_ARGS");
        CHECK(world_untouched(), "and it never reached the install");

        reset_world();
        req = request();
        g_caller.partition_id = 2u;       /* a tenant, not the control plane */
        rc = (int64_t)sys_sls_app_warm_install(&req);
        CHECK(rc == -(int64_t)AB_INSTALL_ARGS,
              "a caller outside PARTITION_SYSTEM is refused AB_INSTALL_ARGS");
        CHECK(world_untouched(), "and the refused call stored and claimed nothing");

        reset_world();
        req = request();
        host_partition_destroy(TARGET_PART);
        rc = (int64_t)sys_sls_app_warm_install(&req);
        CHECK(rc == -(int64_t)AB_INSTALL_ARGS,
              "a target partition that does not exist is refused AB_INSTALL_ARGS");
        CHECK(world_untouched(), "and nothing was stored or claimed for it");

        reset_world();
        req = request();
        host_partition_set_paused(TARGET_PART, 1);
        rc = (int64_t)sys_sls_app_warm_install(&req);
        CHECK(rc == -(int64_t)AB_INSTALL_ARGS,
              "a paused target partition is refused AB_INSTALL_ARGS");
        CHECK(world_untouched(), "and the pause cost nothing");

        reset_world();
        req = request();
        req.n_regions = 0;
        rc = (int64_t)sys_sls_app_warm_install(&req);
        CHECK(rc == -(int64_t)AB_INSTALL_ARGS && world_untouched(),
              "a request that names no regions is refused AB_INSTALL_ARGS");
    }

    /* ── 2. The gate's refusals, AT THE ENTRY POINT ──────────────────────── */
    {
        reset_world();
        struct SLSAppWarmInstallRequest req = request();
        g_boot_sequence = g_bundle_record.sequence;   /* this boot claims it */
        int64_t rc = (int64_t)sys_sls_app_warm_install(&req);
        CHECK(rc == -(int64_t)AB_INSTALL_ADMIT &&
              app_bundle_install_refusal().a == (uint32_t)AB_ADMIT_SEQUENCE,
              "a bundle whose sequence this boot already claims is refused AB_INSTALL_ADMIT at the entry point");
        CHECK(world_untouched(),
              "and the refused bundle left the record table empty, the extent band untouched and every slot free");

        reset_world();
        req = request();
        req.region_base[0] += 4096ull;    /* not where it was captured */
        rc = (int64_t)sys_sls_app_warm_install(&req);
        CHECK(rc == -(int64_t)AB_INSTALL_ADMIT &&
              app_bundle_install_refusal().a == (uint32_t)AB_ADMIT_PLACEMENT,
              "a bundle that would land elsewhere is refused AB_INSTALL_ADMIT by placement");
        CHECK(world_untouched(),
              "and the placement refusal stored nothing, claimed no extent and took no slot");
    }

    /* ── 3. An admissible bundle installs ────────────────────────────────── */
    {
        reset_world();
        struct SLSAppWarmInstallRequest req = request();
        int64_t rc = (int64_t)sys_sls_app_warm_install(&req);
        CHECK(rc == 0, "an admissible warm bundle installs through the entry point");
        CHECK(env_ckpt_count_live() == 1 && g_attach_calls == 1,
              "one record was stored and one extent claimed");
        const struct EnvCkptRecord* stored = env_ckpt_find(TARGET_PART, TARGET_INDEX);
        CHECK(stored != NULL && stored->env_id == TARGET_ENV &&
              stored->console_id == TARGET_CONSOLE &&
              stored->sequence == g_boot_sequence &&
              (stored->flags & ENV_CKPT_FLAG_FROM_BUNDLE) != 0,
              "the stored record is the created environment's, marked, with this boot's sequence");
        CHECK(req.out_slot == 0ull && req.out_sequence == g_boot_sequence &&
              env_payload_slot_claimed(0),
              "the verb reports the slot and sequence, and the slot is held");
        CHECK(stored != NULL && stored->state_lba == g_extent_lba,
              "and the record names the extent the install claimed");
    }

    /* ── 4. Vacuity control ──────────────────────────────────────────────── */
    {
        reset_world();
        struct SLSAppWarmInstallRequest req = request();
        int64_t rc = (int64_t)sys_sls_app_warm_install(&req);
        CHECK(rc == 0 && env_ckpt_count_live() == 1,
              "after every refusal the same call still installs — the reds above were the spoiled facts");
    }

    free(bundle);
    printf("\n--- %d passed, %d failed ---\n", checks_passed, checks_failed);
    return checks_failed == 0 ? 0 : 1;
}
