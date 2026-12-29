/* acpi_madt.c — minimal ACPI RSDP/RSDT/XSDT/MADT parser.
 *
 * Runs on the 0–4 GiB identity map, so physical table addresses are read
 * directly. Only the pieces needed for CPU discovery are parsed: local APIC
 * entries (type 0) and local x2APIC entries (type 9), enabled only.
 */
#include "acpi_madt.h"
#include "kernel_io.h"
#include "../arch/x86/multiboot2.h"

#define ACPI_MAX_APIC_IDS 64
#define ACPI_TABLE_MAX_LEN (1u << 20)
#define ACPI_RSDP_MAX_LEN 4096u

static uint8_t  g_apic_ids[ACPI_MAX_APIC_IDS];
static int      g_apic_count = 0;
static uint32_t g_lapic_base = 0;
static int      g_madt_initialized = 0;

static uint32_t acpi_rd32(const uint8_t* p) {
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) |
           ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

static uint64_t acpi_rd64(const uint8_t* p) {
    return (uint64_t)acpi_rd32(p) | ((uint64_t)acpi_rd32(p + 4) << 32);
}

static int acpi_sig4(const uint8_t* p, const char* s) {
    return p[0] == (uint8_t)s[0] && p[1] == (uint8_t)s[1] &&
           p[2] == (uint8_t)s[2] && p[3] == (uint8_t)s[3];
}

static int acpi_sig8(const uint8_t* p, const char* s) {
    for (int i = 0; i < 8; i++) if (p[i] != (uint8_t)s[i]) return 0;
    return 1;
}

static int acpi_checksum_ok(const uint8_t* p, uint32_t len) {
    uint8_t sum = 0;
    for (uint32_t i = 0; i < len; i++) sum = (uint8_t)(sum + p[i]);
    return sum == 0;
}

static int acpi_rsdp_valid(const uint8_t* p, uint32_t avail) {
    if (avail < 20 || !acpi_sig8(p, "RSD PTR ")) return 0;
    if (!acpi_checksum_ok(p, 20)) return 0;
    uint8_t rev = p[15];
    if (rev >= 2) {
        if (avail < 36) return 0;
        uint32_t len = acpi_rd32(p + 20);
        if (len < 36 || len > ACPI_RSDP_MAX_LEN || len > avail) return 0;
        if (!acpi_checksum_ok(p, len)) return 0;
    }
    return 1;
}

static const uint8_t* acpi_find_rsdp_legacy(void) {
    /* ACPI spec: first 1 KiB of EBDA, then the 0xE0000–0xFFFFF BIOS area,
     * both scanned on 16-byte boundaries for "RSD PTR ". */
    uint16_t seg = 0;
    __asm__ volatile("movw 0x40E, %0" : "=r"(seg));
    if (seg != 0) {
        uint64_t base = (uint64_t)seg << 4;
        if (base >= 0x80000 && base < 0xA0000) {
            uint64_t end = base + 1024;
            if (end > 0xA0000) end = 0xA0000;
            for (uint64_t a = base; a + 20 <= end; a += 16)
                if (acpi_rsdp_valid((const uint8_t*)(uintptr_t)a,
                                    (uint32_t)(end - a)))
                    return (const uint8_t*)(uintptr_t)a;
        }
    }
    for (uint64_t a = 0xE0000; a + 20 <= 0x100000; a += 16)
        if (acpi_rsdp_valid((const uint8_t*)(uintptr_t)a,
                            (uint32_t)(0x100000 - a)))
            return (const uint8_t*)(uintptr_t)a;
    return 0;
}

static const uint8_t* acpi_find_rsdp_mb2(uint32_t magic, uint32_t phys) {
    if (magic != (uint32_t)MULTIBOOT2_MAGIC || phys == 0) return 0;
    const struct mb2_info* info = (const struct mb2_info*)(uintptr_t)phys;
    if (info->total_size < sizeof(*info)) return 0;
    const struct mb2_tag* tag = (const struct mb2_tag*)(info + 1);
    const struct mb2_tag* end = (const struct mb2_tag*)(
        (const uint8_t*)(uintptr_t)phys + info->total_size);
    while (tag < end && tag->type != MB2_TAG_END) {
        if (tag->size < sizeof(*tag)) break;
        if ((tag->type == MB2_TAG_ACPI_OLD || tag->type == MB2_TAG_ACPI_NEW) &&
            tag->size >= sizeof(*tag) + 20) {
            const uint8_t* p = (const uint8_t*)tag + sizeof(*tag);
            uint32_t avail = tag->size - (uint32_t)sizeof(*tag);
            if (acpi_rsdp_valid(p, avail)) return p;
        }
        tag = mb2_tag_next(tag);
    }
    return 0;
}

static void acpi_add_apic_id(uint8_t id) {
    for (int i = 0; i < g_apic_count; i++)
        if (g_apic_ids[i] == id) return;
    if (g_apic_count < ACPI_MAX_APIC_IDS)
        g_apic_ids[g_apic_count++] = id;
}

static int acpi_parse_madt(const uint8_t* madt, uint32_t len) {
    if (len < 44 || !acpi_sig4(madt, "APIC")) return 0;
    if (len > ACPI_TABLE_MAX_LEN || !acpi_checksum_ok(madt, len)) return 0;
    g_lapic_base = acpi_rd32(madt + 36);
    uint32_t off = 44;
    while (off + 2 <= len) {
        uint8_t type = madt[off];
        uint8_t elen = madt[off + 1];
        if (elen < 2 || off + elen > len) break;
        if (type == 0 && elen >= 8) {          /* Processor Local APIC */
            uint8_t apic_id = madt[off + 3];
            uint32_t flags = acpi_rd32(madt + off + 4);
            if (flags & 1u) acpi_add_apic_id(apic_id);
        } else if (type == 9 && elen >= 16) {  /* Processor Local x2APIC */
            uint32_t x2apic_id = acpi_rd32(madt + off + 4);
            uint32_t flags = acpi_rd32(madt + off + 8);
            if ((flags & 1u) && x2apic_id <= 0xFFu)
                acpi_add_apic_id((uint8_t)x2apic_id);
        }
        off += elen;
    }
    return 1;
}

void acpi_madt_init(uint32_t mb2_magic, uint32_t mb2_phys) {
    if (g_madt_initialized) return;
    g_madt_initialized = 1;
    g_apic_count = 0;

    const uint8_t* rsdp = acpi_find_rsdp_mb2(mb2_magic, mb2_phys);
    const char* source = "Multiboot2";
    if (!rsdp) {
        rsdp = acpi_find_rsdp_legacy();
        source = "BIOS";
    }
    if (!rsdp) {
        kernel_serial_print("[ACPI] no RSDP found -- MADT unavailable\n");
        return;
    }
    kernel_serial_printf("[ACPI] RSDP found via %s\n", source);

    uint8_t rev = rsdp[15];
    uint64_t xsdt_addr = (rev >= 2) ? acpi_rd64(rsdp + 24) : 0;
    uint64_t rsdt_addr = acpi_rd32(rsdp + 16);

    const uint8_t* root = 0;
    uint32_t root_len = 0;
    int entsize = 4;
    const char* root_name = "RSDT";
    if (xsdt_addr && xsdt_addr < 0x100000000ULL) {
        const uint8_t* x = (const uint8_t*)(uintptr_t)xsdt_addr;
        uint32_t l = acpi_rd32(x + 4);
        if (l >= 36 && l <= ACPI_TABLE_MAX_LEN && acpi_sig4(x, "XSDT") &&
            acpi_checksum_ok(x, l)) {
            root = x; root_len = l; entsize = 8; root_name = "XSDT";
        }
    }
    if (!root && rsdt_addr && rsdt_addr < 0x100000000ULL) {
        const uint8_t* r = (const uint8_t*)(uintptr_t)rsdt_addr;
        uint32_t l = acpi_rd32(r + 4);
        if (l >= 36 && l <= ACPI_TABLE_MAX_LEN && acpi_sig4(r, "RSDT") &&
            acpi_checksum_ok(r, l)) {
            root = r; root_len = l; entsize = 4; root_name = "RSDT";
        }
    }
    if (!root) {
        kernel_serial_print("[ACPI] no valid RSDT/XSDT -- MADT unavailable\n");
        return;
    }

    int found = 0;
    uint32_t entries = (root_len - 36u) / (uint32_t)entsize;
    for (uint32_t i = 0; i < entries; i++) {
        uint64_t addr = (entsize == 8)
            ? acpi_rd64(root + 36u + i * 8u)
            : (uint64_t)acpi_rd32(root + 36u + i * 4u);
        if (addr == 0 || addr >= 0x100000000ULL) continue;
        const uint8_t* hdr = (const uint8_t*)(uintptr_t)addr;
        if (!acpi_sig4(hdr, "APIC")) continue;
        uint32_t len = acpi_rd32(hdr + 4);
        if (acpi_parse_madt(hdr, len)) { found = 1; break; }
    }
    if (!found) {
        kernel_serial_printf("[ACPI] %s has no valid MADT -- MADT unavailable\n",
                             root_name);
        return;
    }

    kernel_serial_printf(
        "[ACPI] MADT: %d enabled CPU(s), local APIC base 0x%x\n",
        g_apic_count, (unsigned)g_lapic_base);
    for (int i = 0; i < g_apic_count && i < 16; i++)
        kernel_serial_printf("[ACPI] MADT CPU[%d] APIC id %u\n",
                             i, (unsigned)g_apic_ids[i]);
}

int acpi_madt_cpu_count(void) {
    return g_apic_count;
}

int acpi_madt_apic_id_at(int index, uint8_t* out_apic_id) {
    if (!out_apic_id || index < 0 || index >= g_apic_count) return 0;
    *out_apic_id = g_apic_ids[index];
    return 1;
}

uint32_t acpi_madt_lapic_base(void) {
    return g_lapic_base;
}

int acpi_madt_pick_ap(uint8_t bsp_apic_id, uint8_t* out_apic_id) {
    if (!out_apic_id) return 0;
    for (int i = 0; i < g_apic_count; i++) {
        if (g_apic_ids[i] != bsp_apic_id) {
            *out_apic_id = g_apic_ids[i];
            return 1;
        }
    }
    return 0;
}

void acpi_madt_reset_for_test(void) {
    for (int i = 0; i < ACPI_MAX_APIC_IDS; i++) g_apic_ids[i] = 0;
    g_apic_count = 0;
    g_lapic_base = 0;
    g_madt_initialized = 0;
}
