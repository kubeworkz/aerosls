/*
 * env_catalog_persist_host_test.c — the install verb's durability, proved
 * through the REAL writer and the REAL restore, on a fake NVMe.
 *
 * Why this exists: tests/env_catalog_host_test.c pins the install arm's
 * ORDER by counting a stub of persist_catalog(). That is a claim about the
 * call site, not about the disk -- the stub writes nothing, so it cannot
 * tell a real snapshot from a write that silently did nothing. kernel/
 * persist.c starts persist_catalog() with `if (!io_sq || !io_cq) return;`,
 * which is exactly the shape of a write that answers OK and leaves the row
 * in RAM only. This file closes that gap without a cluster run.
 *
 * Both halves are the real, unmodified kernel:
 *   - kernel/env_catalog.c, driven through the real cap.c channel plumbing
 *     and the real env_catalog_service_tick(), with one CAT_APP_INSTALL
 *     frame -- the same wire frame tests/env_catalog_host_test.c sends;
 *   - kernel/persist.c, writing into an LBA-indexed frame store instead of
 *     NVMe (the same fake tests/persist_defer_host_test.c uses).
 *
 * What is required:
 *   1. after the install, the row is readable BACK FROM LBA 1032
 *      (PERSIST_CAT_ENT_LBA) -- name, type, partition, owner, pages -- and
 *      the header at LBA 1024 carries PERSIST_MAGIC_CAT and the new count;
 *   2. with object_catalog[] and its count zeroed, the real
 *      persist_restore_all() loads the row back out of those frames;
 *   3. CONTROLS that show the test is reading the disk, not the warm array:
 *      (a) renaming the entry in RAM does not change the bytes on disk, and
 *      (b) wiping only the catalog's frames and restoring again leaves the
 *          name absent, because nothing in RAM is left to "restore" from.
 *
 * What this does NOT cover, and says so rather than implying otherwise: a
 * power cut (the fake store is synchronous and non-volatile), the real
 * NVMe controller's PRP handling, and restore on hardware. The live arm in
 * tests/env_catalog_live_check.sh remains the only check for those.
 *
 * Build and run:
 *   gcc -no-pie -Wall -Wextra -std=c11 -I . -I kernel -I net -I arch/x86 \
 *       -I drivers -include tests/kernel_io_panic_port.h \
 *       -o /tmp/env_catalog_persist_host_test \
 *       tests/env_catalog_persist_host_test.c \
 *       kernel/cap.c kernel/env_catalog.c kernel/kernel_io.c \
 *       kernel/console.c kernel/linux_abi.c kernel/elf64_load.c \
 *       kernel/entropy.c kernel/sha256.c kernel/sql_parser.c \
 *       kernel/predicate.c kernel/persist.c kernel/env_ckpt.c \
 *       kernel/checkpoint_delta.c kernel/view.c kernel/partition.c \
 *       kernel/env_storage.c kernel/storage_quota.c \
 *           tests/e7_group_stubs.c
 *   /tmp/env_catalog_persist_host_test
 */
#include "kernel/object_catalog.h"
#include "tests/payload_host_stubs.h"  /* persist.c calls env_payload_* */
#include "kernel/loader.h"
#include "kernel/partition.h"
#include "kernel/rowstore.h"
#include "kernel/row_index.h"
#include "kernel/row_constraint.h"
#include "kernel/row_journal.h"
#include "kernel/vecstore.h"
#include "kernel/vec_index.h"
#include "kernel/tenant.h"
#include "kernel/database.h"
#include "kernel/persist.h"
#include "kernel/service_registry.h"
#include "kernel/workload.h"
#include "kernel/cap.h"
#include "kernel/env_catalog.h"
#include "kernel/kernel_io.h"
#include "kernel/sql_exec.h"
#include "kernel/sql_parser.h"
#include "kernel/cursor.h"
#include "../user/permissions.h"
#include "tests/process_host_stubs.h"
#include "tests/env_ckpt_host_stubs.h"
#include <stdio.h>
#include <string.h>
#include <stdint.h>
#include <stdlib.h>

static int checks_passed = 0;
static int checks_failed = 0;
#define CHECK(cond, msg) do { \
    if (cond) { checks_passed++; printf("ok:   %s\n", msg); } \
    else      { checks_failed++; printf("FAIL: %s\n", msg); } \
} while (0)

/* ─── Real arrays persist.c reads and writes ───────────────────────────────
 * The catalog pair is the subject: the install arm writes object_catalog[]
 * and this test inspects what persist_catalog() put on "disk". The rest are
 * real, zero-initialised storage that persist_restore_all() walks over; no
 * clause asserts on them. Same set tests/persist_defer_host_test.c defines
 * for the identical reason. */
struct SLSObjectEntry  object_catalog[CATALOG_MAX_OBJECTS];
struct SLSRoleEntry    role_table[ROLE_TABLE_MAX];
uint32_t               object_catalog_count = 0;
struct SLSObjectRecord object_records[CATALOG_MAX_OBJECTS];
struct SLSObjectSchema object_schemas[CATALOG_MAX_OBJECTS];
struct ServiceBinary   service_binaries[MAX_SERVICE_BINARIES];
struct SLSTenantEntry  tenants[TENANT_MAX];
uint32_t               tenant_next_id = 1;
struct SLSDatabaseEntry    databases[DATABASE_MAX];
struct SLSDatabaseGrant    database_grants[DATABASE_GRANT_MAX];
uint32_t                   database_next_id = 1;
uint32_t                   database_grant_count = 0;
struct SLSWorkloadEntry workloads[WORKLOAD_MAX];
struct SLSServiceEntry  services_registry[SERVICE_MAX];

/* The relational, index and journal arrays persist.c snapshots. Real
 * zero-initialised storage, exactly as tests/persist_defer_host_test.c has
 * them: the restore blocks find no header for each and no-op before they
 * touch these. */
struct RowTableHeader table_headers[ROWSTORE_MAX_TABLES];
uint32_t              rowstore_next_free_page_id = 0;
uint32_t              rowstore_partition_cursor[PARTITION_MAX] = {0};
struct RowConstraintDef row_constraints[ROW_CONSTRAINT_MAX];
uint32_t                row_constraint_count = 0;
struct RowIndex          row_indexes[ROW_INDEX_MAX];
struct RowJournalEntry      row_journal_buffer[ROW_JOURNAL_MAX_ENTRIES];
uint32_t                    row_journal_entry_count = 0;
struct RowJournalAttachment row_journal_attachments[ROW_JOURNAL_MAX_ATTACHMENTS];
uint32_t                    row_journal_attachment_count = 0;
struct VecCollectionHeader vector_collections[VECSTORE_MAX_COLLECTIONS];
uint32_t                   vecstore_next_free_page_id = 0;
uint32_t                   vecstore_partition_cursor[PARTITION_MAX] = {0};
struct VecIndex            vec_indexes[VEC_INDEX_MAX];

/* ─── Restore-time hooks persist.c calls ───────────────────────────────────
 * All FAITHFUL no-ops for this test's state: no row store, no schemas, no
 * indexes, no capabilities and no services exist here, so each real function
 * would find nothing to rebuild and answer the same. */
void catalog_after_restore(void) { }
void mvcc_bootstrap_from_rowstore(void) { }
int row_index_create(uint32_t u, const char* a, const char* b, const char* c) {
    (void)u; (void)a; (void)b; (void)c; return 1;
}
int vec_index_create(uint32_t u, const char* a, const char* b, VecMetric m) {
    (void)u; (void)a; (void)b; (void)m; return 1;
}
uint32_t vecstore_collection_scan(uint32_t u, const char* n, VecScanCb cb, void* ctx) {
    (void)u; (void)n; (void)cb; (void)ctx; return 0;
}
void vec_index_notify_insert(uint32_t u, const char* n, struct VecId id,
                             uint64_t eid, const struct VecValues* v) {
    (void)u; (void)n; (void)id; (void)eid; (void)v;
}

/* The installer reads a role off the uid. Same answer the real
 * object_catalog.c gives: kernel, then the default application user. */
SLSRole catalog_get_role(uint32_t uid) {
    return uid == 0 ? ROLE_SYSTEM_KERNEL : ROLE_APP_USER;
}

/* kernel/partition.c's migration neighbours. This test migrates nothing. */
uint32_t service_unregister_partition(uint32_t p) { (void)p; return 0; }
uint32_t simi_ctx_migrate_send_partition(uint32_t p, uint32_t d) { (void)p; (void)d; return 0; }
int stream_relocate_partition(uint32_t p, uint32_t d) { (void)p; (void)d; return 0; }
int stream_count_for_partition(uint32_t p) { (void)p; return 0; }
int stream_migrate_send_partition(uint32_t p, uint32_t d) { (void)p; (void)d; return 0; }
uint32_t cluster_local_node_id(void) { return 0; }
uint32_t cluster_leader_id(void) { return 0; }
uint32_t process_kill_partition(uint32_t p) { (void)p; return 0; }
uint32_t catalog_vfree_partition(uint32_t p) { (void)p; return 0; }
uint32_t partition_reclaim_all_frames(uint32_t p) { (void)p; return 0; }
int partition_lease_step_down(uint32_t p) { (void)p; return 1; }
void dspp_partition_announce(uint32_t p, const char* n, uint32_t o) { (void)p; (void)n; (void)o; }
void dspp_partition_withdraw(uint32_t p) { (void)p; }
void dspp_partition_ownedset_send(uint32_t g, const uint32_t* ids, uint32_t c) { (void)g; (void)ids; (void)c; }
int env_migrate_partition(uint32_t p, uint32_t d, int op,
                          uint32_t* exp, uint32_t* moved) {
    (void)p; (void)d; (void)op;
    if (exp) *exp = 0;
    if (moved) *moved = 0;
    return 0;
}
/* kernel/partition.c's migration gate, called around the blocked phase.
 * This test never migrates; no peer exists to latch, so the real functions
 * would set and clear an empty gate. */
void env_migrate_intent_begin(void) { }
void env_migrate_intent_end(void) { }

/* kernel/process.c's cooperative yield, called by kernel_io.c's read_line().
 * Same stub tests/env_catalog_host_test.c uses. */
void kernel_yield_to_ring3(uint32_t budget_ticks) { (void)budget_ticks; }

/* The policy gate CAT_QUERY runs before it executes anything. This test
 * sends no query, so the permissive answer object_catalog.c gives for a
 * caller that holds the named object is faithful here. */
int catalog_check_access(uint32_t uid, const char* obj_name, uint32_t perm) {
    (void)uid; (void)obj_name; (void)perm;
    return 1;
}

/* ─── cap.c link stubs (the same set tests/env_catalog_host_test.c uses) ─── */
char _kernel_image_end[1];

struct ProcessDescriptor proc_table[PROC_MAX];
uint32_t proc_count = 0;

uint32_t alloc_pid(void) {
    uint32_t best = 0;
    for (int i = 0; i < PROC_MAX; i++)
        if (proc_table[i].active && proc_table[i].pid > best)
            best = proc_table[i].pid;
    return best + 1;
}

uint64_t alloc_proc_syscall_stack(uint32_t partition_id) {
    (void)partition_id;
    return 0x400000007000ULL;
}

uint64_t frame_pool_reserve_contiguous(uint64_t nframes, uint64_t align_frames) {
    (void)align_frames;
    static uint8_t* arena;
    if (!arena) {
        uint8_t* raw = malloc((size_t)nframes * 4096u + 4096);
        if (!raw) return 0;
        arena = (uint8_t*)(((uintptr_t)raw + 4095u) & ~(uintptr_t)4095u);
        memset(arena, 0, (size_t)nframes * 4096u);
    }
    return (uint64_t)(uintptr_t)arena;
}

void* allocate_physical_ram_frame_for_partition(uint32_t partition_id) {
    (void)partition_id;
    uint8_t* raw = malloc(8192);
    if (!raw) return 0;
    return (void*)(((uintptr_t)raw + 4095u) & ~(uintptr_t)4095u);
}

uint64_t allocate_contiguous_frames_for_partition(uint32_t partition_id,
                                                  uint64_t nframes,
                                                  uint64_t align_frames) {
    (void)partition_id; (void)nframes; (void)align_frames;
    return 0;
}

int free_contiguous_frames_for_partition(uint64_t base_addr, uint64_t nframes,
                                         uint32_t partition_id) {
    (void)base_addr; (void)nframes; (void)partition_id;
    return 0;
}

uint64_t user_clone_page_table(void) { return 0; }
void user_map_page(uint64_t* pml4, uint64_t vaddr, uint64_t paddr, uint64_t flags) {
    (void)pml4; (void)vaddr; (void)paddr; (void)flags;
}
int user_map_identity(uint64_t* pml4, uint64_t phys, uint32_t npages, uint64_t flags) {
    (void)pml4; (void)phys; (void)npages; (void)flags;
    return 0;
}

/* ─── kernel_io.c / console.c link stubs ──────────────────────────────────
 * kernel_io.c supplies kernel_serial_print()/kernel_serial_printf() itself;
 * what is missing on the host is the screen and the SMP tick. */
int  vga_is_ready(void)        { return 0; }
void vga_putchar(char c)       { (void)c; }
void vga_init(void)            { }
void vga_clear(void)           { }
void vga_print(const char *s)  { (void)s; }
int  smp_cpu_id(void)          { return 0; }
int  smp_cpu_count(void)       { return 1; }
void smp_uniprocessor_tick(void) { }

/* The force-included tests/kernel_io_panic_port.h redirects the kernel's
 * port I/O here. Nothing in this test reads a serial byte, but
 * kernel_serial_print() WAITS for the transmitter-empty bit (line status,
 * offset 5) before every character -- an inb that always answered 0 would
 * spin forever. Report the bit set, the answer real hardware gives an idle
 * UART, exactly as tests/env_catalog_host_test.c does. */
void    kio_test_outb(uint16_t port, uint8_t val) { (void)port; (void)val; }
uint8_t kio_test_inb(uint16_t port) {
    return (port == SERIAL_COM1_BASE + 5) ? 0x20 : 0;
}

/* ─── the SQL engine, unused but linked ───────────────────────────────────
 * env_catalog.c and predicate.c reference these. This test sends no
 * CAT_QUERY: a statement never reaches here. Refusing is the honest answer
 * for an engine this test does not provide. */
int sql_execute(uint32_t uid, const char* sql, struct SqlResult* out) {
    (void)uid; (void)sql;
    memset(out, 0, sizeof *out);
    out->error = SQL_ERR_INTERNAL;
    return 1;
}
uint32_t cursor_fetch_rows(uint32_t cursor_id, uint32_t max_rows,
                           RowScanCb cb, void* ctx) {
    (void)cursor_id; (void)max_rows; (void)cb; (void)ctx;
    return 0;
}
int cursor_close(uint32_t cursor_id) { (void)cursor_id; return 1; }
uint32_t rowstore_table_scan(uint32_t uid, const char* table, RowScanCb cb, void* ctx) {
    (void)uid; (void)table; (void)cb; (void)ctx;
    return 0;
}

/* ─── Fake NVMe: an LBA-indexed 4 KiB frame store ─────────────────────────
 * Same shape as tests/persist_defer_host_test.c's. io_sq/io_cq are non-NULL
 * so persist.c's "is NVMe up" guard passes -- that guard is the hazard this
 * test exists to see through: with it failing, persist_catalog() writes
 * nothing and returns without an error. */
#define FAKE_NVME_MAX_FRAMES 1024
static struct { uint64_t lba; uint8_t data[4096]; int used; } g_disk[FAKE_NVME_MAX_FRAMES];

void* io_sq = (void*)1;
void* io_cq = (void*)1;

static int disk_slot(uint64_t lba, int create) {
    for (int i = 0; i < FAKE_NVME_MAX_FRAMES; i++)
        if (g_disk[i].used && g_disk[i].lba == lba) return i;
    if (!create) return -1;
    for (int i = 0; i < FAKE_NVME_MAX_FRAMES; i++)
        if (!g_disk[i].used) { g_disk[i].used = 1; g_disk[i].lba = lba; return i; }
    return -1;
}

int nvme_write_sync(uint64_t lba, const void* buf) {
    int s = disk_slot(lba, 1);
    if (s < 0) return 1;
    memcpy(g_disk[s].data, buf, 4096);
    return 0;
}
int nvme_read_sync(uint64_t lba, void* buf) {
    int s = disk_slot(lba, 0);
    if (s < 0) return 1;
    memcpy(buf, g_disk[s].data, 4096);
    return 0;
}
int nvme_write_pages_sync(uint64_t slba, const void* buf, uint32_t pages) {
    if (pages > 32) return 1;
    for (uint32_t i = 0; i < pages; i++)
        if (nvme_write_sync(slba + (uint64_t)i * 8,
                            (const uint8_t*)buf + (size_t)i * 4096) != 0)
            return 1;
    return 0;
}
int nvme_read_pages_sync(uint64_t slba, void* buf, uint32_t pages) {
    if (pages > 32) return 1;
    for (uint32_t i = 0; i < pages; i++)
        if (nvme_read_sync(slba + (uint64_t)i * 8,
                           (uint8_t*)buf + (size_t)i * 4096) != 0)
            return 1;
    return 0;
}
int nvme_flush_sync(void) { return 0; }

static void disk_reset(void) {
    memset(g_disk, 0, sizeof g_disk);
    /* A wiped disk is an out-of-band change to a shadowed region; persist.h
     * requires this call before the shadow may be trusted again. */
    persist_shadow_invalidate();
}

/* Read `len` bytes starting `off` bytes into the region that begins at
 * `base_lba`. Returns 0 if any frame it needs was never written -- the
 * "nothing was persisted" answer, said explicitly rather than as zeroes. */
static int disk_read(uint64_t base_lba, uint32_t off, void* dst, uint32_t len) {
    uint8_t* out = (uint8_t*)dst;
    while (len > 0) {
        uint64_t lba = base_lba + (uint64_t)(off / 4096u) * 8u;
        uint32_t within = off % 4096u;
        int s = disk_slot(lba, 0);
        if (s < 0) return 0;
        uint32_t chunk = 4096u - within;
        if (chunk > len) chunk = len;
        memcpy(out, g_disk[s].data + within, chunk);
        out += chunk; off += chunk; len -= chunk;
    }
    return 1;
}

/* ─── the catalog channel: the real cap.c mint and the real service tick ───
 * Identical in shape to tests/env_catalog_host_test.c's fixture: one sidecar
 * endpoint pair, a request posted on it, env_catalog_service_tick() to drain
 * it (the kernel's microkernel_service_poll does exactly this). */
struct Pair { uint16_t krd, kw, frd, fwr; uint32_t far_pid; };

static int mint_pair(struct Pair* p, uint32_t far_pid) {
    p->far_pid = far_pid;
    return cap_chan_create(0, far_pid, &p->krd, &p->kw, &p->frd, &p->fwr);
}
static int far_send(const struct Pair* p, const void* b, uint32_t n, uint32_t tag) {
    return cap_send_msg(p->far_pid, p->fwr, b, n, 0, 0, tag, 0);
}
static int far_recv(const struct Pair* p, char* out, size_t cap) {
    env_catalog_service_tick();
    uint32_t plen = 0, tag = 0, flags = 0;
    uint16_t nc = 0;
    int r = cap_recv_msg(p->far_pid, p->frd, (uint8_t*)out, (uint32_t)cap,
                         &plen, 0, 0, &nc, &tag, &flags);
    if (r != 0) return -1;
    out[plen < cap ? plen : cap - 1] = '\0';
    return (int)plen;
}

/* A CAT_APP_INSTALL request: {name_len u8, type u8, size_pages u16, name[]}.
 * The same frame shape tests/env_catalog_host_test.c sends and the wire
 * header documents -- no partition, no uid, no role. */
static uint32_t install_req(uint8_t* f, const char* name, uint16_t pages) {
    static const uint8_t magic[8] = { 'A','E','R','O','S','C','T',1 };
    memset(f, 0, 64);
    for (int i = 0; i < 8; i++) f[i] = magic[i];
    f[8] = 1; f[9] = 0;
    f[10] = 6; f[11] = 0;              /* CAT_APP_INSTALL */
    uint32_t nl = (uint32_t)strlen(name);
    f[16] = (uint8_t)nl;
    f[17] = (uint8_t)OBJ_TYPE_PROGRAM;
    f[18] = (uint8_t)(pages & 0xFFu);
    f[19] = (uint8_t)(pages >> 8);
    for (uint32_t i = 0; i < nl; i++) f[20 + i] = (uint8_t)name[i];
    return 20 + nl;
}

static uint16_t reply_u16(const char* r, uint32_t off) {
    return (uint16_t)((uint8_t)r[off] | ((uint16_t)(uint8_t)r[off + 1] << 8));
}
static uint32_t reply_u32(const char* r, uint32_t off) {
    return (uint32_t)(uint8_t)r[off] | ((uint32_t)(uint8_t)r[off + 1] << 8)
         | ((uint32_t)(uint8_t)r[off + 2] << 16)
         | ((uint32_t)(uint8_t)r[off + 3] << 24);
}

#define APP_NAME "durable.app"
#define APP_PAGES 4u

int main(void) {
    printf("=== env catalog install: the row on disk, not just in RAM ===\n\n");

    cap_init();

    /* One channel: pid 200, partition 1, owner uid 1001. The descriptor is
     * where the install arm reads both authority fields; the wire carries
     * neither. */
    struct Pair a;
    if (mint_pair(&a, 200) != 0) { printf("FAIL: channel mint\n"); return 1; }
    CHECK(env_catalog_service_register(a.krd, a.kw, 1, 200, "aerosls.posix.0") == 1,
          "the tenant's catalog channel registers (partition 1, pid 200)");
    proc_table[0].active = 1;
    proc_table[0].pid = 200;
    proc_table[0].owner_uid = 1001;
    proc_table[0].partition_id = 1;

    /* ── 1. one install frame, through the real service ─────────────────── */
    disk_reset();
    uint8_t frame[512];
    char reply[512];
    uint32_t len = install_req(frame, APP_NAME, APP_PAGES);
    int src = far_send(&a, frame, len, 400);
    CHECK(src == 0, "the tenant sends CAT_APP_INSTALL");
    int n = far_recv(&a, reply, sizeof reply);
    CHECK(n > 0 && reply_u16(reply, 16) == CAT_OK,
          "the install answers CAT_OK");
    CHECK(reply_u32(reply, 26) == 1 && reply_u32(reply, 30) == 1001,
          "the reply states partition 1 and uid 1001 -- the descriptor's, not the wire's");

    uint32_t slot = 0;
    int found = 0;
    for (uint32_t i = 0; i < object_catalog_count; i++)
        if (object_catalog[i].active && strcmp(object_catalog[i].name, APP_NAME) == 0) {
            slot = i; found = 1; break;
        }
    CHECK(found && object_catalog_count == 1,
          "the install appended one entry and it is the name that was sent");

    /* ── 2. the header persist_catalog() wrote at LBA 1024 ──────────────── */
    uint8_t hdr[4096];
    CHECK(disk_read(PERSIST_CAT_HDR_LBA, 0, hdr, sizeof hdr) != 0,
          "a catalog header was written at PERSIST_CAT_HDR_LBA (1024)");
    uint64_t magic = 0;
    uint32_t count = 0, cat_bytes = 0, role_bytes = 0;
    memcpy(&magic, hdr + 0, 8);
    memcpy(&count, hdr + 8, 4);
    memcpy(&cat_bytes, hdr + 12, 4);
    memcpy(&role_bytes, hdr + 16, 4);
    CHECK(magic == PERSIST_MAGIC_CAT,
          "the header carries PERSIST_MAGIC_CAT, so it is the catalog's own region");
    CHECK(count == 1 && count == object_catalog_count,
          "the header's entry count is the catalog's count -- 1 after this install");
    CHECK(cat_bytes == (uint32_t)sizeof object_catalog &&
          role_bytes == (uint32_t)sizeof role_table,
          "the header's two span sizes are the real arrays' sizes");

    /* ── 3. the row itself, read back from LBA 1032 ──────────────────────
     * This is the assertion the counting stub cannot make: the entry's bytes
     * are in the fake NVMe store at the slot the catalog put them in, not
     * only in object_catalog[] where the install arm wrote them first. */
    struct SLSObjectEntry on_disk;
    uint32_t off = slot * (uint32_t)sizeof on_disk;
    CHECK(disk_read(PERSIST_CAT_ENT_LBA, off, &on_disk, sizeof on_disk) != 0,
          "the entry's bytes are present at PERSIST_CAT_ENT_LBA (1032)");
    CHECK(strcmp(on_disk.name, APP_NAME) == 0,
          "the row on disk carries the installed name");
    CHECK(on_disk.type == OBJ_TYPE_PROGRAM && on_disk.active &&
          on_disk.partition_id == 1 && on_disk.owner_uid == 1001 &&
          on_disk.size_pages == APP_PAGES &&
          on_disk.storage_tier == STORAGE_TIER_L2_DRAM &&
          on_disk.base_vaddr == 0,
          "the row on disk is a PROGRAM in partition 1, uid 1001, four L2 pages, no image");

    /* ── 4. CONTROL (a): the bytes came from the disk, not from the array ─
     * Change the entry in RAM and DO NOT persist. If step 3 had been reading
     * the warm array, it would now agree with the tampered name. The disk
     * must still say what the install actually wrote. */
    strcpy(object_catalog[slot].name, "ram.tamper");
    memset(&on_disk, 0, sizeof on_disk);
    int reread = disk_read(PERSIST_CAT_ENT_LBA, off, &on_disk, sizeof on_disk);
    CHECK(reread && strcmp(on_disk.name, APP_NAME) == 0,
          "control: renaming the entry in RAM does not change the disk's row -- "
          "the read is reading the disk, not the warm array");
    CHECK(strcmp(object_catalog[slot].name, "ram.tamper") == 0,
          "control: the tampered name really is in memory (the check above is not vacuous)");

    /* ── 5. the real restore: zero the catalog, read the row back ─────────
     * persist_restore_all() is the boot path. With the array and its count
     * cleared, the only place the name can come from is the frames written
     * in step 2 and 3 -- i.e. the real persist_catalog() that the install
     * arm called, not the arm's own write into object_catalog[]. */
    memset(object_catalog, 0, sizeof object_catalog);
    object_catalog_count = 0;
    persist_restore_all();
    int restored = 0;
    for (uint32_t i = 0; i < object_catalog_count; i++)
        if (object_catalog[i].active && strcmp(object_catalog[i].name, APP_NAME) == 0)
            restored = 1;
    CHECK(restored,
          "after a real persist_restore_all(), the installed row is back in the catalog");
    CHECK(object_catalog_count == 1,
          "and the restored count is the header's count, not a stale value");
    CHECK(restored && object_catalog[slot].type == OBJ_TYPE_PROGRAM &&
          object_catalog[slot].partition_id == 1 &&
          object_catalog[slot].owner_uid == 1001 &&
          object_catalog[slot].size_pages == APP_PAGES,
          "the restored row kept its type, partition, owner and page count");

    /* ── 6. CONTROL (b): with the disk wiped, restore finds nothing ───────
     * The second half of "not the warm array": clear the array again and
     * destroy only the catalog's frames. If the restored row above had come
     * from anywhere but those frames, this would still find it. */
    memset(object_catalog, 0, sizeof object_catalog);
    object_catalog_count = 0;
    for (int i = 0; i < FAKE_NVME_MAX_FRAMES; i++) {
        if (!g_disk[i].used) continue;
        uint64_t lba = g_disk[i].lba;
        if (lba >= PERSIST_CAT_HDR_LBA && lba < PERSIST_ROLE_ENT_LBA + 8) {
            g_disk[i].used = 0;
            memset(g_disk[i].data, 0, 4096);
        }
    }
    persist_shadow_invalidate();
    persist_restore_all();
    int gone = 1;
    for (uint32_t i = 0; i < object_catalog_count; i++)
        if (object_catalog[i].active && strcmp(object_catalog[i].name, APP_NAME) == 0)
            gone = 0;
    CHECK(gone && object_catalog_count == 0,
          "control: with the catalog's frames wiped, restore brings back nothing -- "
          "the earlier restore really read the disk");

    printf("\n%d passed, %d failed\n", checks_passed, checks_failed);
    return checks_failed == 0 ? 0 : 1;
}
