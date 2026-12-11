#ifndef SLS_APP_BUNDLE_ENTRY_H
#define SLS_APP_BUNDLE_ENTRY_H

/*
 * app_bundle_entry.h — App-Bundles A2: the kernel entry point that installs a
 * WARM bundle (SYS_SLS_APP_WARM_INSTALL, 331).
 *
 * ─── Why this verb exists ─────────────────────────────────────────────────
 * The cold verb (330, kernel/app_import.c) stages bytes for init to launch. A
 * warm bundle has no image to launch: it has a record and a payload, and what
 * it needs is A2's import order, which lives in kernel/app_bundle_install.c.
 * This verb is the one caller of that order, so the order has one place to be
 * gated and one place where the bundle's own bytes are read.
 *
 * ─── What the caller may and may not decide ───────────────────────────────
 * The request carries the CREATE's facts: where its three regions landed, the
 * env handle and console the create returned, the channels it minted, and the
 * store region it allocated. It cannot name a record, a payload slot, an
 * extent or a sequence — the kernel takes the record from the bundle and the
 * sequence from checkpoint_last_sequence(), so a ring-3 caller cannot talk the
 * import into re-using any of them.
 *
 * ─── The wire layout ──────────────────────────────────────────────────────
 * The field order below is the layout, plain fields only. Its Rust twin lands
 * with A4's caller; until then nothing in ring 3 sends it, and the gate drives
 * the verb directly, the way tests/app_import_kernel_host_test.c drives 330.
 */

#include <stdint.h>

#include "env_ckpt.h"   /* ENV_CKPT_MAX_REGIONS, ENV_CKPT_MAX_CHANS */

#define SYS_SLS_APP_WARM_INSTALL 331

struct SLSAppWarmInstallRequest {
    uint32_t partition_id;    /* the environment's partition, as created */
    uint32_t index;           /* its index within that partition */
    uint32_t env_id;          /* the handle the create returned */
    uint32_t console_id;      /* the console the create bound */

    uint32_t n_regions;       /* 1..ENV_CKPT_MAX_REGIONS, in record order */
    uint64_t region_base[ENV_CKPT_MAX_REGIONS];     /* where they landed */
    uint32_t region_frames[ENV_CKPT_MAX_REGIONS];

    uint32_t n_chans;         /* 0..ENV_CKPT_MAX_CHANS, minted by the create */
    uint32_t chans[ENV_CKPT_MAX_CHANS];

    uint64_t store_region_base;   /* the store region the create allocated;
                                   * both 0 when the app has no store */
    uint64_t store_region_bytes;

    /* Written on success only. */
    uint64_t out_slot;        /* the payload slot the import now holds */
    uint64_t out_sequence;    /* the sequence the stored record carries */
};

/* The Rust twin (user/proto/src/kabi.rs's AppWarmInstallReq) is this layout's
 * image: 112 bytes, with the two OUT fields last. The size is pinned here so a
 * field added on this side moves a field the other side would still read, and
 * tests/app_bundle_warm_pin_check.sh compares both derived field tables. */
_Static_assert(sizeof(struct SLSAppWarmInstallRequest) == 112,
               "SLSAppWarmInstallRequest must stay 112 bytes (the Rust twin is its image)");

/* 0 on success, or -(int64_t)code, where code is one of AB_INSTALL_* from
 * kernel/app_bundle_install.h (AB_INSTALL_BUNDLE for "no bundle bound", "the
 * A1a reader refused it" and "the bundle carries no record"; AB_INSTALL_ARGS
 * for the verb's own gates). app_bundle_install_refusal() carries the two
 * operands for the install's own refusals.
 *
 * Gates, in order: a caller exists and holds sidecar_authority; the request is
 * present and its counts fit the record's arrays; the caller is in
 * PARTITION_SYSTEM (only it creates environments, as the store's attach
 * already requires); the target partition exists and is not paused. Every
 * refusal happens before the install is called, so a refused call leaves the
 * record table, the extent band and the slot claims untouched. */
uint64_t sys_sls_app_warm_install(struct SLSAppWarmInstallRequest* req);

#endif /* SLS_APP_BUNDLE_ENTRY_H */
