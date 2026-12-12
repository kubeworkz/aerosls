/*
 * app_import.c — the A1b/A1c import verb (SYS_SLS_APP_IMPORT, 330).
 *
 * The verify is kernel/app_bundle.c's (A1a), unchanged: this file adds no
 * second parser, so a bundle that the host gate accepts cannot be refused
 * here over the same bytes. What it adds is the three copies, the store, and
 * the gates.
 *
 * The order matters. Verify FIRST, then check the caller's capacities, then
 * attach the store, then copy. A refused import therefore touches none of the
 * destination buffers: the host gate for a bad digest and for an over-quota
 * attach (tests/app_import_kernel_check.sh) leaves a canary in all three
 * regions and sees it still there.
 *
 * ─── Why a MEM cap covers each destination ────────────────────────────────
 * init runs in ring 3, so an address in its request is just a number: the
 * old gate accepted any kernel address, and the verb would copy the manifest
 * or the image into kernel (or another process's) memory. The gate is
 * therefore the caller's OWN capability table: each destination range must be
 * inside a VALID CAP_TYPE_MEM cap the caller holds with CAP_PERM_W. Nothing
 * else can name memory for this verb. A range no cap covers is refused by
 * name (AB_REFUSE_CAP) before a byte is copied, and the boot teeth in
 * user/init/src/app_import.rs ask for exactly that (a manifest buffer at
 * 0x1000, which no cap covers; then a range that starts inside the image cap
 * and ends past it) so the refusal is seen on a real boot.
 *
 * ─── Why A1c attaches the store HERE ──────────────────────────────────────
 * The plan's install order is: check the placement gate, allocate the
 * regions, allocate a fresh extent, verify the digest, re-key. The extent is
 * the one step that can be refused for a REASON OUTSIDE the bundle — the
 * partition's storage quota — and that refusal must cost nothing. If init
 * copied the extent's bytes first and called env_storage_attach afterwards, a
 * quota refusal would leave the app's files in a region with no store. So the
 * attach runs before the first copy: the store exists only if the partition
 * can pay for it, and a refusal is AB_REFUSE_QUOTA with all three
 * destinations still holding the caller's bytes.
 *
 * The store's bytes reach the medium one step later, in init: after this verb
 * returns, init calls env_storage_write() over the staged extent (first-touch
 * charging), then reads it back with env_storage_restore() to prove the bytes
 * are on the device. THIS file does not write the medium; it only attaches.
 */

#include "app_import.h"

#include "app_bundle.h"
#include "boot_image.h"
#include "cap.h"
#include "env_storage.h"
#include "kernel_io.h"
#include "partition.h"
#include "process.h"

#include <stddef.h>

/* Internal to cap.c (not in cap.h — see tests/pid_tid_collision_host_test.c's
 * note): resolve a pid to its bound capability table. */
int cap_table_index(uint32_t pid);

static uint32_t g_off;   /* where the entry sat in the archive, for the log */

int app_bundle_boot_capture(const uint8_t* archive, uint32_t len) {
    g_off = 0;
    if (!archive || len == 0) return 0;

    uint32_t off = 0, size = 0;
    if (boot_newc_find(archive, len, AB_APP_ENTRY, &off, &size) != 0) {
        /* Not an error: an initrd without a fixture bundle is a valid image
         * (every build before A1b). The verb refuses by name if asked. */
        kernel_serial_printf("[BUNDLE] no %s entry in the initrd\n", AB_APP_ENTRY);
        return 0;
    }
    if (size == 0 || off > len || size > len - off) {
        kernel_serial_printf(
            "[BUNDLE] %s entry is out of the archive (off=0x%x size=0x%x len=0x%x)\n",
            AB_APP_ENTRY, off, size, len);
        return 0;
    }
    if (!app_bundle_bind(archive + off, size)) return 0;
    g_off = off;   /* for the log line only; the reader takes the bound bytes */
    kernel_serial_printf("[BUNDLE] bound %s: %u bytes @archive+0x%x\n",
                         AB_APP_ENTRY, size, off);
    return 1;
}



/* True when one of `pid`'s own MEM caps, with write rights, spans
 * [dst, dst + len). The window tested is the CAP's view — CAP_OFF plus
 * CAP_LEN, not the whole object — so a derived view that covers part of a
 * bigger object grants only that part. The 12-bit LEN field stores 4096 pages
 * as 0 (cap_word_make masks it), so a zero LEN means CAP_VIEW_MAX_PAGES; the
 * view must still fit inside the object, as cap_map_page requires. */
static int caller_mem_covers(uint32_t pid, uint64_t dst, uint32_t len) {
    if (len == 0) return 0;
    uint64_t end = dst + (uint64_t)len;
    if (end <= dst) return 0;

    int ti = cap_table_index(pid);
    if (ti < 0) return 0;
    struct CapTable* t = &cap_tables[ti];
    int ok = 0;

    cap_lock(&t->lock);
    for (int i = 0; i < CAP_TABLE_ENTRIES && !ok; i++) {
        uint64_t w = t->slots[i].word;
        if (((w >> CAP_TYPE_SHIFT) & CAP_TYPE_MASK) != CAP_TYPE_MEM) continue;
        if (((w >> CAP_STATE_SHIFT) & CAP_STATE_MASK) != CAP_STATE_VALID) continue;
        if (w & CAP_RSVD_MASK) continue;
        if (!(((w >> CAP_PERM_SHIFT) & CAP_PERM_MASK) & CAP_PERM_W)) continue;

        uint32_t obj = (uint32_t)((w >> CAP_OBJ_SHIFT) & CAP_OBJ_MASK);
        if (obj >= CAP_OBJECT_MAX) continue;
        struct CapObject* o = &cap_objects[obj];
        if (!o->active || o->kind != CAP_OBJ_KIND_MEM) continue;

        uint32_t off = (uint32_t)((w >> CAP_OFF_SHIFT) & CAP_OFF_MASK);
        uint32_t npages = (uint32_t)((w >> CAP_LEN_SHIFT) & CAP_LEN_MASK);
        if (npages == 0) npages = CAP_VIEW_MAX_PAGES;   /* 4096 wrapped to 0 */
        if ((uint64_t)off + (uint64_t)npages > (uint64_t)o->npages) continue;

        uint64_t start = o->phys_base + (uint64_t)off * 4096u;
        uint64_t cend = start + (uint64_t)npages * 4096u;
        if (dst >= start && end <= cend) ok = 1;
    }
    cap_unlock(&t->lock);
    return ok;
}

static void log_digest(const uint8_t* d) {
    for (int i = 0; i < AB_DIGEST_LEN; i++)
        kernel_serial_printf("%02x", d[i]);
}

/* The store's refusal, as a named import refusal. QUOTA keeps its own code so
 * a boot or a host case can require "the partition could not pay" rather than
 * "something said no". */
static int store_refusal(uint64_t st) {
    return st == ENV_STORAGE_ERR_QUOTA ? AB_REFUSE_QUOTA : AB_REFUSE_STORE;
}

uint64_t sys_sls_app_import(struct SLSAppImportRequest* req) {
    struct ProcessDescriptor* caller = process_find_current();
    if (!caller || !caller->sidecar_authority) {
        kernel_serial_printf(
            "[BUNDLE] import denied: pid=%u lacks sidecar_authority\n",
            (unsigned)cap_current_pid());
        return (uint64_t)(int64_t)(-(int64_t)AB_REFUSE_ARGS);
    }
    if (!req) return (uint64_t)(int64_t)(-(int64_t)AB_REFUSE_ARGS);
    const uint8_t* raw = (const uint8_t*)0;
    uint32_t raw_len = 0;
    if (!app_bundle_bound(&raw, &raw_len)) {
        kernel_serial_printf("[BUNDLE] import refused: AB_REFUSE_ARGS (no bundle captured)\n");
        return (uint64_t)(int64_t)(-(int64_t)AB_REFUSE_ARGS);
    }

    struct AppBundleView v;
    int rc = app_bundle_read(raw, raw_len, &v);
    if (rc != AB_OK) {
        kernel_serial_printf("[BUNDLE] import refused: %s\n",
                             app_bundle_refusal_name(rc));
        return (uint64_t)(int64_t)(-(int64_t)rc);
    }
    /* A plain bundle has nothing to create a sidecar from: refuse by name
     * rather than stage a manifest of length zero. */
    if (v.manifest_len == 0) {
        kernel_serial_printf(
            "[BUNDLE] import refused: AB_REFUSE_MANIFEST (plain bundle, no 310 manifest)\n");
        return (uint64_t)(int64_t)(-(int64_t)AB_REFUSE_MANIFEST);
    }
    if (v.image_len == 0) {
        kernel_serial_printf(
            "[BUNDLE] import refused: AB_REFUSE_MANIFEST (cold split has no image)\n");
        return (uint64_t)(int64_t)(-(int64_t)AB_REFUSE_MANIFEST);
    }
    if (!req->manifest_dst || req->manifest_cap < v.manifest_len) {
        kernel_serial_printf(
            "[BUNDLE] import refused: AB_REFUSE_ARGS (manifest buffer %u < %u)\n",
            req->manifest_cap, v.manifest_len);
        return (uint64_t)(int64_t)(-(int64_t)AB_REFUSE_ARGS);
    }
    if (!req->image_dst || req->image_cap < v.image_len) {
        kernel_serial_printf(
            "[BUNDLE] import refused: AB_REFUSE_ARGS (image region %u < %u)\n",
            req->image_cap, v.image_len);
        return (uint64_t)(int64_t)(-(int64_t)AB_REFUSE_ARGS);
    }
    /* The extent lands in the head of the storage region, so the region must
     * be a whole number of pages and no bigger than one extent: attach()
     * decides that too, but a request that cannot describe a store is a bad
     * ARGUMENT, not a refused store. */
    if (v.extent_len != 0) {
        if (!req->extent_dst || req->extent_cap < v.extent_len ||
            (req->extent_cap % ENV_STORAGE_PAGE_BYTES) != 0 ||
            req->extent_cap > ENV_STORAGE_EXTENT_BYTES) {
            kernel_serial_printf(
                "[BUNDLE] import refused: AB_REFUSE_ARGS (extent region %u for %u B "
                "is not 1..%u bytes in whole pages)\n",
                req->extent_cap, v.extent_len,
                (unsigned)ENV_STORAGE_EXTENT_BYTES);
            return (uint64_t)(int64_t)(-(int64_t)AB_REFUSE_ARGS);
        }
    }
    /* Every range must live in a MEM cap the CALLER holds, or ring 3 could
     * name any kernel address and the copies below would write there. */
    if (!caller_mem_covers(cap_current_pid(), req->manifest_dst, v.manifest_len)) {
        kernel_serial_printf(
            "[BUNDLE] import refused: AB_REFUSE_CAP (manifest dst 0x%llx not in a caller MEM cap)\n",
            (unsigned long long)req->manifest_dst);
        return (uint64_t)(int64_t)(-(int64_t)AB_REFUSE_CAP);
    }
    if (!caller_mem_covers(cap_current_pid(), req->image_dst, v.image_len)) {
        kernel_serial_printf(
            "[BUNDLE] import refused: AB_REFUSE_CAP (image dst 0x%llx not in a caller MEM cap)\n",
            (unsigned long long)req->image_dst);
        return (uint64_t)(int64_t)(-(int64_t)AB_REFUSE_CAP);
    }
    if (v.extent_len != 0 &&
        !caller_mem_covers(cap_current_pid(), req->extent_dst, req->extent_cap)) {
        kernel_serial_printf(
            "[BUNDLE] import refused: AB_REFUSE_CAP (extent dst 0x%llx not in a caller MEM cap)\n",
            (unsigned long long)req->extent_dst);
        return (uint64_t)(int64_t)(-(int64_t)AB_REFUSE_CAP);
    }

    /* The store, before the first copy: the only step here that another
     * partition's accounting can refuse. Mirrors sys_sls_env_storage_attach
     * (kernel/cap.c): only the system partition creates environments, the
     * target must exist and must not be paused. */
    uint32_t part = req->extent_partition ? req->extent_partition
                                          : caller->partition_id;
    if (v.extent_len != 0) {
        if (caller->partition_id != PARTITION_SYSTEM) {
            kernel_serial_printf(
                "[BUNDLE] import refused: AB_REFUSE_STORE (pid=%u in partition %u "
                "may not create stores)\n",
                (unsigned)cap_current_pid(), (unsigned)caller->partition_id);
            return (uint64_t)(int64_t)(-(int64_t)AB_REFUSE_STORE);
        }
        if (part >= PARTITION_MAX || !partition_exists(part) ||
            partition_is_paused(part)) {
            kernel_serial_printf(
                "[BUNDLE] import refused: AB_REFUSE_STORE (partition %u is not an "
                "active, unpaused partition)\n", (unsigned)part);
            return (uint64_t)(int64_t)(-(int64_t)AB_REFUSE_STORE);
        }
        uint64_t st = env_storage_attach(part, req->extent_index,
                                         req->extent_dst, req->extent_cap);
        if (st != ENV_STORAGE_OK) {
            int code = store_refusal(st);
            kernel_serial_printf(
                "[BUNDLE] import refused: %s (extent attach partition=%u index=%u "
                "bytes=%u returned ENV_STORAGE_%s)\n",
                app_bundle_refusal_name(code), (unsigned)part,
                (unsigned)req->extent_index, req->extent_cap,
                st == ENV_STORAGE_ERR_QUOTA ? "ERR_QUOTA" : "ERR");
            return (uint64_t)(int64_t)(-(int64_t)code);
        }
    }

    /* Verified, it fits and the store exists: copy all three parts. */
    uint8_t* mdst = (uint8_t*)(uintptr_t)req->manifest_dst;
    uint8_t* idst = (uint8_t*)(uintptr_t)req->image_dst;
    for (uint32_t i = 0; i < v.manifest_len; i++) mdst[i] = v.manifest[i];
    for (uint32_t i = 0; i < v.image_len; i++) idst[i] = v.image[i];
    if (v.extent_len != 0) {
        uint8_t* edst = (uint8_t*)(uintptr_t)req->extent_dst;
        for (uint32_t i = 0; i < v.extent_len; i++) edst[i] = v.extent[i];
    }
    req->out_extent_len = v.extent_len;

    kernel_serial_printf("[BUNDLE] staged name=");
    for (int i = 0; v.name[i] && i < AB_NAME_MAX; i++)
        kernel_serial_printf("%c", v.name[i]);
    kernel_serial_printf(" v=");
    for (int i = 0; v.app_version[i] && i < AB_APP_VERSION_MAX; i++)
        kernel_serial_printf("%c", v.app_version[i]);
    kernel_serial_printf(" digest=");
    log_digest(v.digest);
    kernel_serial_printf(
        " manifest=%u image=%u extent=%u manifest_dst=0x%llx image_dst=0x%llx "
        "extent_dst=0x%llx store=%u/%u\n",
        v.manifest_len, v.image_len, v.extent_len,
        (unsigned long long)req->manifest_dst,
        (unsigned long long)req->image_dst,
        (unsigned long long)req->extent_dst,
        (unsigned)part, (unsigned)req->extent_index);

    return ((uint64_t)v.manifest_len << 32) | (uint64_t)v.image_len;
}

