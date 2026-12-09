/*
 * app_import_kernel_host_test.c — the runner for the A1b import verb's HOST
 * gate (tests/app_import_kernel_check.sh).
 *
 * ─── Why a host gate, when the boot gate already runs the verb ────────────
 * tests/app_bundle_import_check.sh boots the ISO as it ships, so it can only
 * exercise the refusals init happens to ask for: an uncovered address. The
 * other two refusals need bytes or placements the boot does not have:
 *
 *   * a BAD DIGEST needs a bundle that fails verification, and the initrd
 *     carries one bundle that must keep working;
 *   * an OVER-QUOTA destination needs a destination that starts inside a MEM
 *     cap and ends past it — init's real destinations are sized to fit, and
 *     a probe like that on a live boot would be a second door to nothing.
 *
 * Both are decisions about bytes and ranges, so they are tested here: the
 * runner is linked against the REAL kernel/app_import.c and kernel/app_bundle.c
 * (nothing is reimplemented), and only the kernel services the verb touches
 * are stubbed — the serial writer, the caller's identity, the cap table and
 * the newc lookup. The cap table is DATA the test installs, so every case
 * below is a placement the test chose and a decision the verb made.
 *
 * ─── Cases, and what each one pins ────────────────────────────────────────
 *   covered        both parts copied, reply = (manifest_len << 32) | image_len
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
 *
 * Usage: app_import_kernel_host_test <bundle>
 *   Prints one line per case:
 *     CASE <label> rc=<n> name=<AB_...> dest=<untouched|changed> log=<none|refused|staged>
 *     REPLY <label> manifest=<n> image=<n>          (accepts only)
 *     KLOG <label> <the refusal line the verb logged>
 * Exit: 0 when the runner completed, 1 when it could not run a case,
 *       2 for an unusable invocation or a bundle the reader refuses.
 */
#include "app_import.h"
#include "app_bundle.h"
#include "boot_image.h"
#include "cap.h"
#include "kernel_io.h"
#include "process.h"

#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define CALLER_PID      100u
#define IMAGE_PAGES     64u
#define MANIFEST_PAGES  1u
#define IMAGE_BYTES     (IMAGE_PAGES * 4096u)
#define MANIFEST_BYTES  4096u
#define CANARY          0xA5u

/* The destinations the test offers the verb. Page-aligned like the real ones;
 * their addresses stand in for physical addresses, because the verb compares
 * numbers and never dereferences a cap's view itself. */
static uint8_t g_manifest_dst[MANIFEST_BYTES] __attribute__((aligned(4096)));
static uint8_t g_image_dst[IMAGE_BYTES] __attribute__((aligned(4096)));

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

void cap_lock(struct CapSpinlock* l) { (void)l; }     /* one thread here */
void cap_unlock(struct CapSpinlock* l) { (void)l; }

uint32_t cap_current_pid(void) { return CALLER_PID; }

/* One caller table (index 1); every other pid has none, as for a process
 * whose table was never bound. */
int cap_table_index(uint32_t pid) { return pid == CALLER_PID ? 1 : -1; }

static struct ProcessDescriptor g_caller;

struct ProcessDescriptor* process_find_current(void) {
    g_caller.sidecar_authority = 1;   /* the E2 gate the verb checks first */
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

/* ─── The world each case runs in ───────────────────────────────────────── */

static uint64_t mem_word(uint32_t obj, uint32_t off_pages, uint32_t len_pages,
                         uint32_t perms) {
    return ((uint64_t)CAP_TYPE_MEM << CAP_TYPE_SHIFT) |
           ((uint64_t)obj << CAP_OBJ_SHIFT) |
           ((uint64_t)perms << CAP_PERM_SHIFT) |
           ((uint64_t)(off_pages & CAP_OFF_MASK) << CAP_OFF_SHIFT) |
           ((uint64_t)(len_pages & CAP_LEN_MASK) << CAP_LEN_SHIFT);
}

/* Object 0 is the image region, object 1 the manifest buffer. `image_cap_pages`
 * is what the caller's cap WORD says; `image_npages` is what the object really
 * is — the two differ in the cases that test a stale or wrapped view. */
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

    cap_tables[1].slots[0].word =
        mem_word(1, 0, MANIFEST_PAGES, CAP_PERM_R | CAP_PERM_W);
    cap_tables[1].slots[1].word = mem_word(0, 0, image_cap_pages, image_perms);
}

/* ─── One case ──────────────────────────────────────────────────────────── */

static int dirty(const uint8_t* p, size_t n) {
    for (size_t i = 0; i < n; i++)
        if (p[i] != CANARY) return 1;
    return 0;
}

static void run_case(const char* label, uint64_t manifest_dst,
                     uint32_t manifest_cap, uint64_t image_dst,
                     uint32_t image_cap) {
    struct SLSAppImportRequest req;
    const char* logged = "none";
    const char* name;
    uint64_t ret;
    int64_t v;

    memset(g_manifest_dst, CANARY, sizeof g_manifest_dst);
    memset(g_image_dst, CANARY, sizeof g_image_dst);
    g_log_cursor = g_log_len;

    memset(&req, 0, sizeof req);
    req.manifest_dst = manifest_dst;
    req.manifest_cap = manifest_cap;
    req.image_dst = image_dst;
    req.image_cap = image_cap;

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
            dirty(g_image_dst, sizeof g_image_dst)) ? "changed" : "untouched",
           logged);

    if (v >= 0) {
        printf("REPLY %s manifest=%llu image=%llu\n", label,
               (unsigned long long)(ret >> 32),
               (unsigned long long)(uint32_t)ret);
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
    uint64_t m_dst, i_dst;
    uint32_t m_cap, i_cap;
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
    if (view.manifest_len == 0 || view.image_len == 0 ||
        view.manifest_len > MANIFEST_BYTES || view.image_len > IMAGE_BYTES) {
        fprintf(stderr, "fixture: split %u+%u does not fit this test\n",
                view.manifest_len, view.image_len);
        return 2;
    }
    printf("FIXTURE manifest=%u image=%u\n", view.manifest_len, view.image_len);

    if (!app_bundle_boot_capture(g_archive, g_archive_len)) {
        fprintf(stderr, "fixture: the capture did not bind %s\n", AB_APP_ENTRY);
        return 2;
    }

    m_dst = (uint64_t)(uintptr_t)g_manifest_dst;
    i_dst = (uint64_t)(uintptr_t)g_image_dst;
    m_cap = MANIFEST_BYTES;
    i_cap = IMAGE_BYTES;

    /* The accepting shape: both destinations inside a W cap. */
    world(IMAGE_PAGES, IMAGE_PAGES, CAP_PERM_R | CAP_PERM_W);
    run_case("covered", m_dst, m_cap, i_dst, i_cap);

    /* A bad digest: flip the first byte of the name, which the identity
     * digest covers. The parts are intact, so only the digest can refuse. */
    bad = (uint8_t*)malloc(g_archive_len);
    if (!bad) return 1;
    memcpy(bad, g_archive, g_archive_len);
    bad[AB_OFF_NAME] ^= 0xFF;
    if (!app_bundle_boot_capture(bad, g_archive_len)) return 1;
    world(IMAGE_PAGES, IMAGE_PAGES, CAP_PERM_R | CAP_PERM_W);
    run_case("bad-digest", m_dst, m_cap, i_dst, i_cap);
    if (!app_bundle_boot_capture(g_archive, g_archive_len)) return 1;
    free(bad);

    /* Over quota, first way: the caller says the buffer is a byte too small.
     * Refused before any cap is consulted. */
    world(IMAGE_PAGES, IMAGE_PAGES, CAP_PERM_R | CAP_PERM_W);
    run_case("quota-capacity", m_dst, view.manifest_len - 1, i_dst, i_cap);

    /* Over quota, second way: the destination starts inside its MEM cap and
     * ends past the cap's view. This is the case the cap gate exists for —
     * the range is only partly the caller's. */
    world(IMAGE_PAGES, IMAGE_PAGES, CAP_PERM_R | CAP_PERM_W);
    run_case("quota-view-end", m_dst + MANIFEST_BYTES - 128, m_cap, i_dst, i_cap);

    /* Below the view: inside no cap, though the range is short. */
    world(IMAGE_PAGES, IMAGE_PAGES, CAP_PERM_R | CAP_PERM_W);
    run_case("below-view", m_dst - 128, m_cap, i_dst, i_cap);

    /* A cap whose view runs past its object is stale: skipped, like
     * cap_map_page skips it, so it cannot cover anything. */
    world(IMAGE_PAGES, IMAGE_PAGES * 2, CAP_PERM_R | CAP_PERM_W);
    run_case("view-overrun", m_dst, m_cap, i_dst, i_cap);

    /* 4096 pages store as LEN = 0 (the field is 12 bits). That must read as
     * the whole view, or init's own 16 MiB budget cap would cover nothing. */
    world(4096, 0, CAP_PERM_R | CAP_PERM_W);
    run_case("wrap-len", m_dst, m_cap, i_dst, i_cap);

    /* Write right is required: a read-only MEM cap covers no destination. */
    world(IMAGE_PAGES, IMAGE_PAGES, CAP_PERM_R);
    run_case("no-write", m_dst, m_cap, i_dst, i_cap);

    return 0;
}
