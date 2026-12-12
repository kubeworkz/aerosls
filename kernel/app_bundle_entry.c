/*
 * app_bundle_entry.c — SYS_SLS_APP_WARM_INSTALL (331), A2's kernel entry
 * point (see the header).
 *
 * The verb is deliberately thin. It reads the bundle's record through the same
 * binding the cold verb uses, takes this boot's sequence from the checkpoint
 * layer, and hands the create's facts to kernel/app_bundle_install.c. The
 * import order is not repeated here: one order, one place to be gated.
 *
 * The gates are the store's, because the install attaches a store: only the
 * system partition creates environments, and the target must exist and must
 * not be paused. Each refusal is logged by name and happens before the install
 * is called, so a refused call leaves the record table, the extent band and
 * the slot claims exactly as they were.
 */

#include "app_bundle_entry.h"

#include "app_bundle.h"
#include "app_bundle_install.h"
#include "app_import.h"
#include "checkpoint_mgr.h"
#include "kernel_io.h"
#include "partition.h"
#include "process.h"

#include <stddef.h>

uint64_t sys_sls_app_warm_install(struct SLSAppWarmInstallRequest* req) {
    struct ProcessDescriptor* caller = process_find_current();
    if (!caller || !caller->sidecar_authority) {
        kernel_serial_printf(
            "[BUNDLE] warm install denied: pid=%u lacks sidecar_authority\n",
            (unsigned)cap_current_pid());
        return (uint64_t)(int64_t)(-(int64_t)AB_INSTALL_ARGS);
    }
    if (req == (struct SLSAppWarmInstallRequest*)0)
        return (uint64_t)(int64_t)(-(int64_t)AB_INSTALL_ARGS);
    if (req->n_regions == 0u || req->n_regions > ENV_CKPT_MAX_REGIONS ||
        req->n_chans > ENV_CKPT_MAX_CHANS) {
        kernel_serial_printf(
            "[BUNDLE] warm install refused: AB_INSTALL_ARGS (n_regions=%u n_chans=%u)\n",
            (unsigned)req->n_regions, (unsigned)req->n_chans);
        return (uint64_t)(int64_t)(-(int64_t)AB_INSTALL_ARGS);
    }
    if (caller->partition_id != PARTITION_SYSTEM) {
        kernel_serial_printf(
            "[BUNDLE] warm install refused: AB_INSTALL_ARGS (pid=%u in partition %u may not create environments)\n",
            (unsigned)cap_current_pid(), (unsigned)caller->partition_id);
        return (uint64_t)(int64_t)(-(int64_t)AB_INSTALL_ARGS);
    }
    if (req->partition_id >= PARTITION_MAX ||
        !partition_exists(req->partition_id) ||
        partition_is_paused(req->partition_id)) {
        kernel_serial_printf(
            "[BUNDLE] warm install refused: AB_INSTALL_ARGS (partition %u is not an active, unpaused partition)\n",
            (unsigned)req->partition_id);
        return (uint64_t)(int64_t)(-(int64_t)AB_INSTALL_ARGS);
    }

    /* The record comes from the bundle, never from the caller. A bundle with
     * no record is not a warm bundle; the cold verb (330) is its path. */
    const uint8_t* raw = (const uint8_t*)0;
    uint32_t len = 0;
    if (!app_bundle_bound(&raw, &len)) {
        kernel_serial_printf(
            "[BUNDLE] warm install refused: AB_INSTALL_BUNDLE (no bundle bound)\n");
        return (uint64_t)(int64_t)(-(int64_t)AB_INSTALL_BUNDLE);
    }

    struct AppBundleView v;
    int rc = app_bundle_read(raw, len, &v);
    if (rc != AB_OK) {
        kernel_serial_printf("[BUNDLE] warm install refused: AB_INSTALL_BUNDLE (%s)\n",
                             app_bundle_refusal_name(rc));
        return (uint64_t)(int64_t)(-(int64_t)AB_INSTALL_BUNDLE);
    }
    if (v.record_len != (uint32_t)sizeof(struct EnvCkptRecord)) {
        kernel_serial_printf(
            "[BUNDLE] warm install refused: AB_INSTALL_BUNDLE (record %u bytes, expected %u — a plain bundle installs through 330)\n",
            v.record_len, (unsigned)sizeof(struct EnvCkptRecord));
        return (uint64_t)(int64_t)(-(int64_t)AB_INSTALL_BUNDLE);
    }

    struct AppBundleInstallRequest ir;
    for (uint32_t i = 0; i < (uint32_t)sizeof ir; i++) ((uint8_t*)&ir)[i] = 0u;
    ir.record         = v.record;
    ir.record_len     = v.record_len;
    ir.partition_id   = req->partition_id;
    ir.index          = req->index;
    ir.env_id         = req->env_id;
    ir.console_id     = req->console_id;
    ir.local_sequence = checkpoint_last_sequence();
    for (uint32_t i = 0; i < req->n_regions; i++) {
        ir.landed_base[i]   = req->region_base[i];
        ir.landed_frames[i] = req->region_frames[i];
    }
    for (uint32_t i = 0; i < req->n_chans; i++) ir.chans[i] = req->chans[i];
    ir.region_base  = req->store_region_base;
    ir.region_bytes = req->store_region_bytes;

    struct AppBundleInstallResult done;
    uint32_t code = app_bundle_install(&ir, &done);
    if (code != AB_INSTALL_OK) {
        struct AppBundleRefusal why = app_bundle_install_refusal();
        kernel_serial_printf("[BUNDLE] warm install refused: %s (a=%u b=%u)\n",
                             app_bundle_install_refusal_name(code),
                             (unsigned)why.a, (unsigned)why.b);
        return (uint64_t)(int64_t)(-(int64_t)code);
    }

    req->out_slot     = (uint64_t)done.slot;
    req->out_sequence = done.sequence;
    return 0u;
}
