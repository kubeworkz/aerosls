// kernel.c — AeroSLS BSP entry point and system bootstrap

#include <stdint.h>
#include "kernel_io.h"
#include "entropy.h"
#include "rtc.h"
int  sls_tls_memory_init(void);
int  sls_tls_time_init(void);
#include "../arch/x86/vga.h"
#include "scheduler.h"
#include "microkernel.h"
#include "../arch/x86/gdt.h"
#include "../arch/x86/idt.h"
#include "../arch/x86/lapic.h"
#include "../arch/x86/isr_stubs.h"
#include "timer.h"
#include "process.h"
#include "frame_pool.h"
#include "cap.h"   // Seed Kernel Phase 1 -- cap_init() after the RAM top is bounded
#include "qemu_sls_mmu.h"
#include "qemu_sls_tcache.h"
#include "qemu_sls_pgo.h"
#include "qemu_sls_vm.h"
/* sls-launcher.h is in the sibling qemu repo, accessed at build time */
extern int sls_launch_guest(const void *image, uint32_t len,
                             uint64_t entry_gpa, uint32_t max_insns);
#include "boot_params.h"   // boot-time cluster identity (node=<n>) + E1's unified=1
#include "boot_image.h"     // Phase 5: initrd boot image + init sidecar launch
#include "console_service.h" // E1: console-input ownership in unified mode
#include "smp.h"           // AP bring-up + the uniprocessor fallback
#include "failover.h"      // Step 5 -- peer liveness + checkpoint recovery
#include "partition.h"
#include "service_registry.h"
#include "service_mesh.h"
#include "workload.h"
#include "workload_ctx.h"
#include "loader.h"
#include "../kernel/webapp.h"
#include "../kernel/auth.h"
#include "../net/dhcp.h"
#include "../arch/x86/user_paging.h"
#include "../arch/x86/fpu_enable.h"  // §10.13's SSE gate: CR4.OSFXSR/OSXMMEXCPT
                                     // + CR0.MP on the BSP, ahead of any
                                     // ring-3 task (4b, below)
#include "../net/net.h"
#include "../net/e1000.h"
#include "../net/http.h"
#include "../arch/x86/multiboot2.h"
#include "../kernel/journal.h"
#include "../kernel/lock_mgr.h"
#include "../kernel/index_mgr.h"
#include "../kernel/constraint.h"
#include "../kernel/cursor.h"
#include "../kernel/aggregate.h"
#include "../kernel/mqt.h"
#include "../kernel/stream.h"
#include "../kernel/agent.h"
#include "../kernel/rowstore.h"
#include "../kernel/row_index.h"
#include "pci_scan.h"
#include "acpi_madt.h"      /* ACPI MADT CPU list for Core 1 selection */
#include "../kernel/mvcc.h"
#include "../kernel/row_constraint.h"
#include "../kernel/row_journal.h"
#include "../kernel/vecstore.h"
#include "../kernel/vec_index.h"
#include "persist.h"
#include "../drivers/nvme_admin.h"  // Navigator-Parity Gap Roadmap Phase 2 --
                                     // nvme_identify_namespace() prototype (this
                                     // file previously called init_nvme_controller()/
                                     // nvme_io_init() below via implicit int
                                     // declaration with no header at all; adding
                                     // this one include doesn't retroactively fix
                                     // those two, which is a real, separate, pre-
                                     // existing gap named here rather than
                                     // silently left alone or over-broadly "fixed"
                                     // by an unrelated header sweep in this phase)

extern void sls_shell_loop(void);


// ─── Boot memory map + hardware diagnostics ──────────────────────────────────
// Multiboot v1 memory-map entry. The size field counts the rest of the entry,
// not itself; entries are packed and back-to-back.
struct mb1_mmap_entry {
    uint32_t size;
    uint64_t addr;
    uint64_t len;
    uint32_t type;
} __attribute__((packed));

#define MB1_INFO_CMDLINE    (1u << 2)
#define MB1_INFO_MODS       (1u << 3)
#define MB1_INFO_MMAP       (1u << 6)
#define MB1_INFO_DRIVES     (1u << 7)
#define MB1_INFO_BOOTLOADER (1u << 9)
#define MB1_INFO_RESERVE_BYTES 256u
#define MB1_TYPE_AVAILABLE  1u
#define BOOT_FRAME_SIZE     4096ULL
#define BOOT_POOL_FRAMES    1048576ULL   /* frame_pool.c's fixed 4 GiB pool */

static uint64_t boot_reserved_checked = 0;
static uint64_t boot_reserved_missing = 0;

static uint64_t boot_region_end(uint64_t base, uint64_t len) {
    if (len == 0) return base;
    if (base > ~(uint64_t)0 - len) return ~(uint64_t)0;
    return base + len;
}

/* End of a NUL-terminated boot string, bounded to the identity-mapped low
 * memory and to a sane length. Returns 0 when the pointer is unusable. */
static uint64_t boot_string_end(uint64_t addr) {
    if (addr == 0 || addr >= 0x100000000ULL) return 0;
    const char* s = (const char*)(uintptr_t)addr;
    uint64_t n = 0;
    while (n < 4096 && s[n] != '\0') n++;
    return addr + n + 1;
}

static void boot_reserve_range(uint64_t lo, uint64_t hi) {
    if (hi <= lo) return;
    frame_pool_reserve_range(lo, hi);
    /* Confirm every in-pool frame of this range is marked used: the frame
     * allocator only hands out bitmap-clear frames, so a marked frame cannot
     * be given to a tenant or overwritten by kernel allocations. */
    uint64_t first = lo / BOOT_FRAME_SIZE;
    uint64_t end = (hi / BOOT_FRAME_SIZE) + ((hi % BOOT_FRAME_SIZE) ? 1ULL : 0ULL);
    if (end > BOOT_POOL_FRAMES) end = BOOT_POOL_FRAMES;
    for (uint64_t f = first; f < end; f++) {
        boot_reserved_checked++;
        if (!frame_pool_is_reserved(f)) boot_reserved_missing++;
    }
}

/* Parse the Multiboot v1 memory map: log it, return the top of usable RAM,
 * and reserve every non-RAM entry so the frame allocator cannot hand it out. */
static uint64_t mb1_memory_map(uint32_t mmap_addr, uint32_t mmap_length,
                               uint64_t* usable_bytes) {
    uint64_t top_usable = 0;
    if (mmap_addr == 0 || mmap_length == 0) return 0;
    const uint8_t* p = (const uint8_t*)(uintptr_t)mmap_addr;
    const uint8_t* end = p + mmap_length;
    kernel_serial_print("[HW] Memory map:\n");
    while (p + sizeof(uint32_t) <= end) {
        const struct mb1_mmap_entry* e = (const struct mb1_mmap_entry*)p;
        if (e->size < 20u) break;
        const uint8_t* next = p + 4u + e->size;
        if (next > end) break;
        uint64_t base = e->addr;
        uint64_t len = e->len;
        uint32_t type = e->type;
        static const char* const types[] = {
            "?", "RAM", "Reserved", "ACPI", "NVS", "Bad" };
        const char* tname = (type <= 5) ? types[type] : "?";
        kernel_serial_printf("[HW]   %016lx + %8lu KiB  %s\n",
            base, (uint32_t)(len / 1024), tname);
        uint64_t region_end = boot_region_end(base, len);
        if (type == MB1_TYPE_AVAILABLE) {
            *usable_bytes += len;
            if (region_end > top_usable) top_usable = region_end;
        } else {
            boot_reserve_range(base, region_end);
        }
        p = next;
    }
    return top_usable;
}

static uint64_t print_hw_info(uint32_t mb2_magic, uint32_t mb2_phys) {
    uint64_t top_usable = 0;   /* highest end-of-RAM seen in the mmap */
    uint64_t reserved_before = frame_pool_reserved_count();

    /* ── Multiboot v1 path ──────────────────────────────────────────────
     * GRUB 2.12's `module` command only works with `multiboot` (v1).
     * v1 passes 0x2BADB002 and the info struct has mem_lower/mem_upper
     * at fixed offsets plus optional mmap/module pointers. */
    if (mb2_magic == 0x2BADB002u && mb2_phys != 0) {
        const uint32_t* v1 = (const uint32_t*)(uintptr_t)mb2_phys;
        uint32_t flags = v1[0];
        uint32_t mem_upper = v1[2];  /* KiB extended (above 1 MiB) */
        uint64_t usable_bytes = 0;
        kernel_serial_printf("[HW] Multiboot v1: flags=0x%x mem_upper=%u KiB\n",
                             flags, mem_upper);

        /* The info struct and its strings/tables/ modules live in low RAM
         * that GRUB chose; none of it is ours to allocate. */
        boot_reserve_range((uint64_t)mb2_phys,
                           (uint64_t)mb2_phys + MB1_INFO_RESERVE_BYTES);

        if ((flags & MB1_INFO_MMAP) && v1[11] != 0 && v1[12] != 0) {
            boot_reserve_range((uint64_t)v1[12],
                               (uint64_t)v1[12] + (uint64_t)v1[11]);
            top_usable = mb1_memory_map(v1[12], v1[11], &usable_bytes);
        }
        if (top_usable == 0)
            top_usable = 0x100000ULL + (uint64_t)mem_upper * 1024ULL;

        if ((flags & MB1_INFO_CMDLINE) && v1[4] != 0) {
            uint64_t s_end = boot_string_end(v1[4]);
            boot_reserve_range(v1[4], s_end);
        }
        if ((flags & MB1_INFO_BOOTLOADER) && v1[16] != 0) {
            uint64_t s_end = boot_string_end(v1[16]);
            boot_reserve_range(v1[16], s_end);
        }
        if ((flags & MB1_INFO_DRIVES) && v1[13] != 0 && v1[14] != 0) {
            boot_reserve_range(v1[14],
                               boot_region_end(v1[14], (uint64_t)v1[13]));
        }
        if ((flags & MB1_INFO_MODS) && v1[5] != 0 && v1[6] != 0) {
            uint32_t mods_count = v1[5];
            uint32_t mods_addr  = v1[6];
            if (mods_count > 256u) mods_count = 256u;   /* sanity bound */
            boot_reserve_range(mods_addr,
                               boot_region_end(mods_addr,
                                               (uint64_t)mods_count * 16ULL));
            const uint32_t* mods = (const uint32_t*)(uintptr_t)mods_addr;
            for (uint32_t i = 0; i < mods_count && i < 256; i++) {
                uint32_t mod_start = mods[i * 4u + 0u];
                uint32_t mod_end   = mods[i * 4u + 1u];
                uint32_t mod_str   = mods[i * 4u + 2u];
                boot_reserve_range(mod_start, mod_end);
                if (mod_str != 0) {
                    uint64_t s_end = boot_string_end(mod_str);
                    boot_reserve_range(mod_str, s_end);
                }
            }
        }

        if (usable_bytes)
            kernel_serial_printf("[HW] Usable RAM: %u MiB\n",
                                 (uint32_t)(usable_bytes >> 20));
        kernel_serial_printf(
            "[HW] Multiboot v1: top=0x%llx, boot areas reserved %llu frame(s)\n",
            (unsigned long long)top_usable,
            (unsigned long long)(frame_pool_reserved_count() - reserved_before));
        kernel_serial_printf(
            "[FRAME] boot reservation check: %llu frame(s) verified marked used, %llu missing\n",
            (unsigned long long)boot_reserved_checked,
            (unsigned long long)boot_reserved_missing);
        return top_usable;
    }

    if (mb2_magic != (uint32_t)MULTIBOOT2_MAGIC) {
        kernel_serial_printf("[MB2] WARNING: bad magic 0x%x (expected 0x36d76289)\n",
                             mb2_magic);
        return 0;
    }

    // 2. CPU vendor string via CPUID leaf 0
    uint32_t eax, ebx, ecx, edx;
    __asm__ volatile("cpuid" : "=a"(eax),"=b"(ebx),"=c"(ecx),"=d"(edx) : "a"(0));
    char vendor[13];
    ((uint32_t*)vendor)[0] = ebx;
    ((uint32_t*)vendor)[1] = edx;
    ((uint32_t*)vendor)[2] = ecx;
    vendor[12] = '\0';
    __asm__ volatile("cpuid" : "=a"(eax) : "a"(1) : "ebx","ecx","edx");
    uint32_t family  = ((eax >> 8) & 0xF)  + ((eax >> 20) & 0xFF);
    uint32_t model   = ((eax >> 4) & 0xF)  | ((eax >> 12) & 0xF0);
    kernel_serial_printf("[HW] CPU %s family=%u model=%u\n", vendor, family, model);

    // 3. Walk MB2 tags for memory map
    const struct mb2_info* info = (const struct mb2_info*)(uintptr_t)mb2_phys;
    const struct mb2_tag* tag   = (const struct mb2_tag*)(info + 1);
    const struct mb2_tag* end   = (const struct mb2_tag*)(
                                  (uint8_t*)(uintptr_t)mb2_phys + info->total_size);
    uint64_t usable_bytes = 0;

    /* The info block, all tags, the command line and the mmap table live in
     * this one reserved span. Modules are outside it and reserved below. */
    boot_reserve_range(mb2_phys, boot_region_end(mb2_phys, info->total_size));

    while (tag < end && tag->type != MB2_TAG_END) {
        if (tag->type == MB2_TAG_MODULE) {
            const struct mb2_tag_module* m = (const struct mb2_tag_module*)tag;
            boot_reserve_range(m->mod_start, m->mod_end);
        }
        if (tag->type == MB2_TAG_MMAP) {
            const struct mb2_tag_mmap* mm = (const struct mb2_tag_mmap*)tag;
            const struct mb2_mmap_entry* e =
                (const struct mb2_mmap_entry*)((const uint8_t*)mm + sizeof(*mm));
            const struct mb2_mmap_entry* me =
                (const struct mb2_mmap_entry*)((const uint8_t*)mm + mm->size);
            kernel_serial_print("[HW] Memory map:\n");
            while (e < me) {
                static const char* const types[] = {
                    "?", "RAM", "Reserved", "ACPI", "NVS", "Bad" };
                const char* tname = (e->type <= 5) ? types[e->type] : "?";
                kernel_serial_printf("[HW]   %016lx + %8lu KiB  %s\n",
                    e->base_addr, (uint32_t)(e->length / 1024), tname);
                uint64_t region_end = boot_region_end(e->base_addr, e->length);
                if (e->type == MB2_MEM_AVAILABLE) {
                    usable_bytes += e->length;
                    /* Track the TOP of usable RAM, not the sum: the frame
                     * allocator indexes by physical address, and a summed
                     * total says nothing about where the holes are. */
                    if (region_end > top_usable) top_usable = region_end;
                } else {
                    boot_reserve_range(e->base_addr, region_end);
                }
                e = (const struct mb2_mmap_entry*)((const uint8_t*)e + mm->entry_size);
            }
        }
        tag = mb2_tag_next(tag);
    }
    if (usable_bytes)
        kernel_serial_printf("[HW] Usable RAM: %u MiB\n",
                             (uint32_t)(usable_bytes >> 20));
    kernel_serial_printf("[HW] boot areas reserved %llu frame(s)\n",
                         (unsigned long long)(frame_pool_reserved_count() - reserved_before));
    kernel_serial_printf(
        "[FRAME] boot reservation check: %llu frame(s) verified marked used, %llu missing\n",
        (unsigned long long)boot_reserved_checked,
        (unsigned long long)boot_reserved_missing);
    return top_usable;
}

#ifdef __cplusplus
extern "C"
#endif
void kernel_main(uint32_t mb2_magic, uint32_t mb2_phys) {

    // ── 1a. VGA text-mode HMI — initialise before serial so the screen is
    //        ready as soon as the first kernel_serial_print() fires.
    vga_init();

    // ── 1b. Serial output ─────────────────────────────────────────────────────
    serial_init();
    kernel_serial_print(
        "[AEROSLS BOOT LOGGER V1.0.0 RUNNING]\n"
        "----------------------------------------------------------------------------------\n");

    // ── 2. CPU descriptor tables ───────────────────────────────────────────────
    kernel_serial_print("[BSP] Loading GDT and IDT...\n");
    init_gdt();
    init_idt();

    // ── 2b. Hardware info (CPU + memory map from multiboot2) ──────────────────
    /* Reserve the kernel image BEFORE anything can allocate. Without this
     * the allocator hands out the kernel's own .text/.data/.bss as free
     * pages -- see frame_pool.h. This must stay ahead of process_init(),
     * partition_init() and loader_init() below, all of which allocate. */
    frame_pool_init();

    /* Capture the boot command line before anything consults it. This is a
     * separate, earlier walk than print_hw_info()'s below: identity has to
     * be settled before partition_init(), and print_hw_info() runs here only
     * for the memory map. */
    boot_params_scan_mb2(mb2_magic, mb2_phys);

    /* Remember the first Multiboot2 module — the Phase 5 initrd (the
     * sidecars.cpio boot image). Captured early, alongside the command
     * line, while the mb2 info block is fresh; launch_init_sidecar()
     * consumes it at step 7d. */
    boot_image_capture_mb2(mb2_magic, mb2_phys);

    uint64_t top_usable = print_hw_info(mb2_magic, mb2_phys);
    /* ...and bound the top, so the pool never offers memory the machine
     * does not have. The bitmap spans a fixed 4 GiB regardless of the
     * real amount installed. */
    frame_pool_limit_ram(top_usable);

    // ── 2b½. Seed Kernel Phase 1: capability layer ───────────────────────
    // Must run AFTER frame_pool_limit_ram(): the shared-memory arena carve
    // (frame_pool_reserve_contiguous) scans the frame-pool bitmap for a
    // free run, and scanning before the top bound is set would happily
    // pick memory the machine does not have. Before any process can spawn.
    cap_init();

    // ── 2c. QEMU-SLS Phase 1: shadow page table subsystem ─────────────────
    qemu_sls_mmu_init();

    // ── 3. Local APIC + timer IRQ ──────────────────────────────────────────
    /* Parse ACPI first: the MADT gives the local APIC physical base. If it
     * is missing or invalid, lapic_set_base() keeps the 0xFEE00000 default. */
    acpi_madt_init(mb2_magic, mb2_phys);
    {
        uint32_t madt_lapic = acpi_madt_lapic_base();
        int from_madt = lapic_base_valid(madt_lapic);
        lapic_set_base(madt_lapic);
        kernel_serial_printf("[SMP] local APIC base 0x%x (%s)\n",
                             (unsigned)lapic_base(),
                             from_madt ? "MADT" : "default fallback");
    }
    init_local_apic_registers();
    smp_init_bsp_apic_id();
    kernel_serial_printf("[SMP] BSP local APIC id %u\n",
                         (unsigned)smp_bsp_apic_id());
    init_timer();
    kernel_serial_print("[BSP] LAPIC and IRQ0 timer online.\n");

    // ── 4. Scheduler ──────────────────────────────────────────────────────
    init_scheduler();
    kernel_serial_print("[BSP] Round-robin task scheduler initialised.\n");

    // ── 4b. SYSCALL/SYSRET gate ───────────────────────────────────────────
    // SSE/FP first: every real libc and every Rust binary executes vector
    // code, and with CR4.OSFXSR clear (this tree wrote CR4.PAE at boot and
    // nothing else) any SSE instruction a ring-3 task executes is #UD —
    // the measured death of the designated first user at musl abort()'s
    // pxor (§10.13). CPU features go on the BSP before the trap gate opens
    // ring 3 at all; a CPU without SSE gets a refusal line, not a #GP.
    fpu_enable_sse();
    syscall_gate_init();   // configure STAR/LSTAR/SFMASK/EFER, per-CPU GS

    // ── 4c. Process manager ────────────────────────────────────────────
    process_init();

    /* ── 4c-ante. Cluster identity, from the boot command line ─────────────
     * This MUST precede partition_init(), which stamps PARTITION_SYSTEM's
     * owner with cluster_local_node_id() (kernel/partition.c:66). Resolve
     * identity afterwards and partition 0 is recorded as owned by node 0
     * while the node believes it is node 3 -- every ownership check
     * downstream then reads that split wrongly.
     *
     * Reading the MAC instead was rejected for exactly this reason: it does
     * not exist until e1000_init(), far below. See boot_params.h. */
    boot_params_apply_node_identity();

    // ── 4c-bis. LPAR groundwork: partition table (Phase 8) ─────────────────
    partition_init();
    service_registry_init();   // Orchestration Plan Phase 4 -- name -> partition/node/endpoint
    mesh_init();               // Orchestration Plan Phase 6 -- circuit breakers
    workload_init();           // Orchestration Plan Phase 5 -- declarative workloads (reconciler OFF by default)
    wlctx_init();              // live execution contexts -- the producer partition_migrate() needs
    failover_init();           // Step 5 -- peer liveness + checkpoint recovery (after cluster identity)
    /* This node just came up: hold every death declaration for
     * FAILOVER_RELAUNCH_GRACE_TICKS (failover.h) while the restores below
     * run. Booting is exactly when this node's watch fires wrongly — its
     * own restore burst stalls the peers it is rejoining, and the live
     * suite caught it both ways (a fresh node 1 declaring node 2 DEAD five
     * times over; a relaunched destination re-declared DEAD 106 lines after
     * "came back", re-adopting every partition onto the wrong owner). */
    failover_note_relaunch_grace(kernel_tick_counter);

    // ── 4d. Service binary loader ───────────────────────────────────────────
    loader_init();

    // ── 4e. Web asset store ────────────────────────────────────────────────
    webapp_init();   // installs built-in Navigator welcome page

    // ── 4e½. Entropy and wall clock (TLS Phase 0/1) ───────────────────────
    // Placed BEFORE auth_init() so that anything which later wants to issue a
    // real token has a CSPRNG available, and early enough that the console
    // carries the result where a boot log will show it.
    //
    // Both are allowed to fail and neither is fatal. entropy_init() refuses
    // when no source reaches the seeding threshold, and rtc_init() refuses a
    // clock it cannot trust -- see kernel/entropy.h and kernel/rtc.h. A node
    // that boots without them still serves HTTP; it just cannot start TLS,
    // which is the intended fail-closed behaviour rather than a reason to
    // halt.
    //
    // These calls did not exist until the boot-diversity gate ran against a
    // real cluster and every node answered ready=false. The subsystem
    // compiled, linked, and passed 31 host tests -- all of which call
    // entropy_init() themselves -- while being completely inert in the actual
    // kernel. Nothing in a unit test can catch "the boot path never invokes
    // this"; only running the real thing can.
    if (entropy_init() != ENTROPY_OK) {
        kernel_serial_print("[BOOT] entropy NOT seeded -- TLS will refuse to "
                            "start on this node. See the [ENTROPY] lines above.\n");
    }
    if (rtc_init() != RTC_OK) {
        kernel_serial_print("[BOOT] no trusted wall clock -- certificate "
                            "validity cannot be checked. See the [RTC] line above.\n");
    }

    /* mbedTLS's fixed pool. Must come before any mbedtls_* call, because its
     * calloc has nowhere to allocate from until this runs -- and mbedTLS does
     * not check, it dereferences.
     *
     * Called here for the same reason entropy_init() is: the last time a
     * subsystem in this file was written, linked and left uncalled, it took a
     * cluster test and four wrong diagnoses to notice. tests/boot_init_check.sh
     * now makes that a build failure rather than a discovery. */
    sls_tls_memory_init();

    /* NOT fatal, and not a listener gate either -- there is no TLS listener
     * yet. It reports whether one COULD start, so the answer is on the console
     * from the first boot rather than discovered when the listener is written. */
    if (sls_tls_time_init() != 0) {
        kernel_serial_print("[BOOT] TLS could not start on this node: no "
                            "trusted clock for certificate validity.\n");
    }

    // ── 4f. Token authentication registry ─────────────────────────────────
    auth_init();     // registers 4 demo tokens; prints them to serial log

    // ── 4g. Journal subsystem (IBM i-style before/after-image journaling) ──
    journal_init();

    // ── 4h. Row-level lock manager (Read-Committed isolation) ───────────────
    lock_mgr_init();

    // ── 4i. Secondary index manager ─────────────────────────────────
    index_mgr_init();

    // ── 4j. Constraint engine (UNIQUE / NOT_NULL / RANGE / REFERENCE) ──────
    constraint_init();

    // ── 4k. Server-side cursor engine ────────────────────────────────
    cursor_mgr_init();

    // ── 4l. Materialized Query Table engine ──────────────────────────
    mqt_init();
    // ── 4l-bis. Row-set storage engine (Phase 16, relational layer) ────
    // RAM-only init here (zeroes table_headers[]/page cache); the real
    // NVMe restore happens inside persist_restore_all() (step 7b below),
    // same relationship stream_init() has with persist_restore_all().
    rowstore_init();
    // ── 4l-ter. B-tree row index engine (Phase 17, relational layer) ───
    // RAM-only, no persistence this phase (see row_index.h's design
    // comment) -- no restore step needed at 7b, unlike rowstore_init()
    // above. Must come after rowstore_init() so table_headers[] is ready
    // if an index is ever created eagerly during boot (not done today,
    // but keeps the ordering meaningful).
    row_index_init();
    // ── 4l-quater. MVCC concurrency control (Phase 21, relational layer) ───
    // RAM-only, no persistence this phase (see mvcc.h's design comment,
    // same non-goal row_index_init() above already established) -- no
    // restore step needed at 7b. Ordering relative to rowstore_init()/
    // row_index_init() doesn't matter functionally (mvcc.c looks tables up
    // by name at call time, not at init time), but is placed alongside them
    // for the same "relational-layer subsystems init together" readability
    // this boot sequence already groups by.
    mvcc_init();
    // ── 4l-quinquies. Row-set constraints + journaling (Phase 23, relational
    // layer) ───────────────────────────────────────────────────────────────
    // Both RAM-only, same non-goal as row_index_init()/mvcc_init() above --
    // no restore step at 7b. Must come after mvcc_init() since mvcc.c is the
    // only caller of either subsystem (constraint checks/journal notifies
    // are wired into mvcc_row_insert/update/delete, not called directly by
    // sql_exec.c or anything else), though nothing here actually depends on
    // mvcc_init() having run first -- placed after it for the same
    // call-graph-order readability, not a real ordering requirement.
    row_constraint_init();
    row_journal_init();
    // ── 4l-sexies. Vector store engine (Vector Store Roadmap Phase 1) ───────
    // A wholly separate subsystem from the relational engine above (see
    // docs/AeroSLS-VectorStore-Roadmap-v0.1.md §0's own "new parallel
    // subsystem, not an extension" decision) -- its own page pool, its own
    // collection headers, no dependency on rowstore.c/mvcc.c at all. RAM-only
    // this phase (see vecstore.h's header comment), so -- like row_index_init()
    // and mvcc_init() above -- no restore step at 7b.
    vecstore_init();
    // ── 4l-septies. Approximate nearest-neighbor index (Vector Store
    // Roadmap Phase 6) ─────────────────────────────────────────────────────
    // A third parallel structure over vecstore.c, same relationship
    // row_index.c has to rowstore.c (see vec_index.h's own header
    // comment). RAM-only, no restore step, same reasoning as vecstore_init()
    // immediately above.
    vec_index_init();
    // ── 4n. AI agent engine ───────────────────────────────────────────────────
    agent_init();    // ── 4m. Stream object store (OBJ_TYPE_STREAM) ─────────────────
    // nvme_io_init + stream_init run after the PCI scan (step 7) so that
    // nvme_ctrl is fully set up before we attempt I/O queue creation.
    // Placeholder: stream_init is deferred to step 7b below.
    // ── 5. Microkernel (IPC + 5 services + tier manager) ──────────────────
    microkernel_init();

    // ── 6. Boot every enabled Application Processor from the MADT ──────
    kernel_serial_print("[BSP] Waking application processors...\n");
    /* Returns 0 when a CPU does not answer within the deadline rather than
     * spinning forever, which is what the old code did -- see smp.h. The BSP
     * picks up the AP's periodic work only when no AP came online at all. */
    {
        int ap_total = 0;
        int ap_online = 0;
        int madt_cpus = acpi_madt_cpu_count();
        uint8_t bsp_id = smp_bsp_apic_id();
        for (int i = 0; i < madt_cpus; i++) {
            uint8_t apic_id = 0;
            if (!acpi_madt_apic_id_at(i, &apic_id)) continue;
            if (apic_id == bsp_id) continue;
            ap_total++;
            kernel_serial_printf("[SMP] AP target APIC id %u (MADT)\n",
                                 (unsigned)apic_id);
            if (boot_application_processors(apic_id)) ap_online++;
        }
        if (ap_total == 0 && madt_cpus == 0) {
            /* No MADT CPU list at all: keep the old single-AP fallback so a
             * MADT-less machine can still try Core 1. A MADT that lists only
             * the BSP means the machine has one CPU (for example QEMU
             * -smp 1), so there is no AP to probe and no timeout to wait for. */
            uint8_t fallback_apic_id = smp_pick_ap_apic_id();
            ap_total = 1;
            kernel_serial_printf("[SMP] AP target APIC id %u (fallback)\n",
                                 (unsigned)fallback_apic_id);
            if (boot_application_processors(fallback_apic_id)) ap_online++;
        }
        kernel_serial_printf(
            "[BSP] AP bring-up complete: %d of %d online.\n",
            ap_online, ap_total);
    }

    /* Scan every PCI bus and function once. Devices behind PCI-to-PCI
     * bridges (root ports on real hardware) are only visible after the walk
     * follows each bridge's secondary bus. */
    struct pci_dev_desc pci_devs[PCI_SCAN_MAX_DEVICES];
    int pci_dev_count = pci_scan_all_buses(pci_devs, PCI_SCAN_MAX_DEVICES);
    kernel_serial_printf("[PCI] %d device(s) found across all buses\n", pci_dev_count);

    // ── 7. Network stack (PCI scan → e1000 role assignment → bring-up) ─────────────
    kernel_serial_print("[NET] PCI scanning for e1000...\n");
    {
        // Find e1000 devices (Intel vendor 8086, device 100e/10d3/107c).
        // Collect EVERY e1000, not the first: with two cards one belongs to
        // the kernel's mgmt/cluster stack and one can be handed to a user
        // driver sidecar (drv.e1000.0, Driver SDK ABI v0.1 §7).
        int found = 0;
        uint64_t nic_base[E1000_MAX_NICS];
        uint8_t  nic_bus[E1000_MAX_NICS];
        uint8_t  nic_slot[E1000_MAX_NICS];
        uint8_t  nic_func[E1000_MAX_NICS];
        for (int d = 0; d < pci_dev_count && found < E1000_MAX_NICS; d++) {
            struct pci_dev_desc* dev = &pci_devs[d];
            uint32_t vid = dev->vendor;
            uint32_t did = dev->device;
            if (vid == 0x8086 && (did == 0x100e || did == 0x10d3 || did == 0x107c)) {
                uint32_t bar0 = pci_read_config(dev->bus, dev->slot, dev->func, 0x10);
                uint32_t bar1 = pci_read_config(dev->bus, dev->slot, dev->func, 0x14);
                int is64 = ((bar0 & 0x06) == 0x04);
                uint64_t base = (uint64_t)(bar0 & 0xFFFFFFF0);
                if (is64) base |= ((uint64_t)bar1 << 32);
                if ((bar0 & 0x1) == 0 && base != 0) {
                    kernel_serial_printf("[NET] e1000 #%d at PCI bus %u slot %u func %u MMIO 0x%lx\n",
                                         found, (unsigned)dev->bus, (unsigned)dev->slot,
                                         (unsigned)dev->func, base);
                    nic_base[found] = base;
                    nic_bus[found]  = dev->bus;
                    nic_slot[found] = dev->slot;
                    nic_func[found] = dev->func;
                    found++;
                }
            }
        }

        if (found > 0) {
            /* Assign roles BEFORE bring-up, so the loop below can skip the
             * NICs that belong to user drivers. Command line first
             * (`nic0=both nic1=none` — grub.cfg reserves NIC #1 for
             * drv.e1000.0); enumeration order only when none was given. */
            if (e1000_assign_roles(found, boot_params_cmdline()))
                kernel_serial_print("[NET] NIC roles taken from the command line.\n");
            else if (found > 1)
                kernel_serial_print("[NET] NIC roles by enumeration order "
                                    "(no nicN= given): nic0=mgmt nic1=cluster.\n");
            int up = 0;
            for (int i = 0; i < found; i++) {
                if (e1000_nic_roles(i) != (uint8_t)NIC_ROLE_NONE) {
                    e1000_init_pci(i, nic_base[i], nic_bus[i], nic_slot[i],
                                   nic_func[i], e1000_nic_roles(i));
                    up++;
                } else {
                    /* Role-less NIC: never programmed or polled by this
                     * stack — handed to the user driver sidecar. */
                    e1000_driver_handoff_pci(i, nic_base[i], nic_bus[i],
                                             nic_slot[i], nic_func[i]);
                }
            }
            if (up > 0) {
                net_init();   // sends gratuitous ARP
                dhcp_start(); // DISCOVER → OFFER → REQUEST → ACK; updates net_my_ip
            }
            kernel_serial_printf(
                "[NET] %d e1000 interface(s) online, %d reserved for user drivers.\n",
                up, found - up);
        } else {
            kernel_serial_print("[NET] e1000 not found — network disabled.\n");
        }
    }
    // ── 7b. NVMe PCI scan + I/O queue + stream persistence ────────────────
    {
        for (int d = 0; d < pci_dev_count; d++) {
            struct pci_dev_desc* dev = &pci_devs[d];
            // NVMe class code = 0x01 0x08 0x02 (bits 31:8 of class register)
            if (dev->base_cls == 0x01 && dev->sub_cls == 0x08 && dev->prog_if == 0x02) {
                uint32_t bar0 = pci_read_config(dev->bus, dev->slot, dev->func, 0x10);
                uint32_t bar1 = pci_read_config(dev->bus, dev->slot, dev->func, 0x14);
                int is64 = ((bar0 & 0x06) == 0x04);
                uint64_t nvme_mmio = (uint64_t)(bar0 & 0xFFFFF000UL);
                if (is64) nvme_mmio |= ((uint64_t)(bar1) << 32);
                kernel_serial_printf("[NVME] Controller at PCI bus %u slot %u func %u MMIO 0x%lx\n",
                                      (unsigned)dev->bus, (unsigned)dev->slot,
                                      (unsigned)dev->func, nvme_mmio);
                if (nvme_mmio && nvme_mmio < 0x100000000ULL) {
                    // Address is within the 4 GiB identity map — safe to access
                    if (init_nvme_controller(nvme_mmio)) {
                        kernel_serial_print("[NVME] Admin queue ready.\n");
                        // Navigator-Parity Gap Roadmap Phase 2: only needs the
                        // admin queue (not the I/O queue below), so this runs
                        // unconditionally here rather than nested inside the
                        // nvme_io_init() branch -- gives real disk-capacity
                        // reporting even in the (currently unseen but
                        // possible) case where I/O queue setup itself fails.
                        nvme_identify_namespace(1);
                        if (nvme_io_init()) {
                            persist_restore_all();  // restore L2 catalog/records/schemas/programs
                            stream_init();
                        } else {
                            kernel_serial_print("[NVME] I/O queue setup failed; stream cold start.\n");
                            stream_init();
                        }
                    } else {
                        kernel_serial_print("[NVME] Controller init failed; stream cold start.\n");
                        stream_init();
                    }
                } else {
                    kernel_serial_printf("[NVME] MMIO above 4 GiB (0x%lx) \u2014 stream cold start.\n",
                                         nvme_mmio);
                    stream_init();
                }
                break;
            }
        }
    }

    // ── 7c-ante. QEMU-SLS Phase 2: restore translation cache ─────────────────
    qemu_sls_tcache_init();
    qemu_sls_pgo_init();
    qemu_sls_vm_init();

    // ── 7c. Seed default demo-account authority roles ──────────────────────
    // Must run after persist_restore_all() above (step 7b), not from
    // auth_init() (step 4f) -- see auth_seed_default_roles()'s own comment
    // for why: role_table[] is restored by the same persist mechanism as
    // object_catalog[], so seeding it any earlier would just get overwritten
    // by that restore. Fixes catalog_check_access() silently treating every
    // demo account as ROLE_GUEST (its default for an unregistered uid),
    // which denied vector-store/table writes even for dave's DB_ADMIN token.
    auth_seed_default_roles();

    // ── 7d-ante. POSIX-Environments E1: the control-plane pseudo-process ────
    // A unified boot (`unified=1`) runs the Ring-0 foreground loop below and
    // the Phase-5 sidecar world in the same boot. That only works if the
    // foreground loop can hand the CPU to Ring-3 work and get it back, which
    // needs the loop recorded as a schedulable context BEFORE the init sidecar
    // is created (launch_init_sidecar leaves init runnable instead of entering
    // it). No flag, no descriptor: kernel_yield_to_ring3() is then a no-op and
    // every other boot mode is byte-for-byte unchanged.
    if (boot_params_unified_mode()) {
        proc_control_plane_init();
        /* Tell every sidecar created from here on that the kernel owns the
         * hardware in this boot (the BIB's UNIFIED flag; init reads it and
         * keeps to the software-only part of its spawn chain). */
        cap_set_bib_flags(SIDECAR_BIB_FLAG_UNIFIED);
        /* Announced here rather than left to the sidecar to confirm: this
         * line is kernel TX, so it is written whole by the kernel's own
         * serializer, whereas a sidecar's log line travels through its
         * console channel to whichever core drains it. The boot guards read
         * the serial log, so the kernel-side statement of the flag is the
         * one that can be asserted without racing the sidecar world's
         * output (tests/unified_boot_check.sh asserts this line; init's
         * HAVING READ it is asserted there by the hardware half of the
         * spawn chain staying unspawned). */
        kernel_serial_printf(
            "[E1] BIB v%u flags=0x%x (UNIFIED) written into every sidecar's "
            "boot info block\n",
            (unsigned)SIDECAR_BIB_VERSION,
            (unsigned)SIDECAR_BIB_FLAG_UNIFIED);
        /* Device ownership in unified mode: the kernel keeps the console as
         * well as the NICs (step 7 assigned the NIC roles), so typed input
         * belongs to this loop — the console service must stop forwarding it
         * into sidecars or every keystroke would be delivered twice. */
        console_service_set_input_forward(0);
    }

    // ── 7d. Sidecar subsystem: boot image + init sidecar launch ─────────────
    // Phase 5 (self-hosted): reserve the boot-image span, copy the init/DM
    // images to their declared addresses, build the device registry, and
    // create the init sidecar (which then spawns the Device Manager at
    // runtime via SYS_SLS_CREATE_SIDECAR). Non-fatal: with no initrd the
    // kernel boots as before.
    //
    // E1: in unified mode this RETURNS with init left runnable — the sidecar
    // world is now the second half of a shared boot rather than the boot
    // itself. In every other mode it never returns while init runs.
    launch_init_sidecar();

    kernel_serial_print(
        "----------------------------------------------------------------------------------\n"
        "[SLS] System ready. Launching secure shell...\n"
        "----------------------------------------------------------------------------------\n");

    // ── 8. HTTP server runs on Core 1 alongside the flush/service loop ─────────
    // In the current build the BSP runs the shell; Core 1 already runs
    // microkernel_service_poll() from smp.c.  Kick the HTTP server on the BSP
    // as a foreground loop only if the NIC is present; otherwise fall through
    // to the shell.
    /* Was `if (e1000_mmio_base)`, a global the driver no longer keeps now
     * that it holds one struct per interface. Same question, asked of the
     * driver instead of a variable it happened to export. */
    if (e1000_nic_count() > 0) {
        http_server_run();  // does not return — serves REST API on port 3000
    }

    // Phase 5 self-hosted: with an initrd the sidecars own the console —
    // the AP core's console_service_tick drains their channels to serial
    // and forwards typed input back. The legacy shell's blocking
    // read_line() would steal every serial byte from that path (typed
    // input echoed twice/garbled, or never reaching the sidecar), so the
    // BSP idles instead of entering it. The LAPIC timer on this core
    // still fires console_service_tick as the uniprocessor fallback, and
    // the AP core's service poll handles it on SMP boots.
    //
    // E1: the unified boot is the exception, and the reason it needed a new
    // mode. There the sidecars do NOT own the console (the control plane
    // above does), and idling here would park the boot's only Ring-0 context
    // with nobody left to schedule Ring-3 work: the ring-3 timer path needs
    // Ring-3 code to interrupt, so with the BSP hlt-ing forever the sidecar
    // world would never run at all. Falling through keeps the foreground
    // loop alive — and it is the loop itself that shares the CPU, by
    // yielding.
    if (boot_image_loaded() && !boot_params_unified_mode()) {
        for (;;) __asm__ volatile("hlt");
    }

    // ── Shell (does not return) ─────────────────────────────────────────────
    sls_shell_loop();
}