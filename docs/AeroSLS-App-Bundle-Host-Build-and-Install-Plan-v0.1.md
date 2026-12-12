# AeroSLS App Bundles — Build on a Host, Install, Launch v0.1

**Status:** Plan only. No code accompanies it.
**Follows:** `docs/AeroSLS-App-Bundle-Plan-v0.1.md` (the format, the bundle
classes and the A0–A6 order), `docs/AeroSLS-Tenant-Apps-Install-and-Launch-v0.1.md`
(the eight gaps).
**Scope:** one path, end to end: build a bundle on a build host, carry it in,
install it into a tenant partition, launch it. It covers the **cold** class
only, because that is the class that may cross a partition boundary (§4.1 of the
bundle plan).
**Does not do:** warm captures (A3/A4), the warm pool (A6), signing (A5),
dependency resolution, dynamic linking, threads.

---

## 0. Where the tree stands today

- **`CAT_APP_INSTALL` (G1) is landed and durable.** It writes a `PROGRAM` row
  into the catalog, stamped with the channel's partition and owner, and
  snapshots the catalog before it replies. That row is a **name and a page
  count**. It carries no image.
- **So install has one half.** The catalog knows the app exists; nothing on
  disk holds its bytes (G2). A bundle supplies those bytes.
- **A0 is landed.** `tools/app_bundle.py` writes and reads a bundle and
  `tests/app_bundle_check.sh` proves the round trip, the canonical form and
  seven named refusals. Its smoke gives every clause a tooth. Both are green.
- The pieces an import must call already exist: `SYS_SLS_CREATE_SIDECAR` (310),
  `SYS_SLS_PLACEMENT_CAN_HOLD` (327), `env_storage_attach()` /
  `env_storage_write()`, `env_ckpt_record()`, `env_ckpt_register_from()`. What
  does not exist is the import step that binds them to a bundle.

---

## 1. What must exist before this plan can run

Most of this is not built yet. Each row says which part is, and where the
blocker sits.

| # | Must exist | State | Blocker |
|---|---|---|---|
| P1 | **A build host that can build and boot the kernel** | **Present, in WSL.** The toolchain resolves, `make -B -j4 x86-iso` builds, and a headless boot reaches a shell prompt. See note P1. | None. Git Bash has no host tools, so the build runs in WSL. |
| P2 | **The A0 bundle format**, with a host-side reader and writer | **Landed.** `tools/app_bundle.py`, `tests/app_bundle_check.sh`, `tests/app_bundle_smoke.sh`; both green | None. The kernel import still has to read the same bytes. |
| P3 | **A cold-class install verb**: image + manifest + digest → regions + extent + `CREATE_SIDECAR` (310) | Not written | G2. No path today accepts an app's bytes. |
| P4 | **A placement gate at import time**, called before the first frame is taken | Exists (327), not yet wired to an import | A1/A2. |
| P5 | **A fresh extent per import**, written under the importing key | `env_storage_*` exists; the import does not | A1/A2. |
| P6 | **A transport for the bundle into the tenant** | Undecided | Bundle plan §7 Q1: a host file keeps the quota story clean; a stream slot (8 × 64 MiB) allows install with no host access, but sits outside the partition page quota. |
| P7 | **A signed manifest**, if the install is tenant-facing | Not written (`signature: None`) | G4, and only needed for A5. |
| P8 | **A defined "start state"** for the app | Open question | Bundle plan §7 Q2: a ready marker is honest but app-specific; capture at the first parked `poll` is generic. |
| P9 | **Room for the bundle**: ~9 MiB (record + 8 MiB payload slot + 1 MiB extent) | Quota-dependent | `ENV_STORAGE_MAX` is 8 stores, 1 MiB each; the import must refuse over-quota before the first frame. |

### Note P1 — build and boot evidence

**Toolchain:** `x86_64-elf-gcc` 13.3.0, `ld`, `objcopy`, `nasm` 2.16.01,
`qemu-system-x86_64` 8.2.2 and `grub-mkrescue` all resolve.

**Build:** `make -B -j4 x86-iso` exits 0 with 0 errors. 261 C sources and 7 asm
sources compile, the kernel links, and the ISO is written. There are 304
warnings, mostly in `net/http.c` and the QEMU TCG headers.

**Boot:** a headless boot (4 GiB RAM, 4 CPUs, a fresh 10 GiB NVMe) reaches
`System ready` and a shell prompt with no panic. The `backup` workload fails
because the fresh disk has no `sls_storage.img`; that is expected.

**Kills:** the log shows 7 ring-3 kills, all deliberate:

- 2 from `e7_thread_fault_probe` — a PROT_NONE read with no handler.
- 4 from the `e7_linux_probe` Y6 soft-page case, run twice.
- 1 from `[irqtest] p4` — the watchdog respawns the driver, which re-passes
  every phase.

**Gates that passed on this ISO:**

- `tests/linux_fault_sig_check.sh` — 0 failures. Covers the handlerless kills.
- `tests/linux_thread_death_check.sh` — 0 failures.
- `tests/phase5_boot_flake_guard.sh` — 6/6 boots with `ALL PHASES PASS` and a
  shell prompt. Covers the irqtest path.
- `tests/phase5_boot_smoke.sh` — passes. Covers the irqtest and devtest path,
  but does not require `ALL PHASES PASS`.
- `tests/linux_signal_probe_check.sh` — all clauses hold. Covers the Y6
  soft-page path (`E7MEM-SOFT-OK` present, MARKERS 405/406 absent), but not
  the kill itself.

**Limit:** no gate asserts the Y6 kill. The death shows only in the log.

**Not a boot gate:** `tests/linux_personality_check.sh` passes, but it does not
boot the ISO, so it does not support a boot claim.

---

## 2. The steps

Each step has one exit gate. A gate that cannot run here says so.

### Step 1 — Build and capture on the host

Build the app as a static, non-PIE `ET_EXEC` against the manifest that will
travel with it. Boot a scratch environment with that image, let it reach the
start state (P8), then run the capture sequence the checkpoint already uses:
quiesce, capture the payload, release the capture.

**Gate:** the captured state re-pours on the same placement and the app keeps
running. P1 is available in WSL; a full build and boot still has to be run.

### Step 2 — Serialize and digest

Write the four parts in the fixed canonical order: header, record, payload,
extent. Zero the placement fields (`partition_id`, `index`, `chans`,
`console_id`, `state_lba`, `sequence`) before hashing. Stamp each part with its
own digest and the format version.

**Gate:** A0's round trip. Read the bundle back byte for byte; a changed digest
or version is refused by name. **This gate runs on this host.**

### Step 3 — Carry the bundle in

Pick one transport (P6). For the first cut, recommend a host file copied to the
node, so the quota story stays clean.

**Gate:** the file arrives with a matching digest, and a truncated file is
refused before any frame is taken.

### Step 4 — Import into the tenant partition

In this order, so a refusal costs nothing:

1. Check the placement gate (327).
2. Allocate the regions, charged to the partition.
3. Allocate a fresh extent; copy the bytes in; re-stamp `state_lba`.
4. Verify the bundle digest.
5. Re-key the record: fresh payload slot under the importing key, re-minted
   channels, renumbered sequence.
6. Store the record with `env_ckpt_record()` / `env_ckpt_register_from()`.
7. Install the catalog row. `CAT_APP_INSTALL` (G1) already does this; the
   import must reuse it, not write a second path.

**Gate:** a cold bundle imports and boots in the tenant environment; an
over-quota import and a bad digest both refuse before any frame is taken; the
imported record is refused by the crash-recovery path by name, because a bundle
is an app, not a reboot.

### Step 5 — Launch

Start the environment the same way a boot does: replay the record through the
create path, then resume. For a cold bundle the sidecars boot fresh; the extent
comes back as bytes, not pointers.

**Gate:** the app runs its workload, writes a file, and sees that file after a
reboot of the node.

### Step 6 — Show the two refusals

Prove the negative side once, so the checks have teeth:

- A bundle in the **warm** class imported at a different placement is refused
  with `EP_REFUSE_PLACEMENT` and writes no byte.
- An unsigned bundle is refused at a tenant-facing install (A5 only).

---

## 3. Order and cost

1. P2 / Step 2 (A0) — **done and green on this host.**
2. P1 — build host: present in WSL. The first full `make` and boot still have
   to be run there.
3. P3 + Step 4 (A1) — the first useful result: a prebuilt app installs and
   launches with no capture.
4. Then P5/P4 re-keying and the refusal gates (A2).
5. A3/A4 (warm) only after the cold path is green. A5 (signing) and A6 (pool)
   after that.

---

## 4. What would make this wrong

- **A compiler in the runtime.** Not in this plan. Build stays on the host. The
  per-environment extent (1 MiB), the per-file cap (136,192 bytes) and the
  4 MiB heap do not hold a toolchain, and there is no `execve`.
- **Rebasing the regions.** The payload refuses a pour at a different base by
  name. A bundle that carries captured memory is portable only to a matching
  placement. Do not relax that rule to widen portability.
- **A second install path.** If the import writes its own catalog row, the two
  paths drift. Reuse `CAT_APP_INSTALL`.
