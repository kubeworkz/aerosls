/* arch/x86/lapic.c — runtime local APIC physical base storage.
 *
 * lapic.h exposes inline LAPIC accessors. They use this value, which starts
 * at the legacy 0xFEE00000 fallback and is replaced by the MADT address when
 * one is present and valid.
 */
#include "lapic.h"

uint32_t lapic_base_addr = (uint32_t)LAPIC_BASE_DEFAULT;
