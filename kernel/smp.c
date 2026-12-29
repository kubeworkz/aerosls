#include <stdint.h>
#include <stddef.h>
#include "../arch/x86/lapic.h"
#include "../arch/x86/gdt.h"
#include "../arch/x86/idt.h"   /* idt_load_this_cpu: an AP must load the IDT */
#include "microkernel.h"
#include "smp.h"
#include "console_service.h"  /* deferred uniprocessor console drain */
#include "cap.h"             /* cap_irq_drain_pending (ISR → process-context) */
#include "frame_pool.h"      /* contiguous frame allocation for the AP stack */
#include "partition.h"       /* PARTITION_SYSTEM */
#include "kernel_stack.h"    /* shared kernel stack geometry */

extern void ap_kernel_main(void);
extern void flush_daemon_tick(void);
extern void qemu_sls_pgo_scan_tick(void);
extern void kernel_sleep_ticks(uint32_t ticks);
extern void kernel_serial_print(const char* s);
extern void kernel_serial_printf(const char* fmt, ...);
extern volatile uint64_t kernel_tick_counter;

extern uint8_t trampoline_start;
extern uint8_t trampoline_end;
extern struct GDTPointer gdt_ptr;

/* The AP's 32-bit phase cannot consume the kernel's 10-byte long-mode GDT
 * pointer: `lgdt` with a 32-bit operand size reads only six bytes (limit +
 * base low 32). The kernel GDT lives at 0xFFFF8000_0000_00xx, so that read
 * loaded base 0x80 — the low half of the high VA — and the AP's first far
 * jump used garbage descriptors, #GP'd, then triple-faulted through the
 * reset IDTR (QEMU trace: GDT=00000000_00000080, IDT=0, v=0d, v=08,
 * Triple fault). Put a byte copy of the real table in low memory and give
 * the trampoline a six-byte pointer to it; the copy keeps the same 64-bit
 * code/data descriptors, so the AP can enter and stay in long mode. */
#define AP_GDT_LOW_ADDR 0x07400u

// Global tracking structure used for multicore handshakes
volatile uint32_t ap_bootstrap_lock = 0;

/* Set by each AP after it finishes its local init, encoded as APIC ID + 1 so
 * APIC id 0 is distinguishable from the reset value 0. The BSP resets it
 * before each target and waits for that exact target id; this lets one AP
 * come up at a time while ap_bootstrap_lock stays set once any AP is online. */
static volatile uint32_t g_ap_started_apic_id = 0;

/* Exactly one AP drives the shared service loop. The flush daemon, service
 * poll and deferred-IRQ drain are single-driver work: running them from every
 * AP lets two cores touch the same sidecar/process state and can kill Ring-3
 * processes with page faults. The first AP to finish init claims this flag;
 * all later APs stay online but idle. */
static uint32_t g_ap_service_leader = 0;

/* The BSP's own local APIC id, read from hardware at boot. Firmware can
 * assign the BSP any id; assuming 0 made smp_on_bsp() false on a real
 * machine whose BSP is not id 0. */
static uint8_t g_bsp_apic_id = 0;
static int g_bsp_apic_id_valid = 0;

void smp_init_bsp_apic_id(void) {
    g_bsp_apic_id = (uint8_t)((lapic_read(LAPIC_REG_ID) >> 24) & 0xFFu);
    g_bsp_apic_id_valid = 1;
}

uint8_t smp_bsp_apic_id(void) {
    if (!g_bsp_apic_id_valid) smp_init_bsp_apic_id();
    return g_bsp_apic_id;
}

uint8_t smp_pick_ap_apic_id(void) {
    uint8_t bsp = smp_bsp_apic_id();
    /* QEMU and most PCs put the BSP at id 0 and an AP at 1. If firmware
     * gave the BSP another id, target 0 instead so Core 1 is never the BSP
     * itself. */
    return (bsp == 0) ? 1u : 0u;
}

uint32_t smp_ap_start_marker(uint8_t apic_id) {
    return (uint32_t)apic_id + 1u;
}

void smp_ap_begin_start(void) {
    __atomic_store_n(&g_ap_started_apic_id, 0, __ATOMIC_SEQ_CST);
}

void smp_ap_complete_start(uint8_t apic_id) {
    __atomic_store_n(&ap_bootstrap_lock, 1, __ATOMIC_SEQ_CST);
    __atomic_store_n(&g_ap_started_apic_id,
                     smp_ap_start_marker(apic_id), __ATOMIC_SEQ_CST);
}

int smp_ap_start_done(uint8_t target_apic_id) {
    return __atomic_load_n(&g_ap_started_apic_id, __ATOMIC_SEQ_CST) ==
           smp_ap_start_marker(target_apic_id);
}

int smp_ap_claim_service_leader(void) {
    return __atomic_exchange_n(&g_ap_service_leader, 1u,
                               __ATOMIC_SEQ_CST) == 0;
}

void smp_reset_for_test(void) {
    ap_bootstrap_lock = 0;
    g_ap_started_apic_id = 0;
    g_ap_service_leader = 0;
    g_bsp_apic_id = 0;
    g_bsp_apic_id_valid = 0;
}

int boot_application_processors(uint8_t target_apic_id) {
    // 1. Copy our flat assembly binary payload to physical target location 0x08000
    uint8_t* dest = (uint8_t*)0x08000;
    uint8_t* src  = &trampoline_start;
    size_t size   = &trampoline_end - &trampoline_start;
    for (size_t i = 0; i < size; i++) dest[i] = src[i];

    // 2. Populate communication variables used by the trampoline script
    uint64_t current_cr3;
    __asm__ volatile("mov %%cr3, %0" : "=r"(current_cr3));
    *(volatile uint32_t*)(0x07000) = (uint32_t)current_cr3;

    /* The trampoline's 32-bit `lgdt [0x07010]` reads a SIX-byte pointer
     * (limit + 32-bit base), not the kernel's packed 10-byte long-mode
     * descriptor. Copy the GDT CONTENTS down to AP_GDT_LOW_ADDR and publish
     * a 32-bit-compatible pointer to that copy. */
    {
        volatile uint8_t* gdt_low = (volatile uint8_t*)AP_GDT_LOW_ADDR;
        const uint8_t* gdt_src = (const uint8_t*)(uintptr_t)gdt_ptr.base;
        for (uint16_t gi = 0; gi <= gdt_ptr.limit; gi++)
            gdt_low[gi] = gdt_src[gi];
        *(volatile uint16_t*)(0x07010) = gdt_ptr.limit;
        *(volatile uint32_t*)(0x07012) = (uint32_t)AP_GDT_LOW_ADDR;
    }

    *(volatile uint64_t*)(0x07020) = (uint64_t)ap_kernel_main;

    /* Allocate an isolated 16 KiB (KERNEL_STACK_PAGES contiguous frames)
     * stack for the incoming AP thread. The old single 4 KiB frame was
     * smaller than the 8 KiB task stack that overflowed on the
     * signal-delivery path, and ap_kernel_main() calls real service
     * routines on this stack. */
    uint64_t ap_stack = allocate_contiguous_frames_for_partition(
        PARTITION_SYSTEM, KERNEL_STACK_PAGES, 1);
    if (!ap_stack) {
        kernel_serial_print(
            "[SMP] AP stack allocation failed -- running UNIPROCESSOR.\n");
        return 0;
    }
    *(volatile uint64_t*)(0x07030) = ap_stack + KERNEL_STACK_BYTES; // Stack grows downwards

    // Reset the per-target handshake without clearing the online flag: once
    // one AP is running, smp_ap_online() must stay true while later APs boot.
    smp_ap_begin_start();

    // 3. Issue the INIT IPI command sequence via the Interrupt Command Registers (ICR)
    // Select targeted APIC ID, specify Init delivery mode (0x500), assert edge trigger
    lapic_write(LAPIC_REG_ICR_HIGH, (uint32_t)target_apic_id << 24);
    lapic_write(LAPIC_REG_ICR_LOW,  0x00004500);

    kernel_sleep_ticks(10); // Wait 10ms for hardware initialization loops

    // 4. Issue the STARTUP IPI (SIPI) command sequence
    // Vector 0x08 maps directly down to address location: 0x08 * 4096 = 0x08000
    lapic_write(LAPIC_REG_ICR_HIGH, (uint32_t)target_apic_id << 24);
    lapic_write(LAPIC_REG_ICR_LOW,  0x00004608); 

    /* Wait for the AP to enter ap_kernel_main and set the flag -- but with
     * a deadline. This was an unbounded `while (ap_bootstrap_lock == 0)`
     * spin, which meant that booting with `-smp 1` (no APIC id 1 to answer
     * the SIPI) hung the kernel here forever, silently, before any of the
     * subsystems below had started. A machine with one CPU is a supported
     * configuration; failing to find a second one is not an error. */
    uint64_t deadline = kernel_tick_counter + AP_BOOT_TIMEOUT_TICKS;
    while (!smp_ap_start_done(target_apic_id)) {
        if (kernel_tick_counter >= deadline) {
            kernel_serial_printf(
                "[SMP] AP at APIC id %u did not answer within %u ticks -- "
                "continuing without it.\n",
                (unsigned)target_apic_id, (unsigned)AP_BOOT_TIMEOUT_TICKS);
            return 0;
        }
        __asm__ volatile("pause");
    }
    return 1;
}

int smp_ap_online(void) {
    return __atomic_load_n(&ap_bootstrap_lock, __ATOMIC_SEQ_CST) != 0;
}

/* Strong override of process.c's weak default (the cap.c convention): is
 * THIS core the BSP? Only the BSP arms the syscall MSRs — EFER.SCE, STAR,
 * LSTAR and the per-core GS bases, all written once by syscall_gate_init()
 * (kernel.c) — and only it runs the Ring-3 scheduler (the timer ISR's
 * schedule_ring3, the control plane's kernel_yield_to_ring3).
 * process_find_current() consults this before answering "who is running":
 * without the gate, an AP's service poll (this file's ap_kernel_main loop)
 * reaches cap_send_msg -> cap_wake_chan -> cap_maybe_handoff, finds THE
 * BSP'S RUNNING PROCESS in the shared proc_table, switches to the woken
 * peer on this core, and the resume's sysretq #UDs — EFER.SCE is clear on
 * every AP. Caught live: three L5 arms died one line after a
 * `[CAP] send handoff:` print; -d int showed #UD at
 * syscall_return_path+3 with EFER=0x500 (SCE clear) and
 * RSP=f000ff53f000ff53, then #GP, then the triple fault. Compare the live
 * LAPIC id against the BSP id recorded at boot; a real BSP is not always
 * APIC id 0. */
int smp_on_bsp(void) {
    uint8_t live_id = (uint8_t)((lapic_read(LAPIC_REG_ID) >> 24) & 0xFFu);
    return live_id == smp_bsp_apic_id();
}

void smp_uniprocessor_tick(void) {
    /* Checked live, not latched at boot: if an AP turns up late -- past the
     * timeout -- it resumes ownership of this work and the BSP stops, so
     * the two can never both be driving it. */
    if (smp_ap_online()) return;

    static uint64_t next_due = 0;
    if (kernel_tick_counter < next_due) return;
    next_due = kernel_tick_counter + SMP_UNI_TICK_INTERVAL;

    flush_daemon_tick();
    microkernel_service_poll();
    qemu_sls_pgo_scan_tick();
    /* Uniprocessor fallback for the console drain: the timer ISR only
     * latches console_service_irq_defer()'s pending flag (running the
     * drain inside the IRQ deadlocks on cap spinlocks — see
     * console_service.h). This is the process-context consumer; on SMP
     * boots the AP's microkernel_service_poll already covers the drain. */
    console_service_deferred_tick();
    /* Device-IRQ delivery: the ISR stubs only latch pending vectors (they
     * must not take cap spinlocks); this drains them in process context.
     * Same reasoning as the console deferral above. */
    cap_irq_drain_pending();
}

// Entered by every AP leaving the trampoline. One AP leads the service loop;
// the others stay online in an idle loop.
void ap_kernel_main(void) {
    /* ─── FIRST, before anything can fault or be interrupted ─────────────
     * A core leaving the trampoline still carries the RESET IDTR (base 0,
     * limit 0xFFFF): the trampoline `cli`s, and the only `lidt` in the tree is
     * init_idt()'s, which ran on the BSP. init_local_apic_registers() below
     * then ends with `sti`. So this core would run kernel code with interrupts
     * enabled and NO interrupt table -- and the first exception, or the first
     * maskable interrupt routed here, fetches its "gate" out of physical
     * address 0 (boot/real-mode code, not descriptors), so the #NP/#DF chain
     * ends in a triple fault.
     *
     * A triple fault is a machine reset: with -no-reboot QEMU EXITS, printing
     * nothing, and the serial log simply stops -- no [FAULT], no panic. That is
     * the shape of the boot failure this call was added for (log ending at
     * `[IRQ] unmask vector 36: pin 4`, QEMU gone before the prompt). Confirmed
     * against the running guest before the fix: the QEMU monitor read the AP's
     * IDTR as `0000000000000000 0000ffff` while it was executing this very
     * loop with IF=1 (RFLAGS=0x297), against the BSP's `... 00000fff`, and a
     * single IPI aimed at that core has been shown to kill the machine.
     *
     * The table is shared and read-only in the identity-mapped kernel image, so
     * loading it here costs one instruction and needs no per-core copy. */
    idt_load_this_cpu();

    // Reload local core segment references
    init_local_apic_registers();

    // Claim the service-loop role before signalling the BSP, so the first AP
    // started is the one leader and later APs cannot race into the loop.
    int is_leader = smp_ap_claim_service_leader();

    // Atomically signal the BSP that this core has initialized successfully.
    // The online flag stays set once any AP is up; the per-target id lets the
    // BSP wait for this specific AP to finish booting.
    uint32_t my_apic_id = (lapic_read(LAPIC_REG_ID) >> 24) & 0xFFu;
    if (is_leader)
        kernel_serial_printf("[SMP] service-loop leader: APIC id %u\n",
                             (unsigned)my_apic_id);
    smp_ap_complete_start((uint8_t)my_apic_id);
    kernel_serial_printf("[SMP] AP online: APIC id %u\n",
                         (unsigned)my_apic_id);

    if (!is_leader) {
        /* Online and available, but not a second driver for shared state. */
        while (1) __asm__ volatile("pause");
    }

    // Combined loop: dirty-page flush + microkernel service bus poll.
    // ONE tick per iteration: this loop is the deferred-IRQ drainer, so
    // its cadence IS the driver-SDK notification latency. At 10 ticks a
    // tick-bound wait (deadline 1-5 ticks) can expire several times
    // between refills — the irqtest probe's phase-1/3 waits starved and
    // the phase-4 storm windows stretched the boot past CI's budget
    // (caught live: 4/4 boots PASS at 300s but silence-gap "wedges" at
    // 120s). Every loop body step is a cheap no-op when idle, so the
    // faster cadence costs nothing but latency where it matters.
    while (1) {
        flush_daemon_tick();
        microkernel_service_poll();
        cap_irq_drain_pending();
        qemu_sls_pgo_scan_tick();
        kernel_sleep_ticks(1);
    }
}