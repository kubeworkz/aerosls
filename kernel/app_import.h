/*
 * app_import.h — increment A1b of docs/AeroSLS-App-Bundle-Plan-v0.1.md:
 * the kernel side of importing a cold bundle, for init.
 *
 * ─── Why the kernel and not init ─────────────────────────────────────────
 * A cold bundle carries a packed 310 manifest and the app's image bytes in
 * the initrd (`boot/app.bundle`). init runs in ring 3 and cannot read the
 * initrd, so it cannot verify the bundle, and it must not be trusted to.
 * The kernel therefore does the two things only it can:
 *
 *   1. remember where the bundle lives inside the captured initrd
 *      (app_bundle_boot_capture, called from launch_init_sidecar), and
 *   2. verify it with the A1a reader and stage it into memory init OWNS
 *      (sys_sls_app_import, SYS_SLS_APP_IMPORT 330): the manifest and the
 *      image into buffers init passes (both on its budget heap), and the
 *      extent into a region init allocated with alloc_region_in. init then
 *      attaches the store, writes the extent through it, and sends the
 *      image to the POSIX sidecar, which spawns the app with 328 — a
 *      LINUX-personality child's syscalls are answered only there. The
 *      store's bytes reach the app as a READ-only MEM grant on the same
 *      message: the grant, not a copy, is what makes the files reachable.
 *      The region is not mapped into init either, except once by A1d's
 *      live-write tooth: after the launch init maps its own cap (made with
 *      CAP_PERM_MAP) at a VA of its choosing and stores a marker at offset
 *      4096, so a boot can prove a later store write reaches the app.
 *
 * The verb is gated exactly like every other placement call: the caller must
 * hold `sidecar_authority`, so only the sidecar creator tree can reach it.
 * Each destination is also gated by the caller's OWN capability table: the
 * manifest buffer and the image region must each lie inside a CAP_TYPE_MEM cap
 * the caller holds with CAP_PERM_W. An address no cap covers is refused by
 * name (AB_REFUSE_CAP) before a byte is copied, so a ring-3 caller cannot use
 * this verb to write to an arbitrary kernel address.
 * A refusal is a NAMED code: the caller gets -(int64_t)AB_REFUSE_*, and the
 * kernel logs app_bundle_refusal_name() on the serial wire, so a boot gate
 * can require the right refusal rather than "something failed".
 *
 * ─── What this file does NOT do ──────────────────────────────────────────
 * It does not create the app and it does not attach the store's bytes to it:
 * the launch is the POSIX sidecar's `linux_spawn` (328), and the image crosses
 * there over the messenger channel. The kernel's job ends when the bytes are
 * in memory init can read.
 */

#ifndef SLS_APP_IMPORT_H
#define SLS_APP_IMPORT_H

#include <stdint.h>

#include "cap.h"

/* The initrd entry the import reads. One bundle per boot: this is A1's test
 * vehicle, not a general install surface (that is A5). */
#define AB_APP_ENTRY "boot/app.bundle"

/* Remember where `boot/app.bundle` lives inside the initrd the bootloader
 * handed us. Called once per boot from launch_init_sidecar(), after the
 * archive parsed cleanly. Returns 1 when the entry was found, 0 otherwise;
 * the initrd is NOT copied — the verb re-reads the entry through this span,
 * so the module memory must stay untouched (it does: it is bootloader
 * memory, and nothing in the kernel allocates below _kernel_image_end). */
int app_bundle_boot_capture(const uint8_t* archive, uint32_t len);

/* SYS_SLS_APP_IMPORT (330). See kernel/cap.h for the request and the reply
 * encoding. Not a general-purpose reader: refuses a plain (non-cold) bundle
 * by name, because a bundle with no manifest has nothing to create from. */
uint64_t sys_sls_app_import(struct SLSAppImportRequest* req);

/* The bundle's bytes are bound in kernel/app_bundle.c (app_bundle_bind /
 * app_bundle_bound): app_bundle_boot_capture() finds the entry in the archive
 * and binds it, and BOTH import verbs — the cold one here and the warm one in
 * kernel/app_bundle_entry.c — read those same bytes. */

#endif /* SLS_APP_IMPORT_H */
