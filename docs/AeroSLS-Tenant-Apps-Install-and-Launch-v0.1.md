# AeroSLS Tenant Apps — Install and Launch v0.1

**Status:** Draft for review. §5's G1 is now landed on both sides —
`CAT_APP_INSTALL` (catalog verb 6) in the kernel, plus the proto encoding, the
`CatalogClient` method and the `catalog install` applet that send it. An
install still stores no bytes (G2), so every other gap below is still design.
**Scope:** How a tenant installs a program into an environment and starts it,
using the mechanisms the tree already has: a static non-PIE musl image, a
capability manifest, an SLS-stored image charged to the tenant's
per-partition storage quota, and `SYS_SLS_LINUX_SPAWN` (328).
**Does not do:** Define a Linux package ecosystem. It records why Flatpak is
not the shape, what an app *is* here, and the eight gaps between today's tree
and the flow in §2–§4.

---

## 0. The decision, in one paragraph

**An app is an SLS object, not a filesystem tree.** It is a static
non-PIE musl `ET_EXEC` image plus a capability manifest, stored as durable
bytes charged to the installing partition, named in the catalog, and started
by the environment manager through the same Linux-personality create that
boots an environment today. There is no `execve` to hang an installer on, no
namespace to build a sandbox out of, and no dynamic linker to load a runtime
into — so a package manager that assumes any of the three is not portable
here by addition, only by rebuilding the kernel underneath it.

---

## 1. Why not Flatpak

| Flatpak assumption | What the tree has | Evidence |
|---|---|---|
| User/mount namespaces, bind mounts, `pivot_root` — Flatpak is bubblewrap | No namespace machinery at all; VFS mounts are kernel-side and internal | No hits for `unshare`, `setns`, `CLONE_NEW*` or `mount` in `user/sidecar/src/linux.rs`; `user/vfs/src/vfs.rs` offers `mount_aerofs()` / `mount_ramfs()` / `mount_devfs()`, not a `mount(2)` |
| A glibc runtime behind `ld.so` | Dynamic linking refused structurally | `docs/AeroSLS-Linux-ABI-Shim-Design-v0.1.md` D3, §6; the one mapper refuses `ET_DYN` by name — `kernel/elf64_load.h` |
| `execve` to start an installed program | `execve` is not landed | `user/sidecar/src/linux.rs:426` (`Errno::ENoexec => E_NOSYS /* execve is not landed */`) |
| GB-scale ostree objects, symlinks, hardlinks, FUSE | 1 MiB tenant region; 136 192 B max file; no symlink objects | `kernel/env_storage.h` (`RD_STORAGE_FRAMES` 256 × 4 KiB); `user/vfs/src/aerofs.rs` `MAX_FILE_BYTES_V2`; `user/sidecar/src/linux.rs:1895` |
| A Linux guest to dodge all of the above | Nesting is closed | `docs/AeroSLS-POSIX-Environments-Roadmap-v0.2.md` §0.1 |

The shim carries 46 Linux syscalls (`LINUX_*` in `user/sidecar/src/linux.rs`);
everything else answers `ENOSYS` with its name logged. `bwrap` needs more
kernel than that file implements.

A GUI path does exist and is worth not overstating in the other direction: a
Slint software renderer plus an in-sidecar **X11 server** relaying `PutImage`
over SSH (`user/gui/README.md`, `user/gui/src/x11.rs`). That is a relay, not a
desktop stack — no Wayland, no DRM, no portal, no `$XDG_RUNTIME_DIR` bus.

---

## 2. What an app is

| Part | Mechanism | Evidence |
|---|---|---|
| Image | Static, non-PIE, `ET_EXEC`, musl; no `PT_INTERP`, no `DT_NEEDED` | `kernel/elf64_load.h`; design doc §5.1/§6 (`-C relocation-model=static` is the contract, not a default) |
| Loader | The tree's ONE `PT_LOAD` mapper, partition-charged, zero-filled frames, `p_flags` → W/NX | `kernel/elf64_load.c` — `elf64_map_blob()`; validates before the first frame is taken |
| Authority | The manifest *is* the app's whole authority; a tenant profile is exactly five caps — budget, its own console, its own ramdisk, `kernel.net.socket`, `kernel.env.catalog` | `user/init/src/posix_manifest.rs:250–360`; the test pins `n_caps == 5` and the "must not carry" list |
| Identity | Catalog object with `partition_id`, owner, type `OBJ_TYPE_PROGRAM` | `kernel/object_catalog.h:16–19`, `:80–104` |
| Durability | Its own extent band, first-touch charged, directory persisted, released on destroy | `kernel/env_storage.h`; `persist_catalog()` (`kernel/persist.c:799–809`) |

`OBJ_TYPE_PROGRAM` is already described in the tree as "the OS-native
replacement for filesystem executables" (`kernel/loader.c:548–552`), and
`program_load()` → `program_spawn()` already maps it through the same ELF
mapper. **The install half is therefore mostly assembled; the tenant-facing verb is
now wired, and what is missing is the durability of the bytes** (§5, G1/G2).

---

## 3. Install

1. **Admit by quota first.** The install is refused before it takes anything
   if the partition cannot hold the bytes — the same denial-before-side-effect
   rule `env_storage` already applies on attach (`kernel/env_storage.h`, "the
   quota's own denial, not a frame-pool exhaustion").
2. **Store the image as content-addressed bytes in an SLS extent**, not as a
   file in the environment's VFS. The 136 192 B aerofs file cap cannot hold a
   realistic binary, and the VFS boundary is the wrong place to spend it.
   Charge pages with `storage_page_reserve()` (the primitive rowstore,
   vecstore and `env_storage` already share), counted against the partition's
   `SYS_SLS_PARTITION_STORAGE_QUOTA_SET/LIST` (275/276,
   `kernel/storage_quota.h:96–97`).
3. **Not a stream.** `stream.c` is 8 fixed 64 MiB system-wide slots
   (`kernel/stream.h:8–22`) and is deliberately excluded from the per-partition
   page quota (`kernel/storage_quota.h:25–32`). A package store on streams
   would be unquota'd and would let one tenant claim the device.
4. **Name it in the catalog**: `OBJ_TYPE_PROGRAM`, `partition_id` = the
   installer, digest, size, version, manifest blob. The catalog is already
   persisted and restored (`kernel/persist.c:799–809`,
   `kernel/object_catalog.c:75`).
5. **Refuse anything that leaves the manifest intact but widens authority**:
   install is metadata + bytes; it grants no cap. The cap set is the manifest
   compiled for that environment, and `sidecar_authority` is what decides who
   may turn it into a process (`kernel/process.c:540`, `:705`).

---

## 4. Launch

Launch is a **create**, not an exec:

1. The environment manager (a `PARTITION_SYSTEM`, `sidecar_authority` process)
   asks the placement gate whether the partition can hold the new sidecar:
   `SYS_SLS_PLACEMENT_CAN_HOLD` (327, `kernel/cap.h:1359`), so a refusal
   allocates nothing anywhere.
2. It reads the image extent into partition-charged frames — the shape
   `elf64_map_blob()` already takes (a buffer, not a file) — and verifies the
   digest.
3. It builds the tenant manifest for that environment
   (`build_posix_manifest_tenant`, five caps) with the image trailer carrying
   the mapped base (`user/init/src/posix_manifest.rs:357`).
4. It calls `SYS_SLS_LINUX_SPAWN` (328) → `cap_create_sidecar_in_personality
   (…, PROC_PERSONALITY_LINUX)`    (`kernel/cap.c:5171–5189`), which is the identical
   flow to 310 with one argument changed, and the identical `sidecar_authority`
   gate.

Two consequences worth stating plainly: **an installed app is an
environment-shaped thing** (own console, own ramdisk, own budget), not a
process inside the tenant's shell; and **a tenant cannot launch its own app**,
because only an authorised process may call 328, while an
HTTP/shell-spawned program is explicitly `sidecar_authority = 0`
(`kernel/process.c:705`).

---

## 5. The gaps to close

| # | Gap | Evidence | Closing it |
|---|---|---|---|
| G1 | **The tenant had no install verb.** The catalog interop channel was read-only: five verbs — `CAT_INFO/LIST/STAT/READ/QUERY` | `kernel/env_catalog.c` (`cat_verbs[]`) | **LANDED.** `CAT_APP_INSTALL` (6) declares a `PROGRAM` row in the channel's own partition: the request carries `{name_len, type, size_pages, name}` and NO partition or uid — both are read from the process descriptor `cap_create_sidecar()` registered the channel with. The type is a checked claim (any type but `PROGRAM` is `CAT_ERR_TYPE`), a name taken in any partition is `CAT_ERR_EXIST` (the loader resolves a program name globally, so a second entry would shadow), and a full catalog is `CAT_ERR_FULL`. No image, no frames, no capability: `tests/env_catalog_host_test.c` §12b/12c/16 prove the stamp, the refusals and the unchanged descriptor. The tenant-side half sends it: `encode_cat_app_install_body()`/`parse_cat_app_body()` (`user/proto/src/lib.rs`), `CatalogClient::app_install(name, size_pages)` (`user/sidecar/src/catalog_client.rs`), and the applet `catalog install NAME PAGES` (`user/sidecar/src/applets.rs`). The client refuses a shape error locally (empty name, 64 bytes or more, a space or control byte, 0 pages) because the kernel gives the same `CAT_ERR_SHAPE`. The install arm also snapshots the catalog (`persist_catalog()`, before the reply), so the row is not only in memory. **Observed live (2026-12-09):** a 3-node cluster, `catalog install NAME PAGES` through `env attach`, the reply stamped partition 1 / owner uid 0, the row served by `list` and `stat`, a duplicate refused EXIST, a zero-page install refused at the caller as a usage error, and — after `POST /api/node/reboot` took no checkpoint — `[PERSIST] Catalog restored`, the name still in `GET /api/objects`, the same `stat` metadata in a fresh environment, and a second install still refused EXIST (`tests/env_catalog_live_check.sh` sections 8 and 9, the reboot arm placed between the install and the SQL seed so the install is the last catalog writer before the reset; the control — `persist_catalog()` deleted, kernel rebuilt — failed in that same arm). **Still open:** the verb declares the row only — it carries no image, so a launched app has nothing to map (G2); and whether the rootfs image carries this applet was read, not booted |
| G2 | **Program bytes are not durable.** The entry keeps `base_vaddr` into DRAM frames; `persist_catalog()` writes the table only | `kernel/object_catalog.h:80–104`; `kernel/persist.c:799–809`; `storage_tier = STORAGE_TIER_L2_DRAM` for `OBJ_TYPE_PROGRAM` (`kernel/object_catalog.c:318`) | Reuse the P1b extent model: a per-app extent + small directory, charged on first touch |
| G3 | **No content digest.** `object_id` is FNV-1a **of the name** | `kernel/object_catalog.c:139–140`, `:284` | A real digest over the image at install, stored on the entry; dedup and verification both need it |
| G4 | **No attestation.** The manifest literal carries `signature: None` and nothing verifies it | `user/init/src/posix_manifest.rs:353` | Sign the app object (image + manifest) at install; verify before the first frame is mapped |
| G5 | **Launch authority is init-only.** 328 is `sidecar_authority`-gated; spawned programs never get it | `kernel/cap.c:5171–5189`; `kernel/process.c:705` | **DESIGNED, not built:** `docs/AeroSLS-App-Launcher-Service-v0.1.md` — a launcher process per partition, holding `app_launcher_partition` (a kernel-set descriptor field), so 328 is allowed only into that one partition and only against its frame quota |
| G6 | **No uninstall / no reclaim.** First-touch pages stay charged until the environment is destroyed; "no reclaim path" is explicit | `kernel/env_storage.h` ("there is no reclaim path") | A release path for an app extent, or a generation discipline that replaces in place |
| G7 | **Catalog capacity.** 128 objects total | `kernel/object_catalog.h:77` | App rows belong in rowstore (already quota'd and page-backed), with the catalog entry naming them |
| G8 | **Migration carries frames, not installs.** The checkpoint payload is the two sidecars' frames (~5 MiB per environment) | `kernel/env_payload.h`; `kernel/env_storage.h` | P3's descriptor already names the storage extent (`state_lba`); it must name app extents too, or a migrated app comes back without its program |

---

## 6. Deliberately out of scope

- **Flatpak, ostree, bubblewrap, portals, D-Bus** — §1.
- **Dynamic linking** — refused by D3; a static image is the delivery format,
  which is also why dependency resolution does not exist here as a problem.
- **Desktop app hosting** — the X11 relay in `user/gui` is a remote-rendering
  path, not a compositor; a GUI app is a Slint-in-sidecar workload, not an
  X11 client the way a Flatpak app is.
- **Windows trade-offs:** this note does not decide *whether* tenants may
  install at all (an operator policy), only *how* an install would be shaped.

---

## 7. Verification the first increment owes

Teeth in the house shape (`tests/*_smoke.sh`), each proving the guard bites:

1. An install over quota is refused **before** a page is taken, and the
   partition's charge is unchanged afterwards.
2. An image with a `PT_INTERP` or `ET_DYN` header is refused by the mapper,
   not attempted (`kernel/elf64_load.h`'s by-name refusal is the seam).
3. A manifest whose cap set exceeds the tenant profile is refused at create,
   not trimmed.
4. An unsigned or digest-mismatched app is refused before `elf64_map_blob()`
   allocates its first frame.
5. A launch on a partition with no room fails at 327 with a named refusal,
   and leaves no frames allocated.
6. The event order for a successful install + launch: extent charged →
   catalog row persisted → placement admitted → frames mapped → 328 returns a
   channel. Any reordering must show up as a failing tooth.
