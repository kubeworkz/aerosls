# AeroSLS App Bundles — Build, Install and Launch v0.1

**Status:** Draft for review. Plan only; no code accompanies it.
**Scope:** A delivery track for tenant applications that uses the machinery the
tree already has instead of growing the Linux ABI shim: a captured environment
is the artifact, importing it is the install, and pouring it is the launch.
**Builds on:** `docs/AeroSLS-Tenant-Apps-Install-and-Launch-v0.1.md` (the
install/launch shape and its eight gaps), POSIX Environments Roadmap v0.2
P1a/P1b (record, payload, durable extent), `AeroSLS-PASE-Linux-Shape-Decision-v0.1.md`
(M0–M6 milestones).
**Does not do:** package-manager semantics (dependency resolution, file
ownership, upgrades over a shared rootfs), dynamic linking, or anything in
M2–M4. It is a delivery plan, not a compat plan.

---

## 0. The idea, in one paragraph

**The build artifact is a captured environment, not a binary in a directory.**
A build host boots the app once inside a scratch environment, lets it reach the
state it should start in, quiesces it, and captures the two sidecars' frames
plus the environment record — the exact bytes P1a already produces for a
reboot. That capture is the bundle. *Installing* it is importing the record and
payload into a tenant partition, re-keying the things that cannot cross a boot
(the payload slot and its directory key, the extent, channels, the sequence
number — §4) and charging the bytes to that partition.
*Launching* it is the restore path that already exists: replay the record,
pour the payload, resume. The app's code is inside its own snapshot, so there is
no separate code install, no `execve`, no rootfs to merge, and no dependency
graph — a static image's dependencies are already resolved at capture time.

---

## 1. Why this shape

| Package-manager shape | This shape | Why it wins here |
|---|---|---|
| Files land in a shared rootfs, then `execve` | Bytes land in the environment's own frames/extent, then resume | There is no `execve` (`user/sidecar/src/linux.rs:426`), and no shared rootfs to land files in |
| Installer resolves dependencies | Dependencies are resolved once, at capture | Static non-PIE `ET_EXEC` only — `kernel/elf64_load.h` |
| Upgrade = replace files under a running process | Upgrade = import a new bundle, launch it, destroy the old environment | The environment *is* the unit; nothing is patched underneath a live process |
| Sandbox built at launch (namespaces) | Sandbox fixed at capture (manifest, five caps) | No namespace machinery exists; the manifest is the authority — `user/init/src/posix_manifest.rs:250–360` |
| Cold start = load + link + init | Cold start = pour ~5 MiB; warm start = pour less | The capture is already "initialized" — this is CRIU-shaped, and CRIU is already the reboot path here (`kernel/env_payload.h`) |

The last row is the novel part and the reason to do it now: **launch latency and
install become the same operation the reboot path already has to get right.** An
app bundle that imports correctly is also a passing checkpoint/restore, so the
two features share one verification burden instead of adding two.

---

## 2. What a bundle is

A single file (or stream object) with four parts:

| Part | Contents | Evidence that it exists |
|---|---|---|
| Header | magic, version, digest over the rest, app name/version, target arch | New — see A1 |
| Record | `struct EnvCkptRecord`: partition, regions, tasks, `state_lba`, flags | `kernel/env_ckpt.h:124–155` |
| Payload | the two sidecars' mapped frames — image, stack, three private regions, register save areas, console buffer | `kernel/env_payload.h`; `env_payload_capture_all()`, `env_payload_restore()` |
| Extent | the environment's 1 MiB durable block device (its files) | `kernel/env_storage.h` — `ENV_STORAGE_EXTENT_SECTORS` 2048 |

The app binary therefore needs no separate field: it is inside the payload's
image frames. A "cold" bundle (image + manifest + extent + digests, no captured
memory) is a strict subset and is the right first increment — it delivers the §3
install of the earlier note with no dependency on capture.

### 2.1 The digest: SHA-256, not the catalog's FNV-1a

A bundle's identity is **SHA-256 over a canonical serialization of its header,
record, payload and extent**, with the header's `digest` and `signature` fields
zeroed. Three things fix that choice:

- **The primitive is already in the kernel.** `kernel/sha256.h` is FIPS 180-4
  SHA-256 plus HMAC-SHA-256, written for TLS Phase 0's DRBG and validated
  against published vectors, not against our reading of a spec. No new
  cryptography enters the tree for this.
- **The tree's other hashes are wrong for identity, and for stated reasons.**
  `object_id` is FNV-1a **of an object's name**
  (`kernel/object_catalog.c:139–140`, `:284`): name-keyed, 64-bit and
  trivially collidable — that is install-note gap G3, and it stays the
  catalog's lookup key, never a bundle's. `crc32` is a corruption check on a
  manifest body (`kernel/boot_image.c:34`, `kernel/cap.c:3106`): it catches
  torn bytes, not substitution.
- **The canonical form is part of the contract, not an implementation detail.**
  Fixed field order, little-endian, every variable-length part length-prefixed
  by its declared count; and the record's **placement facts zeroed** —
  `partition_id`, `index`, `chans`, `console_id`, `state_lba`, `sequence` —
  because §4 re-keys all of them at import. A bundle must digest identically
  before and after import, or the digest is recording placement rather than
  content.

Each part also carries its own digest (`record`, `payload`, `extent`) so an
import can refuse the part that is wrong instead of the whole bundle, and a
version field pairs with it: a bundle written by a build that hashes a
different layout is refused by name, exactly as `ENV_PAYLOAD_REC_VERSION`
refuses an older blob rather than misreading its task stride.

Cost is a **measured** requirement of A0/A1, not an assertion: a full bundle is
about 9 MiB (record + 8 MiB payload slot + 1 MiB extent) and this hash is
software, so the import path must report its own hash time the way the E7
census reports syscall costs. The hash runs once per import, before the first
frame is taken.

---

## 3. The three operations

**Build (capture).** On a build host: create a scratch environment from the
app's image and manifest, run it to its intended start state, then
`env_ckpt_quiesce_for_capture()` → `env_payload_capture_all()` →
`env_ckpt_release_capture()` (the sequence the checkpoint already uses),
serialize the record + payload + extent, digest, write the bundle. This is a
`make` target, not kernel work.

**Install (import).** In the tenant's partition: check the placement gate
(`SYS_SLS_PLACEMENT_CAN_HOLD`, 327, `kernel/cap.h:1359`), allocate the three
private regions charged to the partition (`alloc_region_in`), allocate a durable
extent (`env_storage` attach), verify the digest, then re-key — §4 — and store
the record with `env_ckpt_record()` / `env_ckpt_register_from()`. Refusal before
the first frame is taken, as everywhere else in this subsystem. A warm bundle
imported where the regions would land at different bases is refused by name at
this point rather than poured (§4.1).

**Launch (restore).** `env_ckpt_restore_begin()` → replay the record through the
same create path a boot uses → `env_payload_wait_parked()` →
`env_payload_restore()` → resume. That path already exists and is guarded
(`tests/env_ckpt_check_smoke.sh`, `tests/env_payload_*`); the plan's work is to
make its input come from a bundle instead of the local checkpoint band.

---

## 4. What does not port, and the rule for each

Two of these are placement facts the tree already refuses to fake. §4.1 is the
one that decides what a bundle may promise.

| Non-portable thing | Why it cannot cross | Rule |
|---|---|---|
| Region bases (`EnvCkptRegion.base`) | The sidecars' MEM-cap regions are **identity-mapped** (vaddr == phys) and each sidecar's heap holds raw pointers into that region, so a pour at a different base would leave every interior pointer dangling — silently | **Never rebase.** A replay must land the regions at the captured bases or the pour refuses by name (`EP_REFUSE_PLACEMENT`, `kernel/env_payload.h` "The placement rule"). §4.1 splits the bundle classes on this |
| Payload directory key `(partition_id, index)` | The slot number *is* the directory entry index, 8 slots, one per environment, keyed by that boot-stable identity | Allocate a **fresh** slot at import, write under the **importing** key, and claim → write → mark `ENV_PAYLOAD_F_VALID`, so a failure leaves no readable entry. The captured key survives only as provenance in the bundle header |
| Extent (`state_lba`) | Names the exporting node's extent band | Allocate a fresh extent slot, copy the bytes in, re-stamp `state_lba` |
| Channels (`EnvCkptRecord.chans`, `console_id`) | init's messenger endpoints and a kernel console binding for *this* boot | Re-mint at import; never carry. The record comment already excludes pids for the same reason (`kernel/env_ckpt.h:145–149`) |
| Sequence number | Ties the record to one checkpoint batch — the payload already refuses a mismatched one (`EP_REFUSE_SEQ`) | Renumber on import, so a bundle can never be mistaken for local crash state |

### 4.1 Two bundle classes, because the private regions are not portable

The payload's own placement rule is explicit: region pages are poured at their
captured vaddr **only if** the replayed record puts the region at the same base,
and otherwise the restore refuses **before a byte is written**. That check cannot
be relaxed for bundles without making every interior pointer in two sidecar heaps
untrustworthy, so a bundle's portability is decided by what it carries:

| Class | Carries | Portable across partitions? |
|---|---|---|
| **Cold** | image + manifest + extent + digests | **Yes.** Nothing identity-mapped crosses. The sidecars boot fresh, the extent is read back through P1b's restore as bytes (not pointers), and the app's *files* are its state. This is the class A1 ships, and the only one that may claim cross-partition import |
| **Warm** | a full capture: record + payload + extent | **Only into a matching placement.** Image and stack pages are fixed at `USER_PROC_CODE_BASE + offset` and travel fine; the three private regions do not. Elsewhere the import refuses `EP_REFUSE_PLACEMENT` by name and nothing is half-applied. This is the warm-pool / same-node-relaunch class (A4, A6) |

So the plan's earlier "rebase the regions" answer is withdrawn: **a relocated
payload is refused, not resolved.** The two consequences are stated where they
bite — A2 asserts the refusal and A4 keeps the two classes apart.

The invariant that outranks both classes: **an imported bundle must never be
adoptable by the crash-recovery path.** A bundle is an app, not a reboot.

---

## 5. Increments

Each row is one mergeable step with its own exit gate. A0 is deliberately
source-only — see §6 for why.

| # | Increment | Exit gate |
|---|---|---|
| A0 | **Bundle format**: header, digest, versioning, and a host-side reader/writer (`tools/app_bundle.py` or a C host test) | Round-trip a record+payload fixture byte-for-byte; a version/digest mismatch is refused by name |
| A1 | **Cold bundle install**: image + manifest + digest → extent + spawn via 328 | A boot imports a cold bundle, attaches its extent, and the environment's POSIX sidecar runs the app through 328; the app can read the bundle's files, and over-quota import refuses before any frame is taken. **Landed** for the system POSIX sidecar (A1a–A1d): the app is a Linux ELF because a 328 child's syscalls are answered only by that sidecar's `linux::service`, never by init; the extent crosses as a READ-only MEM grant over the launch channel and the sidecar serves `/app.store` from that region at read time (live, not a copy); the boot proves a post-launch write by mapping its own cap and storing a marker at offset 4096 only after the sidecar reports the app's first (zero) read of that offset, and that wait exists only in the gate's proof build (`AB_STORE_PROOF=1`), so an ordinary launch never waits for the app's reads; the app then polls the same fd and reads the marker back |
| A2 | **Import re-keying**: fresh payload slot under the importing key, fresh extent, re-minted chans, renumbered sequence (§4) | An imported record is refused by the crash path (asserted); a warm bundle imported at a different placement is refused by name with `EP_REFUSE_PLACEMENT` and writes no byte. **Refusal skeleton landed**: `kernel/app_bundle_admit.c` refuses a warm bundle by name for placement (`EP_REFUSE_PLACEMENT`, a=region kind, b=0 base / 1 frames), a sequence that collides with this boot's (`EP_REFUSE_SEQ`) and a record without `ENV_CKPT_FLAG_FROM_BUNDLE` (`ENV_CKPT_REFUSE_BUNDLE`) before a byte is stored, and `env_ckpt_restore_admissible()` refuses the marked record from the crash side; the gate is `tests/app_bundle_admit_check.sh`, whose host test reads the record from a warm bundle that `tools/app_bundle.py` writes and extracts rather than one built in C, with teeth in `tests/app_bundle_admit_check_smoke.sh`. The gate's input exists without waiting for A3: `write --warm-record` in `tools/app_bundle.py` synthesizes a full warm record (three kind-labelled regions, two sidecar tasks, four channels, the extent and the bundle mark) from the offsets `pin` derives from `kernel/env_ckpt.h`, beside the captured payload; `tests/app_bundle_warm_host_test.py` round-trips it byte-for-byte and requires a bad digest or version to be refused by name, and `tests/app_bundle_check.sh` clause F runs that test. **Re-key landed**: `kernel/app_bundle_rekey.c` takes the gate's input, calls `app_bundle_admit()` itself so no caller can skip it, and stamps the four fresh facts — the payload slot (range-checked against `ENV_PAYLOAD_MAX`), the extent (nonzero, fits its sectors, and never overlapping the captured range), the channels (no zero, no duplicate, no captured handle) and this boot's sequence — onto a copy of the record, keeping the bundle mark and every identity byte. It refuses by name (`AB_REKEY_SLOT`, `_EXTENT`, `_CHANS`, `_GATE`) and writes nothing, not even the caller's output, on any refusal; it allocates no slot, writes no byte to NVMe and stores nothing, so claiming the slot and the store are the next increments. `tests/app_bundle_rekey_check.sh` reads the record from the tool's own warm bundle and runs `tests/app_bundle_rekey_host_test.c` (30 checks), with teeth in `tests/app_bundle_rekey_check_smoke.sh`. **Import path landed**: `kernel/app_bundle_install.c` runs §4's order on a warm bundle — admit, claim a payload slot (`kernel/env_payload_slots.c`, which `env_payload_capture_all()` now honours so a claimed slot cannot be taken before its blob exists), claim an extent through `env_storage_attach()`, re-key, name the environment the caller created, then store the record last — and gives every claim back on any refusal after it, so an inadmissible bundle stores nothing, claims nothing and calls no store. An environment that already owns a store is refused before the attach (`AB_INSTALL_EXTENT`, b=2), so a rollback can only ever release an extent this call made and a pre-existing store survives every refused install. `tests/app_bundle_install_check.sh` drives it on the tool's warm bundle (25 checks) with teeth in `tests/app_bundle_install_check_smoke.sh`. **Entry point landed**: `SYS_SLS_APP_WARM_INSTALL` (331, `kernel/app_bundle_entry.c`, routed by `kernel/syscall_dispatch.c`) is the kernel's one caller of that order. It takes the create's facts from the caller, the record from the bundle (the same `app_bundle_bind()`/A1a reader the cold verb 330 uses) and this boot's sequence from `checkpoint_last_sequence()`, so a ring-3 caller cannot name a record, slot, extent or sequence; its gates (sidecar authority, system partition, an active unpaused target, counts that fit) all run before the install, so a refused bundle leaves the record table, the extent band and the slot claims untouched. The wire struct has no Rust twin yet — nothing in init sends 331 until A4's caller; `tests/app_bundle_entry_check.sh` drives the real verb (21 checks) with teeth in `tests/app_bundle_entry_check_smoke.sh`. **Init-side caller landed**: `user/proto/src/kabi.rs` carries the wire twin (`AppWarmInstallReq`: 13 fields, 112 bytes, `out_slot` at 96 and `out_sequence` at 104) and `user/init/src/app_warm.rs` fills it from the `Environment` that `EnvManager::install_warm` created with `create_environment_warm` — the ordinary create minus the store attach, because the install claims the store and refuses an environment that already owns one; a refused install ends the environment it made. The request's regions travel in the RECORD's order (POSIX heap, ramdisk heap, ramdisk storage), never the struct's. Init's `ab_warm` feature runs that path at boot from a real create (off by default, so the shipped boot is unchanged), and `tests/app_bundle_warm_pin_check.sh` holds the two layouts together field for field — deriving both field tables from the declarations — and requires the request's facts to come from the create, not a constant. **Proven on hardware**: `tests/app_warm_boot_check.sh` boots an ISO built with `ab_warm` and requires the kernel's own `[BUNDLE] installed` line and init's installed line for an environment the create made (two boots: the first reads the create's placement, the second names it, because the placement is a function of the image, not a constant). The create is deterministic because init builds the environment manager and runs the warm install BEFORE the network and POSIX sidecars are spawned: a create that ran while the POSIX sidecar's applets were spawning processes landed up to 192 frames away between boots, since those spawns take frames between the create's own region allocations |
| A3 | **Export (build) path**: quiesce, capture, serialize, write | `make app-bundle NAME=…` produces a bundle whose digest verifies. Re-importing it on a **matching placement** reproduces the captured state byte-for-byte; on any other placement it is refused by name with `EP_REFUSE_PLACEMENT` and writes no byte — a byte-for-byte claim is scoped to the placement the capture was taken in, never to import in general |
| A4 | **Launch from bundle, WARM class**: restore reads the bundle's record + payload instead of the local band, on the capture's own placement (§4.1) | On a matching placement the warm bundle resumes with its filesystem and console output intact after a reboot; on any other placement it is refused by name and nothing is poured. Cold bundles are not part of this gate — they launch through A1's path |
| A5 | **Tenant-facing install** (the note's G1 + G4): brokered write verb, partition-stamped, signed bundle | A tenant installs its own signed bundle without widening its five caps; an unsigned one is refused |
| A6 | **Warm pool, WARM class only**: keep one imported bundle poured and parked per partition, at the placement it was captured in | Second launch of the same app skips the pour; a partition cap of 1 is enforced by name; a cold bundle is refused admission to the pool by name, since it has no captured memory to park |

**Order.** A0 → A1 → A2 → A3 → A4 → A5 → A6. A1 is useful alone (prebuilt static
apps install and launch without capture); A3/A4 are what make it novel.

---

## 6. Where this can be verified, honestly

This host cannot build or boot any of it: `gcc`, `binutils` (`objcopy`) and
`qemu-system-x86_64` are absent, which is why `code_buffer_budget`, `io_fault`,
`kernel_image_end`, `env_create_boot`, `env_shell_surface` and `e3_multi_env_boot`
already read as host-prerequisite gaps in `tests/run_guard_smokes.sh`. So:

- **A0 runs here.** It is a host-side reader/writer plus a `*_check.sh` and a
  smoke — the same shape as `tests/env_register_pin_check.sh`, which reads both
  sides of a struct and refuses drift. This is why A0 exists as its own
  increment rather than being folded into A1.
- **A1–A6 run on a build host.** Their exit gates are QEMU gates (the shape
  `tests/env_ckpt_check_smoke.sh` and `tests/env_storage_durable_check_smoke.sh`
  already use). Writing them here is fine; claiming them green here is not.

---

## 7. Open questions for review

1. **Bundle as a file or as a stream object?** A stream is the natural transport
   (8 × 64 MiB slots, `kernel/stream.h:8–22`) but is deliberately outside the
   per-partition page quota (`kernel/storage_quota.h:25–32`). A file on the host
   keeps the quota story clean; a stream makes install possible with no host
   access. Recommendation: file for A0–A3, stream for A5.
2. **What is an app's "start state"?** Capturing after the app prints a ready
   marker is honest but app-specific. The alternative — capture immediately
   after the first `poll` parks — is generic and cheaper, at the cost of a longer
   first launch.
3. **One bundle per partition, or many?** `ENV_CKPT_MAX` is 4 environments
   (`kernel/env_ckpt.h:60`) while `ENV_STORAGE_MAX` is 8 stores
   (`kernel/env_storage.h:87`), so the record cap binds first. The practical
   answer is one bundle per environment, not per partition.
4. **Does a bundle carry the console buffer?** `env_payload.h` records it. For an
   app bundle the buffer is start-up noise; keeping it makes the round-trip
   assertable, so keep it in A0–A4 and drop it at A5 if size matters.

---

## 8. Not in this plan

- Dependency resolution, file ownership, partial upgrades, shared runtimes.
- Dynamic linking (M2) and threads (M4) — an app bundle inherits whatever the
  shim supports at capture time, and a bundle captured under one milestone is
  not guaranteed to import under another; that is a version field, not a feature.
- Multi-tenant page sharing between two imports of the same bundle (no COW path
  exists in this tree).
