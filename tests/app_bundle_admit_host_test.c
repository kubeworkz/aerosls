/*
 * app_bundle_admit_host_test.c — A2's refusal skeleton
 * (docs/AeroSLS-App-Bundle-Plan-v0.1.md §4, §5).
 *
 * ─── What this drives ─────────────────────────────────────────────────────
 * The REAL kernel/app_bundle_admit.c and kernel/env_ckpt.c, not a
 * reimplementation. One well-formed, bundle-marked record is the base; every
 * clause spoils exactly one fact, so a failure names the fact:
 *
 *   - a record that lands where it was captured, carries a different
 *     sequence and the bundle mark is ADMITTED (and still writes nothing);
 *   - a region base or frame count that would not land where it was captured
 *     is refused EP_REFUSE_PLACEMENT (b=0 / b=1);
 *   - a record claiming THIS boot's sequence is refused EP_REFUSE_SEQ;
 *   - a record without ENV_CKPT_FLAG_FROM_BUNDLE is refused
 *     ENV_CKPT_REFUSE_BUNDLE, and the same record is refused by the
 *     crash-replay gate from the other side — so the invariant is held at
 *     both ends rather than promised at one.
 *
 * The names are asserted as STRINGS, because that is this gate's contract
 * (kernel/app_bundle_admit.h, "why this gate has its own code numbers"): the
 * record layer's and the payload's code families overlap numerically, so one
 * integer cannot carry both and the name is the identifier.
 *
 * ─── Why the "writes nothing" clause is twice-checked ─────────────────────
 * A refusal that returned a code and stored the record anyway would pass a
 * test that only read the code. So every clause also asserts the observable
 * half: the live table is empty, no region is marked dirty, and the record's
 * own bytes are unchanged (the gate takes it const). That is the half a
 * later positive path could break without touching the codes.
 *
 * Build and run:
 *   gcc -Wall -Wextra -std=c11 -I . -I kernel -I drivers \
 *       -o /tmp/app_bundle_admit_host_test tests/app_bundle_admit_host_test.c \
 *       kernel/app_bundle_admit.c kernel/env_ckpt.c
 *   /tmp/app_bundle_admit_host_test
 */
#include "kernel/app_bundle_admit.h"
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

/* A record the record layer accepts, carrying the bundle mark. Same shape as
 * tests/env_ckpt_host_test.c's, so a field the validator starts requiring is
 * a failure in both tests rather than a surprise in one. */
static struct EnvCkptRecord good_record(void) {
    struct EnvCkptRecord r;
    memset(&r, 0, sizeof r);
    r.magic        = ENV_CKPT_REC_MAGIC;
    r.version      = ENV_CKPT_REC_VERSION;
    r.size         = (uint32_t)sizeof(struct EnvCkptRecord);
    r.sequence     = 41;                 /* NOT the local sequence below */
    r.partition_id = 3;
    r.index        = 0;
    r.env_id       = 100;
    r.console_id   = 3;
    r.flags        = ENV_CKPT_FLAG_QUIESCED | ENV_CKPT_FLAG_FROM_BUNDLE;
    r.n_tasks      = 2;
    r.n_regions    = 3;
    r.n_chans      = 4;
    r.chans[0] = 0x11; r.chans[1] = 0x12; r.chans[2] = 0x13; r.chans[3] = 0x14;

    r.regions[0].base = 0x100000ull; r.regions[0].frames = 1024;
    r.regions[0].kind = ENV_CKPT_REGION_POSIX_HEAP;
    r.regions[1].base = 0x200000ull; r.regions[1].frames = 64;
    r.regions[1].kind = ENV_CKPT_REGION_RD_HEAP;
    r.regions[2].base = 0x300000ull; r.regions[2].frames = 256;
    r.regions[2].kind = ENV_CKPT_REGION_RD_STORAGE;

    strcpy(r.tasks[0].name, "aerosls.posix.0");
    r.tasks[0].kind      = ENV_CKPT_TASK_POSIX_SIDECAR;
    r.tasks[0].cap_count = 5;
    r.tasks[0].entry     = 0x401000ull;
    r.tasks[0].stack_bottom = 0x700000ull;
    r.tasks[0].stack_top    = 0x701000ull;

    strcpy(r.tasks[1].name, "drv.ramdisk.0");
    r.tasks[1].kind      = ENV_CKPT_TASK_RAMDISK_SIDECAR;
    r.tasks[1].cap_count = 4;
    r.tasks[1].entry     = 0x402000ull;
    r.tasks[1].stack_bottom = 0x702000ull;
    r.tasks[1].stack_top    = 0x703000ull;
    return r;
}

#define LOCAL_SEQ 7ull

/* The placement this partition WOULD give the record: identical to the
 * capture's, which is the only case §4.1 admits. */
static struct AppBundleAdmission admission_for(const struct EnvCkptRecord* rec) {
    struct AppBundleAdmission in;
    memset(&in, 0, sizeof in);
    in.record = rec;
    for (uint32_t i = 0; i < rec->n_regions; i++) {
        in.landed_base[i]   = rec->regions[i].base;
        in.landed_frames[i] = rec->regions[i].frames;
    }
    in.local_sequence = LOCAL_SEQ;
    return in;
}

static int table_is_empty(void) {
    if (env_ckpt_count_live() != 0) return 0;
    for (uint32_t i = 0; i < ENV_CKPT_MAX; i++) {
        struct EnvCkptRecord zero;
        memset(&zero, 0, sizeof zero);
        if (memcmp(&env_ckpt_table[i], &zero, sizeof zero) != 0) return 0;
    }
    return 1;
}

/* One refusal clause, asserted the same way every time: the code AND the two
 * operands it names, then the "nothing happened" half. */
static void expect_refusal(const char* what, const struct EnvCkptRecord* rec,
                           int want_code, uint32_t want_a, uint32_t want_b) {
    struct EnvCkptRecord before = *rec;
    struct AppBundleRefusal out;
    struct AppBundleAdmission in = admission_for(rec);
    int rc = app_bundle_admit(&in, &out);

    char msg[320];
    snprintf(msg, sizeof msg, "%s: refused %s (got %s, a=%u b=%u want a=%u b=%u)",
             what, app_bundle_admit_refusal_name(want_code),
             app_bundle_admit_refusal_name(rc), out.a, out.b, want_a, want_b);
    CHECK(rc == want_code && out.a == want_a && out.b == want_b, msg);

    snprintf(msg, sizeof msg, "%s: the refusal wrote no record (table empty, no dirty mark, record bytes unchanged)", what);
    CHECK(table_is_empty() && g_dirty_mask == 0 && g_mark_calls == 0 &&
          memcmp(&before, rec, sizeof before) == 0, msg);

    struct AppBundleRefusal last = app_bundle_admit_refusal();
    snprintf(msg, sizeof msg, "%s: the refusal is a queryable fact (last refusal names the same code)", what);
    CHECK(last.code == (uint32_t)want_code && last.a == want_a && last.b == want_b, msg);
}

int main(void) {
    printf("=== app_bundle_admit: A2 import refusal skeleton ===\n\n");

    env_ckpt_reset();
    g_dirty_mask = 0; g_mark_calls = 0;

    /* ── 0. The base record is one the record layer accepts ──────────────── */
    struct EnvCkptRecord r = good_record();
    CHECK(env_ckpt_valid(&r) == ENV_CKPT_REFUSE_NONE,
          "the base record validates — including ENV_CKPT_FLAG_FROM_BUNDLE, which the known-flags mask must not refuse");

    /* ── 1. A record that re-keys cleanly is admitted, and still writes ──── */
    {
        struct AppBundleRefusal out;
        struct AppBundleAdmission in = admission_for(&r);
        int rc = app_bundle_admit(&in, &out);

        CHECK(rc == AB_ADMIT_OK,
              "a marked record landing at its captured bases, with a different sequence, is admitted");
        CHECK(out.code == AB_ADMIT_OK && table_is_empty() && g_dirty_mask == 0,
              "admission stores nothing either — the positive import path is a later step, not this one");
        CHECK(strcmp(app_bundle_admit_refusal_name(rc), "EP_REFUSE_NONE") == 0,
              "an admitted record names EP_REFUSE_NONE");
    }

    /* ── 2. Placement: a base that moved is refused, not rebased ─────────── */
    {
        struct EnvCkptRecord bad = good_record();
        struct AppBundleAdmission in = admission_for(&bad);
        in.landed_base[1] = 0x900000ull;    /* the ramdisk heap lands elsewhere */
        struct AppBundleRefusal out;
        int rc = app_bundle_admit(&in, &out);

        CHECK(rc == AB_ADMIT_PLACEMENT && out.a == ENV_CKPT_REGION_RD_HEAP && out.b == 0,
              "a region that would land at another base is refused EP_REFUSE_PLACEMENT (a=kind, b=0)");
        CHECK(strcmp(app_bundle_admit_refusal_name(rc), "EP_REFUSE_PLACEMENT") == 0,
              "the placement refusal is NAMED EP_REFUSE_PLACEMENT — the plan's own code, not a number a caller has to translate");
        CHECK(table_is_empty() && g_dirty_mask == 0 && g_mark_calls == 0,
              "the placement refusal wrote no record and marked nothing");
    }

    /* ── 3. Placement: a frame count that moved is refused too ──────────── */
    {
        struct EnvCkptRecord bad = good_record();
        struct AppBundleAdmission in = admission_for(&bad);
        in.landed_frames[0] = 2048;         /* the heap would come back bigger */
        struct AppBundleRefusal out;
        int rc = app_bundle_admit(&in, &out);

        CHECK(rc == AB_ADMIT_PLACEMENT && out.a == ENV_CKPT_REGION_POSIX_HEAP && out.b == 1,
              "a region whose frame count differs is refused EP_REFUSE_PLACEMENT (a=kind, b=1) — the count is the environment's shape");
    }

    /* ── 4. Sequence: a bundle claiming this boot's batch ───────────────── */
    {
        struct EnvCkptRecord bad = good_record();
        bad.sequence = LOCAL_SEQ;
        expect_refusal("a sequence that collides with this boot's", &bad,
                       AB_ADMIT_SEQUENCE, (uint32_t)LOCAL_SEQ, (uint32_t)LOCAL_SEQ);
        CHECK(strcmp(app_bundle_admit_refusal_name(AB_ADMIT_SEQUENCE), "EP_REFUSE_SEQ") == 0,
              "the sequence refusal is NAMED EP_REFUSE_SEQ");
    }

    /* ── 5. Crash adoption: no bundle mark ──────────────────────────────── */
    {
        struct EnvCkptRecord bad = good_record();
        bad.flags = ENV_CKPT_FLAG_QUIESCED;   /* exactly what a checkpoint writes */
        expect_refusal("a record without the bundle mark", &bad,
                       AB_ADMIT_BUNDLE, bad.index, bad.flags);
        CHECK(strcmp(app_bundle_admit_refusal_name(AB_ADMIT_BUNDLE), "ENV_CKPT_REFUSE_BUNDLE") == 0,
              "the adoption refusal is NAMED ENV_CKPT_REFUSE_BUNDLE");
    }

    /* ── 6. Order: placement is named first when all three are wrong ─────── */
    {
        struct EnvCkptRecord bad = good_record();
        bad.sequence = LOCAL_SEQ;
        bad.flags    = ENV_CKPT_FLAG_QUIESCED;
        struct AppBundleAdmission in = admission_for(&bad);
        in.landed_base[2] = 0xA00000ull;
        struct AppBundleRefusal out;
        int rc = app_bundle_admit(&in, &out);
        CHECK(rc == AB_ADMIT_PLACEMENT,
              "with placement, sequence and mark all wrong, the gate names the PLACEMENT — the fact an operator can act on");
    }

    /* ── 7. A record this build cannot read is refused as a bad record ──── */
    {
        struct EnvCkptRecord bad = good_record();
        bad.magic = 0;                        /* not this build's format */
        struct AppBundleAdmission in = admission_for(&bad);
        struct AppBundleRefusal out;
        int rc = app_bundle_admit(&in, &out);
        CHECK(rc == AB_ADMIT_BAD_RECORD && out.a == ENV_CKPT_REFUSE_BAD_MAGIC,
              "an unreadable record is refused ENV_CKPT_REFUSE_BAD_RECORD with the record layer's own reason in a (BAD_MAGIC)");
        CHECK(table_is_empty() && g_dirty_mask == 0,
              "the bad-record refusal wrote nothing");
    }

    /* ── 8. The crash-replay path refuses the same record from its side ──── */
    {
        struct EnvCkptRecord marked = good_record();
        CHECK(env_ckpt_restore_admissible(&marked) == ENV_CKPT_REFUSE_BUNDLE,
              "env_ckpt_restore_admissible() refuses a bundle-marked record BY NAME (the crash path never replays an installed app)");

        struct EnvCkptRecord local = good_record();
        local.flags = ENV_CKPT_FLAG_QUIESCED;   /* a local capture */
        CHECK(env_ckpt_restore_admissible(&local) != ENV_CKPT_REFUSE_BUNDLE,
              "the same record WITHOUT the mark is not refused for being a bundle — the refusal is the flag, not the record shape");

        CHECK(env_ckpt_restore_admissible((const struct EnvCkptRecord*)0) != ENV_CKPT_REFUSE_NONE,
              "a NULL record is still refused (the replay gate's own argument check is intact)");
    }

    /* ── 9. Vacuity control: no argument means no admission ─────────────── */
    {
        struct AppBundleRefusal out;
        int rc = app_bundle_admit((const struct AppBundleAdmission*)0, &out);
        CHECK(rc == AB_ADMIT_BAD_RECORD && out.a == ENV_CKPT_REFUSE_BAD_IDENTITY,
              "a NULL admission is refused (ENV_CKPT_REFUSE_BAD_IDENTITY in a): a gate with no input decides nothing");
        CHECK(table_is_empty() && g_dirty_mask == 0,
              "the NULL refusal wrote nothing either");
    }

    printf("\n%d passed, %d failed\n", checks_passed, checks_failed);
    return checks_failed == 0 ? 0 : 1;
}
