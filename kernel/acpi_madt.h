/* acpi_madt.h — ACPI RSDP/RSDT/XSDT/MADT lookup for CPU APIC IDs.
 *
 * Parses the ACPI MADT once at boot, collects the enabled local APIC IDs,
 * and lets the SMP bring-up choose Core 1 from that real list instead of a
 * fixed 0/1 guess. Falls back cleanly when no valid ACPI table is present.
 */
#ifndef ACPI_MADT_H
#define ACPI_MADT_H

#include <stdint.h>

/* Find and parse the MADT. Also accepts the Multiboot2 ACPI RSDP tags, and
 * otherwise scans the legacy EBDA/biOS area. Logs what it found or why it
 * could not. Safe to call once early in boot. */
void acpi_madt_init(uint32_t mb2_magic, uint32_t mb2_phys);

/* Number of enabled local APIC entries collected from the MADT. */
int acpi_madt_cpu_count(void);

/* Get the APIC ID at `index` in the MADT CPU list. Returns 1 and writes
 * *out_apic_id on success; returns 0 for an invalid index. */
int acpi_madt_apic_id_at(int index, uint8_t* out_apic_id);

/* Local APIC physical base from the MADT, or 0 when the MADT is unavailable.
 * The caller should keep its default base when this returns 0. */
uint32_t acpi_madt_lapic_base(void);

/* Pick an enabled APIC ID different from bsp_apic_id. Returns 1 and writes
 * *out_apic_id on success; returns 0 when the MADT had no usable other CPU
 * (or was unavailable), so the caller can use its fallback. */
int acpi_madt_pick_ap(uint8_t bsp_apic_id, uint8_t* out_apic_id);

/* Test-only: clear the parsed state so a host test can run several synthetic
 * table sets in one process. The kernel calls acpi_madt_init() once. */
void acpi_madt_reset_for_test(void);

#endif /* ACPI_MADT_H */
