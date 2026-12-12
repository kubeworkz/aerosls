/*
 * app_bundle_install_host_test.c — A2's import path
 * (docs/AeroSLS-App-Bundle-Plan-v0.1.md §4).
 *
 * ─── What this drives ─────────────────────────────────────────────────────
 * The REAL kernel/app_bundle_install.c, kernel/app_bundle_rekey.c,
 * kernel/app_bundle_admit.c, kernel/env_payload_slots.c and kernel/env_ckpt.c.
 * The bundle's record comes from the warm bundle tools/app_bundle.py wrote,
 * passed as the one argument — the import runs on the tool's real bytes.
 *
 * Two things are NOT real here, and they are named, not hidden:
 *   - env_storage_attach/extent_of/release are a 3-line double that counts its
 *     calls. The real ones write NVMe; the claim's ORDER and its ROLLBACK are
 *     what this test is about, and a count proves both.
 *   - env_payload_used_slots is a double over an empty directory, so slot 0 is
 *     the first free one. The real one reads the payload directory.
 *
 * ─── The clauses ──────────────────────────────────────────────────────────
 *   1. an admissible bundle is installed: one record stored, under the
 *      environment the CALLER created (partition, index, env_id, console),
 *      with this boot's sequence, the fresh channels and the claimed extent;
 *   2. the payload slot is claimed, so a capture will not take it;
 *   3. the stored record is refused by the crash-replay path by name;
 *   4. every refusal leaves NOTHING behind — no record, no attach, no claim —
 *      which is the clause the whole ordering exists for;
 *   5. a failure AFTER a claim gives the claim back (attach refusal, store
 *      refusal), so a refused import costs the extent band nothing either.
 *
 * Build and run (the argument is the 784-byte record the tool extracted):
 *   gcc -Wall -Wextra -std=c11 -I . -I kernel -I drivers \
 *       -o /tmp/app_bundle_install_host_test tests/app_bundle_install_host_test.c \
 *       kernel/app_bundle_install.c kernel/app_bundle_rekey.c \
 *       kernel/app_bundle_admit.c kernel/env_payload_slots.c kernel/env_ckpt.c
 *   /tmp/app_bundle_install_host_test /tmp/warm/record.bin
 */
#include "kernel/app_bundle_install.h"
#include "kernel/app_bundle_rekey.h"
#include "kernel/env_payload_slots.h"
#include "kernel/checkpoint_delta.h"
#include "tests/partition_host_stubs.h"   /* env_ckpt.c's partition_* */
#include <stdio.h>
#include <string.h>
#include <stdint.h>

/* ─── Link stubs, the same set tests/env_ckpt_host_test.c needs ─────────── */
static uint32_t g_dirty_mask = 0;
static int      g_mark_calls = 0;
void ckpt_mark_dirty(uint32_t region) {
    g_mark_calls++;
    if (region < 32) g_dirty_mask |= (1u << region);
}
/* The module's own refusal lines are printed: a red clause should show WHY it
 * is red, not only that it is. */
#include <stdarg.h>
void kernel_serial_printf(const char* fmt, ...) {
    va_list ap; va_start(ap, fmt); vprintf(fmt, ap); va_end(ap);
}

/* ─── The storage double: counts, answers, and one switchable refusal ───── */
static int      g_attach_calls = 0;
static int      g_release_calls = 0;
static uint64_t g_attach_status = 0;          /* ENV_STORAGE_OK */
static int      g_store_exists = 0;           /* the environment owns a store */
static uint64_t g_extent_lba = 1114112ull;    /* a real slot-0 extent */
static uint64_t g_extent_sectors = 2048ull;
static uint32_t g_extent_bytes = 1048576u;

uint64_t env_storage_attach(uint32_t partition_id, uint32_t index,
                            uint64_t region_base, uint64_t region_bytes) {
    (void)partition_id; (void)index; (void)region_base; (void)region_bytes;
    g_attach_calls++;
    if (g_attach_status == 0u) g_store_exists = 1;
    return g_attach_status;
}
/* env_storage.h: 0 when attached and durable, 1 when there is nothing to
 * name — so "no store" and "a store" are told apart here, not assumed. */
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

/* ─── The directory double: no payloads exist, so every slot is free ────── */
static uint32_t g_used[ENV_PAYLOAD_MAX];
static int      g_used_n = 0;
int env_payload_used_slots(uint32_t* out, uint32_t cap) {
    for (int i = 0; i < g_used_n && (uint32_t)i < cap; i++) out[i] = g_used[i];
    return g_used_n;
}

static int checks_passed = 0;
static int checks_failed = 0;
#define CHECK(cond, msg) do { \
    if (!(cond)) { printf("FAIL: %s\n", msg); checks_failed++; } \
    else         { printf("ok:   %s\n", msg); checks_passed++; } \
} while (0)

#define LOCAL_SEQ 7ull
/* The environment this node created. Deliberately NOT the bundle's identity. */
#define TARGET_PART 3u
#define TARGET_INDEX 2u
#define TARGET_ENV 555u
#define TARGET_CONSOLE 9u

static struct EnvCkptRecord g_base;

static int load_record(const char* path) {
    FILE* handle = fopen(path, "rb");
    if (handle == NULL) return 0;
    size_t got = fread(&g_base, 1, sizeof g_base, handle);
    fclose(handle);
    return got == sizeof g_base;
}

/* The caller's request: the created environment, and the recorded placement. */
static struct AppBundleInstallRequest request(void) {
    struct AppBundleInstallRequest r;
    memset(&r, 0, sizeof r);
    r.record = (const uint8_t*)&g_base;
    r.record_len = (uint32_t)sizeof g_base;
    r.partition_id = TARGET_PART;
    r.index = TARGET_INDEX;
    r.env_id = TARGET_ENV;
    r.console_id = TARGET_CONSOLE;
    r.local_sequence = LOCAL_SEQ;
    for (uint32_t i = 0; i < g_base.n_regions; i++) {
        r.landed_base[i]   = g_base.regions[i].base;
        r.landed_frames[i] = g_base.regions[i].frames;
    }
    r.region_base = 0x500000ull;
    r.region_bytes = 1048576ull;
    for (uint32_t i = 0; i < ENV_CKPT_MAX_CHANS; i++) r.chans[i] = 0x31u + i;
    return r;
}

/* Back to a boot's empty state: no records, no claims, no counts. */
static void reset_world(void) {
    env_ckpt_reset();
    env_payload_slots_reset();
    g_attach_calls = g_release_calls = 0;
    g_attach_status = 0;
    g_store_exists = 0;
    g_used_n = 0;
    g_dirty_mask = 0; g_mark_calls = 0;
}

int main(int argc, char** argv) {
    printf("=== app_bundle_install: A2's import path ===\n\n");

    if (argc < 2) {
        printf("FAIL: no record path — this test reads the record from the\n"
               "      warm bundle tools/app_bundle.py wrote; it does not build\n"
               "      one in C.\n");
        return 1;
    }
    if (!load_record(argv[1])) {
        printf("FAIL: cannot read a %d-byte record from %s\n",
               (int)sizeof(struct EnvCkptRecord), argv[1]);
        return 1;
    }

    reset_world();

    /* ── 0. The input ────────────────────────────────────────────────────── */
    CHECK(env_ckpt_valid(&g_base) == ENV_CKPT_REFUSE_NONE &&
          (g_base.flags & ENV_CKPT_FLAG_FROM_BUNDLE) != 0 &&
          g_base.partition_id != TARGET_PART,
          "the input is the tool's warm record, and it names the EXPORTING node's environment — not the one this node created");

    /* ── 1. A correct install ────────────────────────────────────────────── */
    struct AppBundleInstallRequest req = request();
    struct AppBundleInstallResult got;
    memset(&got, 0, sizeof got);
    uint32_t rc = app_bundle_install(&req, &got);
    CHECK(rc == AB_INSTALL_OK, "an admissible bundle is installed (AB_INSTALL_OK / EP_REFUSE_NONE)");
    CHECK(env_ckpt_count_live() == 1 && g_attach_calls == 1,
          "one record is stored, and one extent was claimed — once each");

    const struct EnvCkptRecord* stored = env_ckpt_find(TARGET_PART, TARGET_INDEX);
    CHECK(stored != (const struct EnvCkptRecord*)0,
          "the stored record is keyed by the environment the CALLER created");
    if (stored != (const struct EnvCkptRecord*)0) {
        CHECK(stored->env_id == TARGET_ENV && stored->console_id == TARGET_CONSOLE,
              "the stored record carries the created env_id and console binding, not the exporting node's");
        CHECK(stored->sequence == LOCAL_SEQ && stored->sequence != g_base.sequence,
              "the stored record carries this boot's sequence (renumbered)");
        CHECK((stored->flags & ENV_CKPT_FLAG_FROM_BUNDLE) != 0,
              "the stored record is marked as imported, so the crash path can refuse it");
        int chans_ok = 1;
        for (uint32_t i = 0; i < ENV_CKPT_MAX_CHANS; i++)
            if (stored->chans[i] != req.chans[i]) chans_ok = 0;
        CHECK(chans_ok, "the stored record carries the freshly minted channels");
        CHECK(stored->state_lba == g_extent_lba &&
              stored->state_sectors == g_extent_sectors &&
              stored->state_bytes == g_extent_bytes,
              "the stored record names the extent this node just claimed, in all three fields");
        CHECK(memcmp(stored->regions, g_base.regions, sizeof g_base.regions) == 0 &&
              memcmp(stored->tasks, g_base.tasks, sizeof g_base.tasks) == 0,
              "the captured regions and tasks are stored exactly as captured — the install moved keys, not content");
        CHECK(env_ckpt_restore_admissible(stored) == ENV_CKPT_REFUSE_BUNDLE,
              "the crash-replay path refuses the stored record by name, from the other side");
    }
    CHECK(got.slot == 0 && env_payload_slot_claimed(0),
          "the payload slot is claimed for this import, so a capture cannot take it");
    CHECK(got.sequence == LOCAL_SEQ && got.state_lba == g_extent_lba,
          "the result reports the sequence and the extent the record carries");

    /* ── 2. A gate refusal costs nothing ─────────────────────────────────── */
    reset_world();
    req = request();
    req.local_sequence = g_base.sequence;   /* the bundle claims this boot */
    memset(&got, 0, sizeof got);
    rc = app_bundle_install(&req, &got);
    CHECK(rc == AB_INSTALL_ADMIT &&
          app_bundle_install_refusal().a == (uint32_t)AB_ADMIT_SEQUENCE,
          "a sequence collision is refused AB_INSTALL_ADMIT, naming the gate's own code");
    CHECK(env_ckpt_count_live() == 0 &&
          g_attach_calls == 0 &&
          !env_payload_slot_claimed(0) && !env_payload_slot_claimed(1) &&
          !env_payload_slot_claimed(2) && !env_payload_slot_claimed(3),
          "the refused bundle stored nothing: no record, no extent claim, no slot claim");

    reset_world();
    req = request();
    req.landed_base[0] += 4096ull;          /* not where it was captured */
    rc = app_bundle_install(&req, &got);
    CHECK(rc == AB_INSTALL_ADMIT &&
          app_bundle_install_refusal().a == (uint32_t)AB_ADMIT_PLACEMENT,
          "a bundle that would land elsewhere is refused AB_INSTALL_ADMIT by placement");
    CHECK(env_ckpt_count_live() == 0 && g_attach_calls == 0 &&
          !env_payload_slot_claimed(0),
          "the placement refusal also stored nothing and claimed nothing");

    reset_world();
    req = request();
    req.record_len = (uint32_t)sizeof(struct EnvCkptRecord) - 1u;
    rc = app_bundle_install(&req, &got);
    CHECK(rc == AB_INSTALL_ARGS && env_ckpt_count_live() == 0 && g_attach_calls == 0,
          "a short record is refused AB_INSTALL_ARGS before anything is claimed");

    /* ── 3. No free slot ─────────────────────────────────────────────────── */
    reset_world();
    for (uint32_t s = 0; s < ENV_PAYLOAD_MAX; s++) (void)env_payload_slot_claim(s);
    req = request();
    rc = app_bundle_install(&req, &got);
    CHECK(rc == AB_INSTALL_SLOT && env_ckpt_count_live() == 0 && g_attach_calls == 0,
          "when every payload slot is claimed the import is refused AB_INSTALL_SLOT, before any extent claim");
    env_payload_slots_reset();

    /* ── 4. A claim made is a claim given back ───────────────────────────── */
    reset_world();
    g_attach_status = 1u;                   /* ENV_STORAGE_ERR_QUOTA */
    req = request();
    rc = app_bundle_install(&req, &got);
    CHECK(rc == AB_INSTALL_EXTENT && app_bundle_install_refusal().a == 1u &&
          env_ckpt_count_live() == 0 && !env_payload_slot_claimed(0),
          "a quota refusal is AB_INSTALL_EXTENT, and the slot it had claimed is given back");

    /* ── 4b. A store the environment already owns survives ──────────────── */
    reset_world();
    g_store_exists = 1;                     /* it already has data in it */
    req = request();
    memset(&got, 0, sizeof got);
    rc = app_bundle_install(&req, &got);
    CHECK(rc == AB_INSTALL_EXTENT && app_bundle_install_refusal().b == 2u &&
          app_bundle_install_refusal().a == g_extent_bytes,
          "an environment that ALREADY owns a store is refused AB_INSTALL_EXTENT (b=2) before any attach, naming the extent it has");
    CHECK(g_attach_calls == 0 && g_release_calls == 0 && g_store_exists == 1,
          "the pre-existing store survives the refusal: it was never re-attached and never released");
    CHECK(env_ckpt_count_live() == 0 && !env_payload_slot_claimed(0),
          "and the pre-existing store's refusal still gives the payload slot back");

    reset_world();
    /* Fill the record table, so the store's own refusal can be seen. */
    for (uint32_t i = 0; i < ENV_CKPT_MAX; i++) {
        struct EnvCkptRecord filler = g_base;
        filler.index = 10u + i;
        filler.sequence = 100u + i;
        filler.partition_id = 1u;
        (void)env_ckpt_record(&filler);
    }
    CHECK(env_ckpt_count_live() == ENV_CKPT_MAX,
          "the table is full before the install (four other environments)");
    req = request();
    rc = app_bundle_install(&req, &got);
    CHECK(rc == AB_INSTALL_STORE &&
          app_bundle_install_refusal().a == (uint32_t)ENV_CKPT_REFUSE_FULL,
          "a full record table is refused AB_INSTALL_STORE, naming the record layer's code");
    CHECK(env_ckpt_count_live() == ENV_CKPT_MAX && g_attach_calls == 1 &&
          g_release_calls == 1 && !env_payload_slot_claimed(0),
          "the store refusal gave back BOTH claims: the extent was released and the slot is free again");

    /* ── 5. Names, and the vacuity control ───────────────────────────────── */
    CHECK(strcmp(app_bundle_install_refusal_name(AB_INSTALL_OK), "EP_REFUSE_NONE") == 0 &&
          strcmp(app_bundle_install_refusal_name(AB_INSTALL_ARGS), "AB_INSTALL_ARGS") == 0 &&
          strcmp(app_bundle_install_refusal_name(AB_INSTALL_ADMIT), "AB_INSTALL_ADMIT") == 0 &&
          strcmp(app_bundle_install_refusal_name(AB_INSTALL_RECORD), "AB_INSTALL_RECORD") == 0 &&
          strcmp(app_bundle_install_refusal_name(AB_INSTALL_SLOT), "AB_INSTALL_SLOT") == 0 &&
          strcmp(app_bundle_install_refusal_name(AB_INSTALL_EXTENT), "AB_INSTALL_EXTENT") == 0 &&
          strcmp(app_bundle_install_refusal_name(AB_INSTALL_STORE), "AB_INSTALL_STORE") == 0,
          "every answer has its own name");

    reset_world();
    req = request();
    memset(&got, 0, sizeof got);
    rc = app_bundle_install(&req, &got);
    CHECK(rc == AB_INSTALL_OK && env_ckpt_count_live() == 1 &&
          env_ckpt_find(TARGET_PART, TARGET_INDEX) != (const struct EnvCkptRecord*)0,
          "after every refusal the correct install still succeeds — the reds above were the spoiled facts");

    printf("\n--- %d passed, %d failed ---\n", checks_passed, checks_failed);
    return checks_failed == 0 ? 0 : 1;
}
