/* pci_scan.h — one shared PCI bus/function/bridge walk.
 *
 * Both kernel/kernel.c (e1000 + NVMe lookup) and kernel/boot_image.c (device
 * registry handed to the init sidecar) discover devices with this same walk,
 * so the two scans cannot drift apart. Follows every PCI-to-PCI bridge's
 * secondary bus, checks all functions of multifunction devices, and guards
 * against cycles with a visited-bus mask and a depth limit.
 */
#ifndef PCI_SCAN_H
#define PCI_SCAN_H

#include <stdint.h>

#define PCI_SCAN_MAX_DEVICES 128

struct pci_dev_desc {
    uint8_t  bus;
    uint8_t  slot;
    uint8_t  func;
    uint16_t vendor;
    uint16_t device;
    uint8_t  base_cls;
    uint8_t  sub_cls;
    uint8_t  prog_if;
};

extern uint32_t pci_read_config(uint8_t bus, uint8_t slot, uint8_t func,
                                uint8_t offset);

static inline void pci_scan_bus_tree(uint8_t bus, uint8_t depth, uint8_t* visited,
                                     struct pci_dev_desc* out, int max, int* count) {
    if (bus == 0xFF || depth > 32 || visited[bus]) return;
    visited[bus] = 1;
    for (uint8_t slot = 0; slot < 32; slot++) {
        uint32_t id0 = pci_read_config(bus, slot, 0, 0x00);
        if (id0 == 0xFFFFFFFFu) continue;
        uint32_t hdr0 = pci_read_config(bus, slot, 0, 0x0C);
        int nfunc = ((hdr0 >> 16) & 0x80) ? 8 : 1;
        for (uint8_t func = 0; func < (uint8_t)nfunc; func++) {
            uint32_t id = (func == 0) ? id0 : pci_read_config(bus, slot, func, 0x00);
            if (id == 0xFFFFFFFFu) continue;
            uint32_t cls = pci_read_config(bus, slot, func, 0x08);
            if (out && *count < max) {
                struct pci_dev_desc* d = &out[*count];
                d->bus = bus;
                d->slot = slot;
                d->func = func;
                d->vendor = (uint16_t)(id & 0xFFFF);
                d->device = (uint16_t)((id >> 16) & 0xFFFF);
                d->base_cls = (uint8_t)((cls >> 24) & 0xFF);
                d->sub_cls = (uint8_t)((cls >> 16) & 0xFF);
                d->prog_if = (uint8_t)((cls >> 8) & 0xFF);
                (*count)++;
            }
            uint8_t htype = (uint8_t)((pci_read_config(bus, slot, func, 0x0C) >> 16) & 0x7F);
            if (htype == 1) {   /* PCI-to-PCI bridge: follow its secondary bus */
                uint32_t nums = pci_read_config(bus, slot, func, 0x18);
                uint8_t primary = (uint8_t)(nums & 0xFF);
                uint8_t secondary = (uint8_t)((nums >> 8) & 0xFF);
                uint8_t subordinate = (uint8_t)((nums >> 16) & 0xFF);
                if (secondary != 0 && secondary != primary &&
                    secondary != bus && secondary <= subordinate)
                    pci_scan_bus_tree(secondary, (uint8_t)(depth + 1), visited,
                                      out, max, count);
            }
        }
    }
}

static inline int pci_scan_all_buses(struct pci_dev_desc* out, int max) {
    uint8_t visited[256];
    for (int i = 0; i < 256; i++) visited[i] = 0;
    int count = 0;
    pci_scan_bus_tree(0, 0, visited, out, max, &count);
    return count;
}

#endif /* PCI_SCAN_H */
