/*
 * acpi_madt_host_test.c — synthetic ACPI MADT parsing.
 *
 * ─── What this pins ───────────────────────────────────────────────────────
 * The MADT parser must choose Core 1 from the real enabled local APIC list,
 * not from the old 0/1 fallback. The table layouts are built by hand here:
 * an RSDP, an XSDT or RSDT, and a MADT with local APIC entries. The tables
 * live below 4 GiB because the parser takes physical 32-bit addresses, as
 * the boot path does.
 *
 * The BSP ID in scenario 1 is 5, not 0. That is the point: a real MADT can
 * list the BSP anywhere, and Core 1 must still be an enabled APIC ID that is
 * not the BSP. Scenario 3 has a valid RSDP and root table but no MADT, and
 * checks that the parser returns no AP so the caller can use its fallback.
 *
 * kernel/acpi_madt.c is the real parser and arch/x86/lapic.c is the real
 * runtime base storage. kernel_serial_print/printf are stubs because a host
 * process has no COM1.
 *
 * Build and run:
 *   gcc -Wall -Wextra -std=c11 -I . -I kernel -I arch/x86 \
 *       -o /tmp/acpi_madt_host_test \
 *       tests/acpi_madt_host_test.c kernel/acpi_madt.c arch/x86/lapic.c
 *   /tmp/acpi_madt_host_test
 */
#define _GNU_SOURCE
#include "kernel/acpi_madt.h"
#include "arch/x86/lapic.h"
#include "arch/x86/multiboot2.h"
#include <stdio.h>
#include <stdint.h>
#include <string.h>
#include <sys/mman.h>

void kernel_serial_print(const char* s) { (void)s; }
void kernel_serial_printf(const char* fmt, ...) { (void)fmt; }

static int checks_passed = 0;
static int checks_failed = 0;
#define CHECK(cond, msg) do { \
    if (!(cond)) { printf("FAIL: %s\n", msg); checks_failed++; } \
    else         { printf("ok:   %s\n", msg); checks_passed++; } \
} while (0)

#define REGION_SIZE 0x4000
#define MB2_OFF     0x0000
#define RSDP_OFF    0x0200
#define XSDT_OFF    0x0400
#define RSDT_OFF    0x0600
#define MADT_OFF    0x0800
#define MADT2_OFF   0x0A00
#define EMPTY_XSDT_OFF 0x0C00

static uint8_t* mem;

static uint32_t lo(const void* p) {
    return (uint32_t)(uintptr_t)p;
}

static void put32(uint8_t* p, uint32_t v) {
    p[0] = (uint8_t)v;
    p[1] = (uint8_t)(v >> 8);
    p[2] = (uint8_t)(v >> 16);
    p[3] = (uint8_t)(v >> 24);
}

static void put64(uint8_t* p, uint64_t v) {
    put32(p, (uint32_t)v);
    put32(p + 4, (uint32_t)(v >> 32));
}

static void acpi_checksum(uint8_t* p, uint32_t len, uint32_t off) {
    uint8_t sum = 0;
    p[off] = 0;
    for (uint32_t i = 0; i < len; i++) sum = (uint8_t)(sum + p[i]);
    p[off] = (uint8_t)(0u - sum);
}

static void sdt_begin(uint8_t* p, const char* sig, uint32_t len, uint8_t rev) {
    memset(p, 0, len);
    memcpy(p, sig, 4);
    put32(p + 4, len);
    p[8] = rev;
    p[9] = 0;
}

static void build_rsdp_v1(uint8_t* p, uint32_t rsdt_addr) {
    memset(p, 0, 20);
    memcpy(p, "RSD PTR ", 8);
    p[15] = 0;
    put32(p + 16, rsdt_addr);
    acpi_checksum(p, 20, 8);
}

static void build_rsdp_v2(uint8_t* p, uint32_t rsdt_addr, uint32_t xsdt_addr) {
    memset(p, 0, 36);
    memcpy(p, "RSD PTR ", 8);
    p[15] = 2;
    put32(p + 16, rsdt_addr);
    put32(p + 20, 36);
    put64(p + 24, xsdt_addr);
    acpi_checksum(p, 20, 8);
    acpi_checksum(p, 36, 32);
}

static void build_xsdt(uint8_t* p, uint32_t table_addr) {
    sdt_begin(p, "XSDT", 36 + 8, 1);
    put64(p + 36, table_addr);
    acpi_checksum(p, 36 + 8, 9);
}

static void build_empty_xsdt(uint8_t* p) {
    sdt_begin(p, "XSDT", 36, 1);
    acpi_checksum(p, 36, 9);
}

static void build_rsdt(uint8_t* p, uint32_t table_addr) {
    sdt_begin(p, "RSDT", 36 + 4, 1);
    put32(p + 36, table_addr);
    acpi_checksum(p, 36 + 4, 9);
}

static uint32_t build_madt(uint8_t* p, uint32_t lapic_base,
                           uint8_t bsp_id, uint8_t ap_id,
                           uint8_t disabled_id) {
    const uint32_t len = 44 + 3 * 8;
    sdt_begin(p, "APIC", len, 4);
    put32(p + 36, lapic_base);
    put32(p + 40, 1u);                 /* PCAT_COMPAT */
    /* type 0, length 8: processor UID, APIC ID, flags */
    p[44 + 0] = 0; p[44 + 1] = 8; p[44 + 2] = 0; p[44 + 3] = bsp_id;
    put32(p + 44 + 4, 1u);             /* enabled */
    p[52 + 0] = 0; p[52 + 1] = 8; p[52 + 2] = 1; p[52 + 3] = ap_id;
    put32(p + 52 + 4, 1u);             /* enabled */
    p[60 + 0] = 0; p[60 + 1] = 8; p[60 + 2] = 2; p[60 + 3] = disabled_id;
    put32(p + 60 + 4, 0u);             /* disabled: must not be collected */
    acpi_checksum(p, len, 9);
    return len;
}

/* Build a Multiboot2 info block whose ACPI tag carries a copy of the RSDP. */
static uint32_t build_mb2(uint32_t rsdp_addr, int rsdp_v2) {
    memset(mem + MB2_OFF, 0, 0x100);
    struct mb2_info* info = (struct mb2_info*)(mem + MB2_OFF);
    struct mb2_tag* tag = (struct mb2_tag*)(mem + MB2_OFF + sizeof(*info));
    uint32_t rsdp_len = rsdp_v2 ? 36u : 20u;
    tag->type = rsdp_v2 ? MB2_TAG_ACPI_NEW : MB2_TAG_ACPI_OLD;
    tag->size = (uint32_t)sizeof(*tag) + rsdp_len;
    memcpy((uint8_t*)tag + sizeof(*tag),
           (const void*)(uintptr_t)rsdp_addr, rsdp_len);
    uint32_t adv = (tag->size + 7u) & ~7u;
    struct mb2_tag* end = (struct mb2_tag*)((uint8_t*)tag + adv);
    end->type = MB2_TAG_END;
    end->size = (uint32_t)sizeof(*end);
    info->total_size = (uint32_t)((uint8_t*)(end + 1) - (uint8_t*)info);
    return lo(info);
}

int main(void) {
    mem = mmap(NULL, REGION_SIZE, PROT_READ | PROT_WRITE,
               MAP_PRIVATE | MAP_ANONYMOUS | MAP_32BIT, -1, 0);
    if (mem == MAP_FAILED || (uintptr_t)mem > 0xFFFFFFFFull) {
        printf("FAIL: MAP_32BIT unavailable -- synthetic ACPI tables must be "
               "below 4 GiB\n");
        return 1;
    }

    /* ─── 1: XSDT + MADT, BSP is not APIC id 0 ─────────────────────────── */
    memset(mem, 0, REGION_SIZE);
    build_madt(mem + MADT_OFF, 0xFEC80000u, 5, 12, 7);
    build_xsdt(mem + XSDT_OFF, lo(mem + MADT_OFF));
    build_rsdp_v2(mem + RSDP_OFF, 0, lo(mem + XSDT_OFF));
    uint32_t mb2 = build_mb2(lo(mem + RSDP_OFF), 1);

    acpi_madt_reset_for_test();
    acpi_madt_init((uint32_t)MULTIBOOT2_MAGIC, mb2);
    uint8_t picked = 0;
    CHECK(acpi_madt_cpu_count() == 2,
          "MADT collects the two enabled CPUs and skips the disabled one");
    uint8_t listed = 0;
    CHECK(acpi_madt_apic_id_at(0, &listed) == 1 && listed == 5,
          "MADT CPU list exposes entry 0 as APIC id 5");
    CHECK(acpi_madt_apic_id_at(1, &listed) == 1 && listed == 12,
          "MADT CPU list exposes entry 1 as APIC id 12");
    CHECK(acpi_madt_apic_id_at(2, &listed) == 0,
          "MADT CPU list rejects an out-of-range index");
    CHECK(acpi_madt_lapic_base() == 0xFEC80000u,
          "MADT exposes its own local APIC base, not the hardcoded one");
    lapic_set_base(LAPIC_BASE_DEFAULT);
    lapic_set_base(acpi_madt_lapic_base());
    CHECK(lapic_base() == 0xFEC80000u,
          "runtime LAPIC accessors use the base from the MADT");
    CHECK(acpi_madt_pick_ap(5, &picked) == 1 && picked == 12,
          "nonzero BSP 5: Core 1 is APIC id 12 from the MADT list");
    CHECK(acpi_madt_pick_ap(12, &picked) == 1 && picked == 5,
          "choosing from APIC id 12 returns the other real CPU, id 5");

    /* ─── 2: RSDT + MADT, a second nonzero BSP ─────────────────────────── */
    memset(mem, 0, REGION_SIZE);
    build_madt(mem + MADT2_OFF, 0xFEE00000u, 7, 2, 9);
    build_rsdt(mem + RSDT_OFF, lo(mem + MADT2_OFF));
    build_rsdp_v1(mem + RSDP_OFF, lo(mem + RSDT_OFF));
    mb2 = build_mb2(lo(mem + RSDP_OFF), 0);

    acpi_madt_reset_for_test();
    acpi_madt_init((uint32_t)MULTIBOOT2_MAGIC, mb2);
    picked = 0;
    CHECK(acpi_madt_cpu_count() == 2, "RSDT path also finds the enabled CPUs");
    CHECK(acpi_madt_pick_ap(7, &picked) == 1 && picked == 2,
          "nonzero BSP 7: Core 1 is APIC id 2 from the RSDT-backed MADT");

    /* ─── 3: no MADT at all: caller must use its fallback ───────────────── */
    memset(mem, 0, REGION_SIZE);
    build_empty_xsdt(mem + EMPTY_XSDT_OFF);
    build_rsdp_v2(mem + RSDP_OFF, 0, lo(mem + EMPTY_XSDT_OFF));
    mb2 = build_mb2(lo(mem + RSDP_OFF), 1);

    acpi_madt_reset_for_test();
    acpi_madt_init((uint32_t)MULTIBOOT2_MAGIC, mb2);
    picked = 0xAB;
    CHECK(acpi_madt_cpu_count() == 0,
          "a valid root table with no MADT leaves no CPUs to choose");
    CHECK(acpi_madt_pick_ap(5, &picked) == 0,
          "missing MADT returns no AP, so the kernel uses its fallback");
    CHECK(picked == 0xAB,
          "missing MADT does not overwrite the caller's output");
    CHECK(acpi_madt_lapic_base() == 0,
          "missing MADT reports no local APIC base");
    lapic_set_base(LAPIC_BASE_DEFAULT);
    lapic_set_base(acpi_madt_lapic_base());
    CHECK(lapic_base() == (uint32_t)LAPIC_BASE_DEFAULT,
          "missing MADT keeps the safe 0xFEE00000 fallback");
    lapic_set_base(0x12345678u);
    CHECK(lapic_base() == (uint32_t)LAPIC_BASE_DEFAULT,
          "an invalid MADT base cannot replace the fallback");

    printf("\n=== %d passed, %d failed ===\n", checks_passed, checks_failed);
    return checks_failed ? 1 : 0;
}
