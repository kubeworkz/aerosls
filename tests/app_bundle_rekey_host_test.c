/*
 * app_bundle_rekey_host_test.c — A2's re-key
 * (docs/AeroSLS-App-Bundle-Plan-v0.1.md §4).
 *
 * ─── What this drives ─────────────────────────────────────────────────────
 * The REAL kernel/app_bundle_rekey.c, kernel/app_bundle_admit.c and
 * kernel/env_ckpt.c, not a reimplementation. The input is the record from a
 * warm bundle that tools/app_bundle.py wrote and extracted, passed as the one
 * argument — so the import runs on the tool's real bytes, through the real
 * gate, into the real record layer's validator.
 *
 * The record the tool writes carries: sequence 41, three regions at
 * 0x100000/1024, 0x200000/64, 0x300000/256, channels 0x11..0x14, the extent
 * 1130496 + 2048 sectors (1048576 bytes) and the bundle mark. This test does
 * not restate those numbers as its own belief: it READS them from the record
 * and asserts the re-key against them, so a tool change moves the test with it.
 *
 * ─── What a success must show ─────────────────────────────────────────────
 *   - the four re-keyed facts are the NEW ones (slot, extent, channels, and
 *     this boot's sequence);
 *   - every identity fact is the CAPTURED one, byte for byte (regions, tasks,
 *     partition, index, env_id, console binding) — a re-key that "repaired"
 *     identity would be a different environment;
 *   - the bundle mark is set, and the crash-replay path refuses the result;
 *   - no byte reaches the record table.
 *
 * ─── What a refusal must show ─────────────────────────────────────────────
 * Each fresh fact is spoiled on its own and the ANSWER is asserted as a code
 * and two operands, plus its NAME — the name is the contract, as in
 * app_bundle_admit.h. A gate refusal must arrive as AB_REKEY_GATE with the
 * gate's own code, so a caller can tell "the bundle is inadmissible" from
 * "the caller passed bad keys". And a refused call must leave the caller's
 * output untouched: the re-key writes only on success.
 *
 * Build and run (the argument is the 784-byte record the tool extracted):
 *   gcc -Wall -Wextra -std=c11 -I . -I kernel -I drivers \
 *       -o /tmp/app_bundle_rekey_host_test tests/app_bundle_rekey_host_test.c \
 *       kernel/app_bundle_rekey.c kernel/app_bundle_admit.c kernel/env_ckpt.c
 *   /tmp/app_bundle_rekey_host_test /tmp/warm/record.bin
 */
#include "kernel/app_bundle_rekey.h"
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
void kernel_serial_printf(const char* fmt, ...) { (void)fmt; }

#include "kernel/env_storage.h"
int env_storage_extent_of(uint32_t partition_id, uint32_t index,
                          uint64_t* out_lba, uint64_t* out_sectors,
                          uint32_t* out_bytes) {
    (void)partition_id; (void)index;
    (void)out_lba; (void)out_sectors; (void)out_bytes;
    return 1;
}

static int checks_passed = 0;
static int checks_failed = 0;
#define CHECK(cond, msg) do { \
    if (!(cond)) { printf("FAIL: %s\n", msg); checks_failed++; } \
    else         { printf("ok:   %s\n", msg); checks_passed++; } \
} while (0)

/* This boot's checkpoint sequence. Deliberately NOT the bundle's. */
#define LOCAL_SEQ 7ull
/* The sentinel a refused call must not overwrite. */
#define SENTINEL_SEQ 0xDEADBEEFCAFEF00Dull

static struct EnvCkptRecord g_base;

static int load_record(const char* path) {
    FILE* handle = fopen(path, "rb");
    if (handle == NULL) return 0;
    size_t got = fread(&g_base, 1, sizeof g_base, handle);
    fclose(handle);
    return got == sizeof g_base;
}

/* The gate's input: the record's own placement (identity mapping), and this
 * boot's sequence. A copy each call, so one clause cannot move the base. */
static struct AppBundleAdmission admission(void) {
    struct AppBundleAdmission in;
    memset(&in, 0, sizeof in);
    in.record = &g_base;
    for (uint32_t i = 0; i < g_base.n_regions; i++) {
        in.landed_base[i]   = g_base.regions[i].base;
        in.landed_frames[i] = g_base.regions[i].frames;
    }
    in.local_sequence = LOCAL_SEQ;
    return in;
}

/* Fresh facts a correct caller would decide: a slot, an extent that does not
 * overlap the captured one, and four handles that are not the captured ones. */
static struct AppBundleFresh good_fresh(void) {
    struct AppBundleFresh f;
    memset(&f, 0, sizeof f);
    f.slot          = 3u;
    f.state_lba     = 2000000ull;
    f.state_sectors = 2048ull;
    f.state_bytes   = 1048576u;
    for (uint32_t i = 0; i < ENV_CKPT_MAX_CHANS; i++) f.chans[i] = 0x21u + i;
    return f;
}

static int rekey(const struct AppBundleAdmission* in,
                 const struct AppBundleFresh* fresh, int* code,
                 struct AppBundleRefusal* why) {
    struct AppBundleRekeyed out;
    memset(&out, 0, sizeof out);
    *code = app_bundle_rekey(in, fresh, &out);
    *why  = app_bundle_rekey_refusal();
    return *code;
}

/* One spoiled fact: the answer's code, its two operands and its name. */
static int refuses(const char* what, struct AppBundleFresh fresh,
                   int want_code, uint32_t want_a, uint32_t want_b) {
    struct AppBundleAdmission in = admission();
    int code = 0;
    struct AppBundleRefusal why;
    rekey(&in, &fresh, &code, &why);
    if (code != want_code || why.code != (uint32_t)want_code ||
        why.a != want_a || why.b != want_b) {
        printf("FAIL: %s — expected %s a=%u b=%u, got %s a=%u b=%u\n", what,
               app_bundle_rekey_refusal_name(want_code), want_a, want_b,
               app_bundle_rekey_refusal_name(code), why.a, why.b);
        checks_failed++;
        return 0;
    }
    return 1;
}

static void ok_refusal(const char* what, int ok) {
    if (ok) { printf("ok:   %s\n", what); checks_passed++; }
}

int main(int argc, char** argv) {
    printf("=== app_bundle_rekey: A2's import re-key ===\n\n");

    if (argc < 2) {
        printf("FAIL: no record path — this test reads the record from the\n"
               "      warm bundle tools/app_bundle.py wrote; it does not build\n"
               "      one in C.\n");
        return 1;
    }
    if (!load_record(argv[1])) {
        printf("FAIL: cannot read a %d-byte record from %s — the tool's warm\n"
               "      bundle is the only accepted input\n",
               (int)sizeof(struct EnvCkptRecord), argv[1]);
        return 1;
    }

    env_ckpt_reset();
    g_dirty_mask = 0; g_mark_calls = 0;

    /* ── 0. The input is the tool's warm record ──────────────────────────── */
    struct AppBundleAdmission in = admission();
    CHECK(env_ckpt_valid(&g_base) == ENV_CKPT_REFUSE_NONE &&
          (g_base.flags & ENV_CKPT_FLAG_FROM_BUNDLE) != 0 &&
          g_base.sequence != LOCAL_SEQ && g_base.n_regions == ENV_CKPT_MAX_REGIONS,
          "the input is the tool's warm record: valid, marked, three regions, and a sequence this boot does not claim");
    CHECK(g_base.state_sectors != 0ull && g_base.state_bytes != 0u,
          "the captured record carries a storage extent, so the overlap rule has something to compare against");

    /* ── 1. A correct re-key ─────────────────────────────────────────────── */
    struct AppBundleFresh fresh = good_fresh();
    struct AppBundleRekeyed out;
    memset(&out, 0, sizeof out);
    int rc = app_bundle_rekey(&in, &fresh, &out);
    CHECK(rc == AB_REKEY_OK && app_bundle_rekey_refusal().code == AB_REKEY_OK,
          "a correct re-key succeeds and reports EP_REFUSE_NONE");
    CHECK((out.record.flags & ENV_CKPT_FLAG_FROM_BUNDLE) != 0,
          "the re-keyed record carries the bundle mark — the crash path can never adopt it");
    CHECK((out.record.flags & ENV_CKPT_FLAG_QUIESCED) ==
          (g_base.flags & ENV_CKPT_FLAG_QUIESCED),
          "the captured QUIESCED bit is preserved: re-keying changes keys, not provenance");
    CHECK(out.record.sequence == LOCAL_SEQ && out.record.sequence != g_base.sequence,
          "the sequence is this boot's (renumbered), not the exporting node's");

    int chans_ok = 1;
    for (uint32_t i = 0; i < ENV_CKPT_MAX_CHANS; i++)
        if (out.record.chans[i] != fresh.chans[i]) chans_ok = 0;
    CHECK(chans_ok && out.record.n_chans == g_base.n_chans,
          "every channel is the freshly minted handle, and the count is unchanged");
    CHECK(out.record.state_lba == fresh.state_lba &&
          out.record.state_sectors == fresh.state_sectors &&
          out.record.state_bytes == fresh.state_bytes,
          "the extent is the fresh one, in all three fields");
    CHECK(out.slot == fresh.slot, "the payload slot travels out with the record");

    CHECK(out.record.partition_id == g_base.partition_id &&
          out.record.index == g_base.index &&
          out.record.env_id == g_base.env_id &&
          out.record.console_id == g_base.console_id &&
          out.record.n_tasks == g_base.n_tasks &&
          out.record.n_regions == g_base.n_regions,
          "identity is untouched: partition, index, env_id, console binding and the counts");
    CHECK(memcmp(out.record.regions, g_base.regions, sizeof g_base.regions) == 0,
          "the captured regions are copied byte for byte — a re-key never moves a region");
    CHECK(memcmp(out.record.tasks, g_base.tasks, sizeof g_base.tasks) == 0,
          "the captured tasks are copied byte for byte — entries and stacks are the capture's");
    CHECK(env_ckpt_valid(&out.record) == ENV_CKPT_REFUSE_NONE,
          "the record layer accepts the re-keyed record");
    CHECK(env_ckpt_restore_admissible(&out.record) == ENV_CKPT_REFUSE_BUNDLE,
          "the crash-replay gate refuses the re-keyed record by name, from the other side");
    CHECK(env_ckpt_count_live() == 0 && g_mark_calls == 0,
          "the re-key stored nothing and marked no region dirty — the store is the next step");

    /* ── 2. A slot outside the band ──────────────────────────────────────── */
    fresh = good_fresh();
    fresh.slot = ENV_PAYLOAD_MAX;
    ok_refusal("a slot past the payload band is refused AB_REKEY_SLOT with the band size as operand b",
               refuses("slot past the band", fresh, AB_REKEY_SLOT,
                       ENV_PAYLOAD_MAX, ENV_PAYLOAD_MAX));

    /* ── 3. The extent, rule by rule ─────────────────────────────────────── */
    fresh = good_fresh(); fresh.state_lba = 0ull;
    ok_refusal("an extent with LBA 0 is refused AB_REKEY_EXTENT (rule 1)",
               refuses("extent lba 0", fresh, AB_REKEY_EXTENT, 0u, 1u));

    fresh = good_fresh(); fresh.state_sectors = 0ull;
    ok_refusal("an extent with no sectors is refused AB_REKEY_EXTENT (rule 2)",
               refuses("extent sectors 0", fresh, AB_REKEY_EXTENT,
                       (uint32_t)fresh.state_lba, 2u));

    fresh = good_fresh(); fresh.state_bytes = 0u;
    ok_refusal("an extent with no bytes is refused AB_REKEY_EXTENT (rule 3)",
               refuses("extent bytes 0", fresh, AB_REKEY_EXTENT,
                       (uint32_t)fresh.state_lba, 3u));

    fresh = good_fresh(); fresh.state_bytes = 1048576u + 1u;
    ok_refusal("bytes that do not fit the sector count are refused AB_REKEY_EXTENT (rule 4)",
               refuses("extent over capacity", fresh, AB_REKEY_EXTENT,
                       (uint32_t)fresh.state_lba, 4u));

    fresh = good_fresh();
    fresh.state_lba = g_base.state_lba + 16ull;   /* inside the captured extent */
    ok_refusal("an extent that overlaps the captured range is refused AB_REKEY_EXTENT (rule 5)",
               refuses("extent overlaps the capture", fresh, AB_REKEY_EXTENT,
                       (uint32_t)fresh.state_lba, 5u));

    /* ── 4. The channels, rule by rule ───────────────────────────────────── */
    fresh = good_fresh(); fresh.chans[1] = 0u;
    ok_refusal("a zero channel is refused AB_REKEY_CHANS (rule 1)",
               refuses("channel zero", fresh, AB_REKEY_CHANS, 1u, 1u));

    fresh = good_fresh(); fresh.chans[2] = fresh.chans[0];
    ok_refusal("a duplicated channel is refused AB_REKEY_CHANS (rule 2)",
               refuses("channel duplicated", fresh, AB_REKEY_CHANS, 2u, 2u));

    fresh = good_fresh(); fresh.chans[3] = g_base.chans[0];
    ok_refusal("a channel that reuses a captured handle is refused AB_REKEY_CHANS (rule 3)",
               refuses("channel reuses the capture", fresh, AB_REKEY_CHANS, 3u, 3u));

    /* ── 5. The gate's answer travels through ────────────────────────────── */
    {
        struct AppBundleAdmission bad = admission();
        bad.local_sequence = g_base.sequence;   /* the bundle claims this boot */
        int code = 0;
        struct AppBundleRefusal why;
        fresh = good_fresh();
        rekey(&bad, &fresh, &code, &why);
        CHECK(code == AB_REKEY_GATE && why.a == (uint32_t)AB_ADMIT_SEQUENCE,
              "a sequence collision is refused by the GATE, and the re-key reports that gate code — not one of its own");
        CHECK(strcmp(app_bundle_rekey_refusal_name(code), "AB_REKEY_GATE") == 0,
              "the pass-through refusal is named AB_REKEY_GATE");
    }

    /* ── 6. A refused call writes nothing ────────────────────────────────── */
    {
        struct AppBundleRekeyed keep;
        memset(&keep, 0, sizeof keep);
        keep.record.sequence = SENTINEL_SEQ;
        keep.slot = 0xFFFFu;
        struct AppBundleRekeyed before = keep;
        fresh = good_fresh();
        fresh.slot = ENV_PAYLOAD_MAX;
        app_bundle_rekey(&in, &fresh, &keep);
        CHECK(memcmp(&keep, &before, sizeof keep) == 0,
              "a refused re-key leaves the caller's output byte for byte — the write happens only on success");
    }

    /* ── 7. Bad arguments, and the names ─────────────────────────────────── */
    {
        struct AppBundleRekeyed sink;
        fresh = good_fresh();
        CHECK(app_bundle_rekey((const struct AppBundleAdmission*)0, &fresh, &sink)
                  == AB_REKEY_OUT &&
              app_bundle_rekey(&in, (const struct AppBundleFresh*)0, &sink)
                  == AB_REKEY_OUT &&
              app_bundle_rekey(&in, &fresh, (struct AppBundleRekeyed*)0)
                  == AB_REKEY_OUT,
              "a null input, fresh-facts or output is refused AB_REKEY_OUT");
    }
    CHECK(strcmp(app_bundle_rekey_refusal_name(AB_REKEY_OK), "EP_REFUSE_NONE") == 0 &&
          strcmp(app_bundle_rekey_refusal_name(AB_REKEY_GATE), "AB_REKEY_GATE") == 0 &&
          strcmp(app_bundle_rekey_refusal_name(AB_REKEY_OUT), "AB_REKEY_OUT") == 0 &&
          strcmp(app_bundle_rekey_refusal_name(AB_REKEY_SLOT), "AB_REKEY_SLOT") == 0 &&
          strcmp(app_bundle_rekey_refusal_name(AB_REKEY_EXTENT), "AB_REKEY_EXTENT") == 0 &&
          strcmp(app_bundle_rekey_refusal_name(AB_REKEY_CHANS), "AB_REKEY_CHANS") == 0,
          "every answer has its own name, and EP_REFUSE_NONE is shared with the gate on purpose");

    /* ── 8. Vacuity control: the good case still works ───────────────────── */
    fresh = good_fresh();
    memset(&out, 0, sizeof out);
    CHECK(app_bundle_rekey(&in, &fresh, &out) == AB_REKEY_OK &&
          out.record.sequence == LOCAL_SEQ,
          "after every refusal the correct re-key still succeeds — the reds above were the spoiled facts");

    printf("\n--- %d passed, %d failed ---\n", checks_passed, checks_failed);
    return checks_failed == 0 ? 0 : 1;
}
