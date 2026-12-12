/*
 * app_import_kernel_host_test.c — the runner for the A1b/A1c import verb's
 * HOST gate (tests/app_import_kernel_check.sh).
 *
 * ─── Why a host gate, when the boot gate already runs the verb ────────────
 * tests/app_bundle_import_check.sh boots the ISO as it ships, so it can only
 * exercise the refusals init happens to ask for: an uncovered address. The
 * other refusals need bytes or placements the boot does not have:
 *
 *   * a BAD DIGEST needs a bundle that fails verification, and the initrd
 *     carries one bundle that must keep working;
 *   * an OVER-QUOTA DESTINATION needs a destination that starts inside a MEM
 *     cap and ends past it — init's real destinations are sized to fit;
 *   * an OVER-QUOTA STORE needs a partition whose storage quota is already
 *     met by what the store holds — a state two boots create, not one.
 *
 * All three are decisions about bytes, ranges and accounting, so they are
 * tested here: the runner is linked against the REAL kernel/app_import.c,
 * kernel/app_bundle.c, kernel/env_storage.c and kernel/storage_quota.c
 * (nothing is reimplemented), and only the kernel services those files touch
 * are stubbed — the serial writer, the caller's identity, the cap table, the
 * newc lookup, the partition table and the NVMe device (a RAM disk behind the
 * real entry points, the same stub tests/env_storage_host_test.c uses).
 *
 * ─── Cases, and what each one pins ────────────────────────────────────────
 *   covered        all three parts copied, store attached, reply = lengths
 *   bad-digest     a name byte flipped (inside the identity digest) ->
 *                  AB_REFUSE_DIGEST, and NOTHING copied (canaries intact)
 *   quota-capacity the caller's declared buffer is 1 byte short ->
 *                  AB_REFUSE_ARGS, nothing copied
 *   quota-view-end the manifest destination starts inside its MEM cap and
 *                  ends past it -> AB_REFUSE_CAP, nothing copied
 *   below-view     the destination starts below the cap's view -> AB_REFUSE_CAP
 *   view-overrun   a cap whose view passes the end of its object is stale and
 *                  must not cover (the same rule cap_map_page uses)
 *   wrap-len       a 4096-page view stores LEN = 0; it must still cover
 *   no-write       a MEM cap without CAP_PERM_W must not cover
 *   extent-cap     the extent region is not a whole page, or too small ->
 *                  AB_REFUSE_ARGS
 *   extent-view-end the extent destination runs past its cap -> AB_REFUSE_CAP
 *   quota-store    a store whose persisted occupancy no longer fits the
 *                  partition's quota refuses with AB_REFUSE_QUOTA BEFORE a
 *                  byte is copied, and the entry keeps its identity and its
 *                  charged pages
 *
 * Usage: app_import_kernel_host_test <bundle>
 *   Prints one line per case:
 *     CASE <label> rc=<n> name=<AB_...> dest=<untouched|changed> log=<none|refused|staged>
 *     REPLY <label> manifest=<n> image=<n> extent=<n>   (accepts only)
 *     KLOG <label> <the refusal line the verb logged>
 *     FIXTURE manifest=<n> image=<n> extent=<n>
 *     STORE <label> charged=<n> base=<kept|lost>
 * Exit: 0 when the runner completed, 1 when it could not run a case,
 *       2 for an unusable invocation or a bundle the reader refuses.
 */
#include "app_import.h"
#include "app_bundle.h"
#include "boot_image.h"
#include "cap.h"
#include "env_storage.h"
#include "kernel_io.h"
#include "partition.h"
#include "process.h"
#include "storage_quota.h"

#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define CALLER_PID      100u
#define IMAGE_PAGES     64u
#define MANIFEST_PAGES  1u
#define EXTENT_PAGES    ENV_STORAGE_PAGES          /* 256 = one 1 MiB extent */
#define IMAGE_BYTES     (IMAGE_PAGES * 4096u)
#define MANIFEST_BYTES  4096u
#define EXTENT_BYTES    (EXTENT_PAGES * 4096u)
#define STORE_PARTITION PARTITION_SYSTEM
#define STORE_INDEX     7u                          /* init's app store index */
#define CANARY          0xA5u

/* The destinations the test offers the verb. Page-aligned like the real ones;
 * their addresses stand in for physical addresses, because the verb compares
 * numbers and never dereferences a cap's view itself. */
static uint8_t g_manifest_dst[MANIFEST_BYTES] __attribute__((aligned(4096)));
static uint8_t g_image_dst[IMAGE_BYTES] __attribute__((aligned(4096)));
static uint8_t g_extent_dst[EXTENT_BYTES] __attribute__((aligned(4096)));

/* The bundle bytes the verb re-reads (g_archive points at them). */
static uint8_t* g_archive;
static uint32_t g_archive_len;

static char   g_log[16384];
static size_t g_log_len;
static size_t g_log_cursor;   /* first byte of the current case's log */

/* ─── The kernel services the verb calls, stubbed ───────────────────────── */

void kernel_serial_printf(const char* fmt, ...) {
    size_t room;
    va_list ap;
    int n;

    if (g_log_len + 1 >= sizeof g_log) return;
    room = sizeof g_log - g_log_len;
    va_start(ap, fmt);
    n = vsnprintf(g_log + g_log_len, room, fmt, ap);
    va_end(ap);
    if (n > 0) {
        g_log_len += (size_t)n;
        if (g_log_len >= sizeof g_log) g_log_len = sizeof g_log - 1;
    }
}

/* storage_quota.c's listing helper prints a bare string; quiet here. */
void kernel_serial_print(const char* s) { (void)s; }

void cap_lock(struct CapSpinlock* l) { (void)l; }     /* one thread here */
void cap_unlock(struct CapSpinlock* l) { (void)l; }

uint32_t cap_current_pid(void) { return CALLER_PID; }

/* One caller table (index 1); every other pid has none, as for a process
 * whose table was never bound. */
int cap_table_index(uint32_t pid) { return pid == CALLER_PID ? 1 : -1; }

static struct ProcessDescriptor g_caller;

struct ProcessDescriptor* process_find_current(void) {
    g_caller.sidecar_authority = 1;   /* the E2 gate the verb checks first */
    g_caller.partition_id = PARTITION_SYSTEM;
    return &g_caller;
}

/* The archive is the bundle itself at offset 0: the capture's only job here
 * is to find the entry and remember the span. */
int boot_newc_find(const uint8_t* archive, uint32_t len, const char* name,
                   uint32_t* out_off, uint32_t* out_size) {
    (void)archive;
    if (strcmp(name, AB_APP_ENTRY) != 0) return -1;
    *out_off = 0;
    *out_size = len;
    return 0;
}

struct CapTable  cap_tables[CAP_TABLE_MAX];
struct CapObject cap_objects[CAP_OBJECT_MAX];

/* ─── The partition table the store's gates consult ──────────────────────── */
static uint32_t g_paused_partition = 0xFFFFFFFFu;

int partition_exists(uint32_t partition_id) {
    return partition_id == PARTITION_SYSTEM;
}
int partition_is_paused(uint32_t partition_id) {
    return partition_id == g_paused_partition;
}

/* ─── The NVMe layer: a RAM disk behind the real entry points ───────────── */
#define STUB_EXTENT_BAND_BYTES (ENV_STORAGE_MAX * ENV_STORAGE_EXTENT_BYTES)
static uint8_t es_disk[STUB_EXTENT_BAND_BYTES];
void* io_sq = (void*)1;   /* non-NULL: "the I/O queue exists" */
void* io_cq = (void*)1;

static int es_disk_ptr(uint64_t slba, uint8_t** out, uint64_t bytes) {
    uint64_t off = slba * 512ull;
    uint64_t base = ENV_STORAGE_DATA_LBA_BASE * 512ull;
    if (off < base) return 0;
    off -= base;
    if (off + bytes > (uint64_t)STUB_EXTENT_BAND_BYTES) return 0;
    *out = es_disk + off;
    return 1;
}

static int es_buf_aligned(const void* buf) {
    return ((uintptr_t)(const uint8_t*)buf & 4095u) == 0;
}

int nvme_read_sync(uint64_t slba, void* buf) {
    uint8_t* p;
    if (!es_buf_aligned(buf)) return 0xFC;
    if (!es_disk_ptr(slba, &p, 4096)) return 1;
    memcpy(buf, p, 4096);
    return 0;
}
int nvme_write_sync(uint64_t slba, const void* buf) {
    uint8_t* p;
    if (!es_buf_aligned(buf)) return 0xFC;
    if (!es_disk_ptr(slba, &p, 4096)) return 1;
    memcpy(p, buf, 4096);
    return 0;
}
int nvme_read_pages_sync(uint64_t slba, void* buf, uint32_t page_count) {
    uint8_t* p;
    if (page_count == 0) return 0;
    if (page_count > 32) return 1;          /* NVME_MAX_PAGES_PER_XFER */
    if (!es_buf_aligned(buf)) return 0xFC;
    if (!es_disk_ptr(slba, &p, (uint64_t)page_count * 4096ull)) return 1;
    memcpy(buf, p, (size_t)page_count * 4096u);
    return 0;
}
int nvme_write_pages_sync(uint64_t slba, const void* buf, uint32_t page_count) {
    uint8_t* p;
    if (page_count == 0) return 0;
    if (page_count > 32) return 1;
    if (!es_buf_aligned(buf)) return 0xFC;
    if (!es_disk_ptr(slba, &p, (uint64_t)page_count * 4096ull)) return 1;
    memcpy(p, buf, (size_t)page_count * 4096u);
    return 0;
}
int nvme_flush_sync(void) { return 0; }

/* The directory's writer: not this test's subject. */
void persist_env_storage(void) {}

/* ─── The world each case runs in ───────────────────────────────────────── */

static uint64_t mem_word(uint32_t obj, uint32_t off_pages, uint32_t len_pages,
                         uint32_t perms) {
    return ((uint64_t)CAP_TYPE_MEM << CAP_TYPE_SHIFT) |
           ((uint64_t)obj << CAP_OBJ_SHIFT) |
           ((uint64_t)perms << CAP_PERM_SHIFT) |
           ((uint64_t)(off_pages & CAP_OFF_MASK) << CAP_OFF_SHIFT) |
           ((uint64_t)(len_pages & CAP_LEN_MASK) << CAP_LEN_SHIFT);
}

/* Object 0 is the image region, object 1 the manifest buffer, object 2 the
 * storage region. `image_cap_pages` is what the caller's cap WORD says;
 * `image_npages` is what the object really is — the two differ in the cases
 * that test a stale or wrapped view. */
static void world(uint32_t image_npages, uint32_t image_cap_pages,
                  uint32_t image_perms) {
    memset(cap_tables, 0, sizeof cap_tables);
    memset(cap_objects, 0, sizeof cap_objects);

    cap_tables[1].pid = CALLER_PID;

    cap_objects[0].active = 1;
    cap_objects[0].kind = CAP_OBJ_KIND_MEM;
    cap_objects[0].phys_base = (uint64_t)(uintptr_t)g_image_dst;
    cap_objects[0].npages = image_npages;

    cap_objects[1].active = 1;
    cap_objects[1].kind = CAP_OBJ_KIND_MEM;
    cap_objects[1].phys_base = (uint64_t)(uintptr_t)g_manifest_dst;
    cap_objects[1].npages = MANIFEST_PAGES;

    cap_objects[2].active = 1;
    cap_objects[2].kind = CAP_OBJ_KIND_MEM;
    cap_objects[2].phys_base = (uint64_t)(uintptr_t)g_extent_dst;
    cap_objects[2].npages = EXTENT_PAGES;

    cap_tables[1].slots[0].word =
        mem_word(1, 0, MANIFEST_PAGES, CAP_PERM_R | CAP_PERM_W);
    cap_tables[1].slots[1].word = mem_word(0, 0, image_cap_pages, image_perms);
    cap_tables[1].slots[2].word =
        mem_word(2, 0, EXTENT_PAGES, CAP_PERM_R | CAP_PERM_W);
}

/* ─── One case ──────────────────────────────────────────────────────────── */

static int dirty(const uint8_t* p, size_t n) {
    for (size_t i = 0; i < n; i++)
        if (p[i] != CANARY) return 1;
    return 0;
}

struct Dest {
    uint64_t manifest_dst;
    uint32_t manifest_cap;
    uint64_t image_dst;
    uint32_t image_cap;
    uint64_t extent_dst;
    uint32_t extent_cap;
};

static void run_case(const char* label, const struct Dest* d) {
    struct SLSAppImportRequest req;
    const char* logged = "none";
    const char* name;
    uint64_t ret;
    int64_t v;

    memset(g_manifest_dst, CANARY, sizeof g_manifest_dst);
    memset(g_image_dst, CANARY, sizeof g_image_dst);
    memset(g_extent_dst, CANARY, sizeof g_extent_dst);
    g_log_cursor = g_log_len;

    memset(&req, 0, sizeof req);
    req.manifest_dst = d->manifest_dst;
    req.manifest_cap = d->manifest_cap;
    req.image_dst = d->image_dst;
    req.image_cap = d->image_cap;
    req.extent_dst = d->extent_dst;
    req.extent_cap = d->extent_cap;
    req.extent_index = STORE_INDEX;
    req.extent_partition = 0;   /* the caller's own */

    ret = sys_sls_app_import(&req);
    v = (int64_t)ret;
    name = v < 0 ? app_bundle_refusal_name((int)(-v)) : "AB_OK";

    if (strstr(g_log + g_log_cursor, "import refused")) logged = "refused";
    else if (strstr(g_log + g_log_cursor, "staged name=")) logged = "staged";

    /* An accept returns the reply, not a code: print that as `ok` and leave
     * the numbers to REPLY, so a case line reads the same way either way. */
    if (v < 0)
        printf("CASE %s rc=%lld name=%s", label, (long long)v, name);
    else
        printf("CASE %s rc=ok name=%s", label, name);
    printf(" dest=%s log=%s\n",
           (dirty(g_manifest_dst, sizeof g_manifest_dst) ||
            dirty(g_image_dst, sizeof g_image_dst) ||
            dirty(g_extent_dst, sizeof g_extent_dst)) ? "changed" : "untouched",
           logged);

    if (v >= 0) {
        printf("REPLY %s manifest=%llu image=%llu extent=%u\n", label,
               (unsigned long long)(ret >> 32),
               (unsigned long long)(uint32_t)ret,
               (unsigned)req.out_extent_len);
    } else {
        char* line = g_log + g_log_cursor;
        char* hit = strstr(line, "import refused");
        if (hit) {
            char* nl = strchr(hit, '\n');
            if (nl) *nl = 0;
            printf("KLOG %s %s\n", label, hit);
            if (nl) *nl = '\n';
        }
    }
}

static int read_file(const char* path) {
    FILE* f = fopen(path, "rb");
    long size;

    if (!f) return -1;
    if (fseek(f, 0, SEEK_END) != 0 || (size = ftell(f)) < 0) { fclose(f); return -1; }
    rewind(f);
    if (size <= 0 || (unsigned long)size > 0xFFFFFFFFu) { fclose(f); return -1; }
    g_archive = (uint8_t*)malloc((size_t)size);
    if (!g_archive) { fclose(f); return -1; }
    if (fread(g_archive, 1, (size_t)size, f) != (size_t)size) {
        free(g_archive);
        fclose(f);
        return -1;
    }
    fclose(f);
    g_archive_len = (uint32_t)size;
    return 0;
}

int main(int argc, char** argv) {
    struct AppBundleView view;
    uint8_t* bad;
    struct Dest d;
    uint64_t store_base;
    uint32_t charged;
    int rc;

    if (argc != 2) {
        fprintf(stderr, "usage: %s <bundle>\n", argv[0]);
        return 2;
    }
    if (read_file(argv[1]) != 0) {
        fprintf(stderr, "cannot read %s\n", argv[1]);
        return 2;
    }

    /* The fixture must be GOOD: a broken one would turn every case into the
     * same refusal and pass this gate for the wrong reason. */
    rc = app_bundle_read(g_archive, g_archive_len, &view);
    if (rc != AB_OK) {
        fprintf(stderr, "fixture: the reader refused it: %s\n",
                app_bundle_refusal_name(rc));
        return 2;
    }
    if (view.manifest_len == 0 || view.image_len == 0 || view.extent_len == 0 ||
        view.manifest_len > MANIFEST_BYTES || view.image_len > IMAGE_BYTES ||
        view.extent_len > EXTENT_BYTES) {
        fprintf(stderr, "fixture: split %u+%u+%u does not fit this test\n",
                view.manifest_len, view.image_len, view.extent_len);
        return 2;
    }
    printf("FIXTURE manifest=%u image=%u extent=%u\n",
           view.manifest_len, view.image_len, view.extent_len);

    if (!app_bundle_boot_capture(g_archive, g_archive_len)) {
        fprintf(stderr, "fixture: the capture did not bind %s\n", AB_APP_ENTRY);
        return 2;
    }

    d.manifest_dst = (uint64_t)(uintptr_t)g_manifest_dst;
    d.manifest_cap = MANIFEST_BYTES;
    d.image_dst = (uint64_t)(uintptr_t)g_image_dst;
    d.image_cap = IMAGE_BYTES;
    d.extent_dst = (uint64_t)(uintptr_t)g_extent_dst;
    d.extent_cap = EXTENT_BYTES;

    /* The accepting shape: all three destinations inside a W cap, and a store
     * the partition can pay for. */
    world(IMAGE_PAGES, IMAGE_PAGES, CAP_PERM_R | CAP_PERM_W);
    run_case("covered", &d);

    /* A bad digest: flip the first byte of the name, which the identity
     * digest covers. The parts are intact, so only the digest can refuse. */
    bad = (uint8_t*)malloc(g_archive_len);
    if (!bad) return 1;
    memcpy(bad, g_archive, g_archive_len);
    bad[AB_OFF_NAME] ^= 0xFF;
    if (!app_bundle_boot_capture(bad, g_archive_len)) return 1;
    world(IMAGE_PAGES, IMAGE_PAGES, CAP_PERM_R | CAP_PERM_W);
    run_case("bad-digest", &d);
    if (!app_bundle_boot_capture(g_archive, g_archive_len)) return 1;
    free(bad);

    /* Over quota, first way: the caller says the buffer is a byte too small.
     * Refused before any cap is consulted. */
    world(IMAGE_PAGES, IMAGE_PAGES, CAP_PERM_R | CAP_PERM_W);
    d.manifest_cap = view.manifest_len - 1;
    run_case("quota-capacity", &d);
    d.manifest_cap = MANIFEST_BYTES;

    /* Over quota, second way: the destination starts inside its MEM cap and
     * ends past the cap's view. This is the case the cap gate exists for —
     * the range is only partly the caller's. */
    world(IMAGE_PAGES, IMAGE_PAGES, CAP_PERM_R | CAP_PERM_W);
    d.manifest_dst += MANIFEST_BYTES - 128;
    run_case("quota-view-end", &d);
    d.manifest_dst = (uint64_t)(uintptr_t)g_manifest_dst;

    /* Below the view: inside no cap, though the range is short. */
    world(IMAGE_PAGES, IMAGE_PAGES, CAP_PERM_R | CAP_PERM_W);
    d.manifest_dst -= 128;
    run_case("below-view", &d);
    d.manifest_dst = (uint64_t)(uintptr_t)g_manifest_dst;

    /* A cap whose view runs past its object is stale: skipped, like
     * cap_map_page skips it, so it cannot cover anything. */
    world(IMAGE_PAGES, IMAGE_PAGES * 2, CAP_PERM_R | CAP_PERM_W);
    run_case("view-overrun", &d);

    /* 4096 pages store as LEN = 0 (the field is 12 bits). That must read as
     * the whole view, or init's own 16 MiB budget cap would cover nothing. */
    world(4096, 0, CAP_PERM_R | CAP_PERM_W);
    run_case("wrap-len", &d);

    /* Write right is required: a read-only MEM cap covers no destination. */
    world(IMAGE_PAGES, IMAGE_PAGES, CAP_PERM_R);
    run_case("no-write", &d);

    /* The extent region is not a whole number of pages: a request that cannot
     * describe a store is a bad argument, refused before any attach. */
    world(IMAGE_PAGES, IMAGE_PAGES, CAP_PERM_R | CAP_PERM_W);
    d.extent_cap = EXTENT_BYTES - 1;
    run_case("extent-cap", &d);

    /* The extent destination starts inside its cap and ends past it. */
    d.extent_cap = EXTENT_BYTES;
    d.extent_dst = (uint64_t)(uintptr_t)g_extent_dst + EXTENT_BYTES - 128;
    run_case("extent-view-end", &d);
    d.extent_dst = (uint64_t)(uintptr_t)g_extent_dst;

    /* Over quota, the store's way. The `covered` case attached a store and
     * copied the extent; persist those bytes so the store holds 1 charged
     * page. Then the partition's quota drops to 1 page and the boot boundary
     * (env_storage_boot_reset) is crossed, as a reboot would: the next attach
     * must RE-CHARGE the occupancy and find the quota already met.
     *
     * This is the tooth A1c exists for: the refusal comes from the attach,
     * which runs before the first copy, so all three destinations still hold
     * the canary and the store keeps its identity and charged pages. */
    if (env_storage_write((uint64_t)(uintptr_t)g_extent_dst, 0,
                          view.extent_len) != ENV_STORAGE_OK) {
        fprintf(stderr, "store: the covered import left no store to charge\n");
        return 1;
    }
    store_base = 0;
    charged = 0;
    for (uint32_t i = 0; i < ENV_STORAGE_MAX; i++) {
        if ((env_storage_table[i].flags & ENV_STORAGE_F_VALID) &&
            env_storage_table[i].partition_id == STORE_PARTITION &&
            env_storage_table[i].index == STORE_INDEX) {
            store_base = env_storage_table[i].region_base;
            charged = env_storage_table[i].charged_pages;
        }
    }
    if (store_base == 0) {
        fprintf(stderr, "store: the covered import did not attach a store\n");
        return 1;
    }
    storage_set_page_quota(STORE_PARTITION, charged);   /* met by occupancy */
    env_storage_boot_reset();                           /* cross a reboot    */

    world(IMAGE_PAGES, IMAGE_PAGES, CAP_PERM_R | CAP_PERM_W);
    run_case("quota-store", &d);

    printf("STORE quota-store charged=%u base=%s\n",
           charged,
           store_base == env_storage_table[0].region_base ? "kept" : "lost");

    storage_set_page_quota(STORE_PARTITION, 0);          /* unlimited again   */
    return 0;
}
