/*
 * smp_uniprocessor_host_test.c — AP start handshake, service leader, and
 * running without an AP.
 *
 * ─── What this pins ───────────────────────────────────────────────────────
 * The BSP starts APs one at a time. Each target has a fresh handshake, and
 * only that target's APIC ID satisfies the wait; APIC ID 0 must still have a
 * nonzero marker. Once an AP is online, starting the next target must not
 * clear the online state.
 *
 * Every AP claims the service-loop role before it reports started. Only the
 * first claim succeeds; later APs stay online but do not run the shared
 * service loop.
 *
 * With no AP, the BSP runs flush_daemon_tick()/microkernel_service_poll().
 * The fallback is rate-limited and stops the moment an AP is online, so two
 * cores never drive the same service work.
 *
 * ─── What is real here, and what is not ───────────────────────────────────
 * The handshake, leader, smp_ap_online() and smp_uniprocessor_tick()
 * helpers are the REAL ones linked from kernel/smp.c.
 *
 * boot_application_processors() is NOT called: it writes the AP trampoline
 * to physical 0x08000, which a host process cannot map, reads CR3, and pokes
 * the LAPIC ICR. The bounded-wait scenarios drive the same real
 * smp_ap_start_done() predicate and deadline constant with a host-controlled
 * clock.
 *
 * Build and run:
 *   gcc -Wall -Wextra -std=c11 -I . -I kernel -I arch/x86 \
 *       -o /tmp/smp_uniprocessor_host_test \
 *       tests/smp_uniprocessor_host_test.c kernel/smp.c arch/x86/lapic.c
 *   /tmp/smp_uniprocessor_host_test
 */
#include "kernel/smp.h"
#include "arch/x86/gdt.h"
#include <stdio.h>
#include <stdint.h>

/* smp.c's AP tick calls into the QEMU-SLS PGO scanner. Stubbed rather than
 * linked: kernel/qemu_sls_pgo.c pulls in kernel/qemu_sls_tcache.c and onward,
 * and this file is about what the tick loop does with ONE cpu, not about
 * profile-guided optimisation. The stub counts calls so "the AP tick ran" stays
 * observable -- a stub that silently did nothing would let a tick loop that
 * never fires look identical to one that does. */
static int g_pgo_scan_ticks = 0;
void qemu_sls_pgo_scan_tick(void) { g_pgo_scan_ticks++; }

static int checks_passed = 0;
static int checks_failed = 0;
#define CHECK(cond, msg) do { \
    if (!(cond)) { printf("FAIL: %s\n", msg); checks_failed++; } \
    else         { printf("ok:   %s\n", msg); checks_passed++; } \
} while (0)

/* ─── what kernel/smp.c needs in order to link ─────────────────────────── */
volatile uint64_t kernel_tick_counter = 0;
extern volatile uint32_t ap_bootstrap_lock;   /* defined in smp.c */

/* The two pieces of work the fallback drives. Counting stubs -- the whole
 * question this file asks is "who calls these, and how often". */
static int flush_calls = 0;
static int poll_calls  = 0;
void flush_daemon_tick(void)        { flush_calls++; }
void microkernel_service_poll(void) { poll_calls++;  }

/* Process-context consumers smp.c's loops invoke but don't define. The ISR
 * deferral (console drain, device-IRQ delivery) lives in console_service.c
 * and cap.c, whose dependency trees this file deliberately does not link
 * — this test is about WHICH loop calls these and how often, not what the
 * consumers do. Counting stubs keep "the consumer ran" observable. */
static int console_defer_calls = 0;
static int irq_drain_calls     = 0;
void console_service_deferred_tick(void) { console_defer_calls++; }
void cap_irq_drain_pending(void)         { irq_drain_calls++;     }

/* Referenced by boot_application_processors()/ap_kernel_main(), neither of
 * which this test calls -- but the symbols must resolve. Real storage for
 * the trampoline bounds so the pointer arithmetic in smp.c stays defined. */
uint8_t  trampoline_start[16];
uint8_t  trampoline_end[1];
struct GDTPointer gdt_ptr;
void* allocate_physical_ram_frame(void) { return NULL; }
/* boot_application_processors() allocates its 16 KiB AP stack with the
 * contiguous allocator now; the test never calls it, but the symbol must
 * resolve. */
uint64_t allocate_contiguous_frames_for_partition(uint32_t partition_id,
                                                  uint64_t nframes,
                                                  uint64_t align_frames) {
    (void)partition_id; (void)nframes; (void)align_frames;
    return 0;
}
void  init_local_apic_registers(void) { }
/* ap_kernel_main() calls this first -- an AP must load the IDT before
 * init_local_apic_registers() enables interrupts on it (arch/x86/gdt.c's one
 * global TSS aside, the BSP's `lidt` was the only one in the tree). idt.c is
 * not linked here, so the symbol needs a definition the same way
 * init_local_apic_registers does above; that the call is FIRST is what
 * arch/x86/gdt.c's rsp0 and the boot experiment pin, not this test. */
void  idt_load_this_cpu(void) { }
void  lapic_write(uint32_t reg, uint32_t value) { (void)reg; (void)value; }
void  kernel_sleep_ticks(uint32_t ticks) { kernel_tick_counter += ticks; }
void  kernel_serial_print(const char* s) { (void)s; }
void  kernel_serial_printf(const char* fmt, ...) { (void)fmt; }

/* Drives the real per-target predicate with the same deadline and clock as
 * boot_application_processors(); the timer tick is advanced once per spin. */
static int ap_wait_for_target(uint8_t target, uint32_t max_spins,
                              uint32_t* spins_used) {
    uint64_t deadline = kernel_tick_counter + AP_BOOT_TIMEOUT_TICKS;
    uint32_t n = 0;
    while (!smp_ap_start_done(target)) {
        if (kernel_tick_counter >= deadline) { *spins_used = n; return 0; }
        kernel_tick_counter++;            /* the timer IRQ still fires */
        if (++n > max_spins) { *spins_used = n; return -1; }   /* hung */
    }
    *spins_used = n;
    return 1;
}

int main(void) {
    printf("=== SMP handshake and uniprocessor fallback "
           "(timeout %u ticks, cadence %u) ===\n\n",
           (unsigned)AP_BOOT_TIMEOUT_TICKS, (unsigned)SMP_UNI_TICK_INTERVAL);

    /* ═══ 1: the handshake is per target ═════════════════════════════════ */
    printf("-- 1: per-target AP start handshake --\n");
    {
        smp_reset_for_test();
        smp_ap_begin_start();
        CHECK(!smp_ap_start_done(1),
              "a fresh target wait is not satisfied before any AP answers");

        smp_ap_complete_start(2);
        CHECK(smp_ap_start_done(2), "APIC id 2 completion matches target 2");
        CHECK(!smp_ap_start_done(1),
              "another AP's completion does not satisfy target 1");
        CHECK(smp_ap_online(), "an AP completion sets the AP-online flag");

        smp_ap_begin_start();
        CHECK(!smp_ap_start_done(2),
              "starting target 1 clears the previous target's marker");
        CHECK(smp_ap_online(),
              "starting the next target keeps the AP-online flag set");

        smp_ap_complete_start(1);
        CHECK(smp_ap_start_done(1),
              "target 1 matches after APIC id 1 completes");
        CHECK(!smp_ap_start_done(2),
              "APIC id 1 completion does not still match target 2");

        smp_reset_for_test();
        smp_ap_begin_start();
        CHECK(smp_ap_start_marker(0) != 0,
              "APIC id 0 has a nonzero start marker");
        CHECK(!smp_ap_start_done(0),
              "APIC id 0 is not considered started before it answers");
        smp_ap_complete_start(0);
        CHECK(smp_ap_start_done(0),
              "APIC id 0 completion matches target 0");
        CHECK(!smp_ap_start_done(1),
              "APIC id 0 completion does not satisfy target 1");
    }

    /* ═══ 2: the bounded wait uses that target's answer ══════════════════ */
    printf("\n-- 2: bounded per-target wait --\n");
    {
        smp_reset_for_test();
        smp_ap_begin_start();
        kernel_tick_counter = 0;
        uint32_t spins = 0;
        int r = ap_wait_for_target(1, 1000000, &spins);
        CHECK(r != -1, "*** the wait TERMINATES when no AP answers ***");
        CHECK(r == 0, "...reporting that target 1 did not come up");
        CHECK(spins <= AP_BOOT_TIMEOUT_TICKS + 1,
              "...within the documented deadline, not eventually");
        CHECK(!smp_ap_online(), "no AP answered leaves AP-online clear");

        smp_reset_for_test();
        smp_ap_begin_start();
        kernel_tick_counter = 0;
        spins = 0;
        smp_ap_complete_start(2);         /* wrong target answers */
        r = ap_wait_for_target(1, 1000000, &spins);
        CHECK(r == 0,
              "a different AP's marker does not end the wait for target 1");
        CHECK(smp_ap_online(),
              "the wrong AP still marks AP-online while target 1 times out");

        smp_reset_for_test();
        smp_ap_begin_start();
        kernel_tick_counter = 0;
        spins = 0;
        smp_ap_complete_start(1);         /* target already answered */
        r = ap_wait_for_target(1, 1000, &spins);
        CHECK(r == 1, "the target AP's marker ends the wait");
        CHECK(spins == 0,
              "...without spinning when the target already completed");
    }

    /* ═══ 3: only one AP claims the service-loop leader role ═════════════ */
    printf("\n-- 3: single service-loop leader --\n");
    {
        smp_reset_for_test();
        smp_ap_begin_start();
        int leader = smp_ap_claim_service_leader();
        smp_ap_complete_start(1);
        CHECK(leader == 1, "the first AP claims the service-loop leader role");
        CHECK(smp_ap_claim_service_leader() == 0,
              "a second AP cannot claim the leader role");
        CHECK(smp_ap_start_done(1),
              "the first AP still completes its target handshake");

        smp_reset_for_test();
        int leaders = 0;
        int all_started = 1;
        const uint8_t ids[3] = { 1, 2, 3 };
        for (int i = 0; i < 3; i++) {
            smp_ap_begin_start();
            int is_leader = smp_ap_claim_service_leader();
            smp_ap_complete_start(ids[i]);
            if (is_leader) leaders++;
            if (!smp_ap_start_done(ids[i])) all_started = 0;
        }
        CHECK(leaders == 1,
              "among three started APs only one becomes service leader");
        CHECK(all_started,
              "each AP's own completion matches its target in the sequence");
    }

    /* ═══ 4: the fallback runs only without an AP ════════════════════════ */
    printf("\n-- 4: who drives the service loop --\n");
    {
        smp_reset_for_test();
        kernel_tick_counter = 10000;
        flush_calls = poll_calls = 0;

        smp_uniprocessor_tick();
        CHECK(flush_calls == 1 && poll_calls == 1,
              "*** with no AP, the BSP runs the flush daemon and service poll ***");

        /* Rate limiting: calling it every sweep of a 100 Hz loop must not
         * run the work every sweep. */
        for (int i = 0; i < 50; i++) smp_uniprocessor_tick();
        CHECK(poll_calls == 1,
              "*** 50 more calls in the same tick do NOT re-run it ***");

        kernel_tick_counter += SMP_UNI_TICK_INTERVAL - 1;
        smp_uniprocessor_tick();
        CHECK(poll_calls == 1, "one tick short of the interval, still not due");

        kernel_tick_counter += 1;
        smp_uniprocessor_tick();
        CHECK(poll_calls == 2, "*** at the interval it runs again ***");
    }

    /* ═══ 5: an AP taking over stops the fallback ════════════════════════ */
    printf("\n-- 5: a late AP takes the work back --\n");
    {
        smp_reset_for_test();
        kernel_tick_counter += 1000;
        flush_calls = poll_calls = 0;
        smp_uniprocessor_tick();
        CHECK(poll_calls == 1, "the BSP is driving");

        /* An AP that answered after the timeout starts its own loop. If the
         * BSP kept going too, both cores would call reconcile_tick() -- the
         * precise race the AP/BSP split exists to prevent. */
        smp_ap_complete_start(1);
        kernel_tick_counter += 10000;
        for (int i = 0; i < 100; i++) smp_uniprocessor_tick();
        CHECK(poll_calls == 1,
              "*** once an AP is online the BSP STOPS -- never two drivers ***");
        CHECK(flush_calls == 1, "...for the flush daemon too");

        /* And it is read live, so it can hand back again. */
        ap_bootstrap_lock = 0;
        kernel_tick_counter += 10000;
        smp_uniprocessor_tick();
        CHECK(poll_calls == 2,
              "*** ...and resumes if the AP goes away -- checked live, not latched ***");
    }

    /* ═══ 6: the constants are sane relative to each other ═══════════════ */
    printf("\n-- 6: constants --\n");
    {
        CHECK(AP_BOOT_TIMEOUT_TICKS > SMP_UNI_TICK_INTERVAL,
              "the boot deadline is longer than one service interval");
        CHECK(AP_BOOT_TIMEOUT_TICKS >= 100,
              "*** >= ~1 s at 100 Hz -- INIT/SIPI answers in microseconds, so a "
              "shorter deadline would risk calling a live AP dead ***");
        CHECK(SMP_UNI_TICK_INTERVAL == 10,
              "the fallback cadence matches the AP's own kernel_sleep_ticks(10)");
    }

    printf("\n=== %d passed, %d failed ===\n", checks_passed, checks_failed);
    return checks_failed ? 1 : 0;
}
