#ifndef LAPIC_H
#define LAPIC_H

#include <stdint.h>

/* Default physical base when the MADT has no usable local APIC address. */
#define LAPIC_BASE_DEFAULT 0xFEE00000ULL
#define LAPIC_BASE_VIRT    LAPIC_BASE_DEFAULT

/* Runtime physical base, set once from the ACPI MADT. Starts at the legacy
 * default so early or MADT-less boots still have a valid address. */
extern uint32_t lapic_base_addr;

static inline int lapic_base_valid(uint32_t base) {
    return base != 0 && (base & 0xFFFu) == 0;
}

static inline uint32_t lapic_base(void) {
    uint32_t base = lapic_base_addr;
    return base ? base : (uint32_t)LAPIC_BASE_DEFAULT;
}

static inline void lapic_set_base(uint32_t base) {
    if (lapic_base_valid(base)) lapic_base_addr = base;
}

#define LAPIC_REG_ID       0x0020
#define LAPIC_REG_EOI      0x00B0
#define LAPIC_REG_SPURIOUS 0x00F0
#define LAPIC_REG_LVT_TMR  0x0320
#define LAPIC_REG_TICR     0x0380   // Timer Initial Count Register
#define LAPIC_REG_TCCR     0x0390   // Timer Current Count Register
#define LAPIC_REG_TDCR     0x03E0   // Timer Divide Configuration Register
#define LAPIC_REG_ICR_LOW  0x0300
#define LAPIC_REG_ICR_HIGH 0x0310

static inline uint32_t lapic_read(uint32_t reg) {
    return *(volatile uint32_t*)((uintptr_t)lapic_base() + reg);
}

static inline void lapic_write(uint32_t reg, uint32_t value) {
    *(volatile uint32_t*)((uintptr_t)lapic_base() + reg) = value;
}

// Configure the local APIC for the calling core. Must be called by each AP
// after it leaves the trampoline, and by the BSP during early boot.
static inline void init_local_apic_registers(void) {
    // Enable APIC and map spurious vector to IDT entry 255
    uint32_t spurious_reg = lapic_read(LAPIC_REG_SPURIOUS);
    spurious_reg |= (1 << 8); // Software enable bit
    spurious_reg |= 0xFF;     // Spurious vector 255
    lapic_write(LAPIC_REG_SPURIOUS, spurious_reg);

    // Mask the LVT timer until the scheduler configures it
    lapic_write(LAPIC_REG_LVT_TMR, 0x10000);

    __asm__ volatile("sti");
}

#endif // LAPIC_H
